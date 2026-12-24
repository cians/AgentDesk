import AgentCore
import Foundation
import ProcessKit
import Synchronization

/// Drives Codex through one shared `codex app-server` process (JSON-RPC over stdio).
public final class CodexProvider: AgentProvider {
    public let id = ProviderID.codex

    private let executablePath: String?
    private let server: CodexServer
    private let interruptTimeout: Duration
    private let cachedModels = Mutex<[ModelInfo]?>(nil)

    /// - Parameter executablePath: Overrides the `codex` found in the login shell's `PATH`.
    public convenience init(executablePath: String? = nil) {
        self.init(executablePath: executablePath, makeTransport: {
            try await CodexProvider.launch(executablePath: executablePath)
        })
    }

    init(
        executablePath: String? = nil,
        interruptTimeout: Duration = .seconds(10),
        makeTransport: @escaping CodexTransportFactory
    ) {
        self.executablePath = executablePath
        self.interruptTimeout = interruptTimeout
        server = CodexServer(makeTransport: makeTransport)
    }

    public func status() async -> ProviderStatus {
        guard let executable = await ExecutableLocator.locate("codex", override: executablePath) else {
            return ProviderStatus(state: .notInstalled)
        }
        var status = ProviderStatus(state: .ready, executablePath: executable.path)
        do {
            let version = try await CommandRunner.run(executable, ["--version"], timeout: .seconds(15))
            // "codex-cli 1.2.3"
            status.version = version.text.split(whereSeparator: \.isWhitespace).last.map(String.init)
            let login = try await CommandRunner.run(executable, ["login", "status"], timeout: .seconds(15))
            guard login.exitCode == 0 else {
                status.state = .notSignedIn
                return status
            }
        } catch {
            status.state = .unavailable(error.localizedDescription)
            return status
        }
        // The label is a nicety: a server that cannot tell does not make Codex unusable. Only the
        // plan is read; the response also holds the account's identity.
        let plan = try? await server.call("account/read")["account"]["planType"].string
        status.accountLabel = plan?.replacingOccurrences(of: "_", with: " ").capitalized
        return status
    }

    public func models(refresh: Bool) async throws -> [ModelInfo] {
        if !refresh, let cached = cachedModels.withLock(\.self) { return cached }
        let models = try await pages("model/list", [:]).compactMap(CodexCatalog.model)
        cachedModels.withLock { $0 = models }
        return models
    }

    public func sessions() async throws -> [SessionSummary] {
        // An empty provider list means all of them.
        let params: JSON = ["limit": 100, "modelProviders": [String](), "sortKey": "updated_at"]
        return try await pages("thread/list", params)
            .compactMap(CodexCatalog.summary)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func history(of session: SessionSummary) async throws -> SessionHistory {
        let response = try await server.call(
            "thread/read", ["threadId": session.key.id, "includeTurns": true], timeout: .seconds(180)
        )
        let thread = response["thread"]
        let items = CodexItemMapper.history(turns: thread["turns"].array ?? [])
        let firstPrompt = items.lazy.compactMap { item in
            if case .user(let message) = item.content { message.text } else { nil }
        }.first
        let usage = thread["path"].string.flatMap { RolloutReader.tokenCounts(atPath: $0) }.map { counts in
            ContextUsage.estimating(
                usedTokens: counts.last.usedTokens, windowTokens: counts.last.windowTokens,
                firstRequestTokens: counts.first.inputTokens, firstPrompt: firstPrompt
            )
        }
        return SessionHistory(items: items, contextUsage: usage)
    }

    public func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: configuration.directory, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw AgentError.directoryMissing(configuration.directory) }

        let connection = try await server.connect()
        let permissions = CodexPermissions(configuration.settings.permissionMode)
        let params: JSON = [
            "cwd": configuration.directory,
            "model": configuration.settings.modelID,
            "approvalPolicy": permissions.approvalPolicy,
            "approvalsReviewer": permissions.approvalsReviewer,
            "sandbox": permissions.sandbox,
        ]
        func session(_ threadID: String) -> CodexSession {
            CodexSession(
                threadID: threadID, connection: connection, server: server, interruptTimeout: interruptTimeout
            )
        }

        guard let threadID = configuration.resuming else {
            let response = try await connection.call("thread/start", params)
            guard let threadID = response["thread"]["id"].string else {
                throw AgentError.protocolViolation(.codex, detail: "thread/start 没有返回会话 ID")
            }
            let started = session(threadID)
            try await server.register(started)
            return started
        }

        // Registered before resuming: the server replays pending requests right away.
        let resumed = session(threadID)
        try await server.register(resumed)
        do {
            let response = try await connection.call(
                "thread/resume",
                params.setting("threadId", to: threadID).setting("excludeTurns", to: true),
                timeout: .seconds(180)
            )
            await resumed.restore(from: response["thread"])
        } catch {
            _ = await server.unregister(resumed)
            throw error
        }
        return resumed
    }

    public func usageLimits() async throws -> UsageLimits? {
        CodexCatalog.usageLimits(try await server.call("account/rateLimits/read"))
    }

    public func shutdown() async {
        await server.shutdown()
    }

    // MARK: Private

    private static func launch(executablePath: String?) async throws -> any LineTransport {
        guard let executable = await ExecutableLocator.locate("codex", override: executablePath) else {
            throw AgentError.notInstalled(.codex)
        }
        let process = LineProcess(
            executable: executable,
            arguments: ["app-server"],
            environment: await ShellEnvironment.shared.variables()
        )
        try process.start()
        return process
    }

    /// The `data` of every page of a paginated request.
    private func pages(_ method: String, _ params: JSON) async throws -> [JSON] {
        var entries: [JSON] = []
        var cursor: String?
        var seen: Set<String> = []
        repeat {
            let response = try await server.call(method, params.setting("cursor", to: cursor))
            entries += response["data"].array ?? []
            cursor = response["nextCursor"].string
            // A repeated cursor would loop for ever.
        } while cursor.map { seen.insert($0).inserted } == true
        return entries
    }
}
