import AgentCore
import Foundation
import ProcessKit

/// Drives the Claude Code CLI through its bidirectional `stream-json` protocol.
public final class ClaudeProvider: AgentProvider {
    public let id = ProviderID.claude

    private let executablePath: String?
    private let launch: ClaudeTransportFactory
    private let interruptTimeout: Duration
    private let store: SessionStore
    private let windows = ContextWindows()
    private let processes = ProcessRegistry()
    private let catalogue = ModelCache()

    /// - Parameter executablePath: Overrides the `claude` found in the login shell's `PATH`.
    public convenience init(executablePath: String? = nil) {
        self.init(
            executablePath: executablePath,
            projectsDirectory: URL.homeDirectory.appending(path: ".claude/projects", directoryHint: .isDirectory),
            launch: ClaudeLaunch.processFactory(executablePath: executablePath)
        )
    }

    init(
        executablePath: String? = nil,
        projectsDirectory: URL,
        interruptTimeout: Duration = .seconds(10),
        launch: @escaping ClaudeTransportFactory
    ) {
        self.executablePath = executablePath
        self.launch = launch
        self.interruptTimeout = interruptTimeout
        store = SessionStore(projectsDirectory: projectsDirectory)
    }

    public func status() async -> ProviderStatus {
        guard let executable = await ExecutableLocator.locate("claude", override: executablePath) else {
            return ProviderStatus(state: .notInstalled)
        }
        var status = ProviderStatus(state: .ready, executablePath: executable.path)
        do {
            let environment = await ClaudeLaunch.environment()
            let version = try await CommandRunner.run(executable, ["--version"], environment: environment)
            status.version = version.text.split(whereSeparator: \.isWhitespace).first.map(String.init)
            let auth = try await CommandRunner.run(
                executable, ["auth", "status", "--json"], environment: environment
            )
            if let account = Catalog.account(from: auth.standardOutput) {
                status.state = account.isSignedIn ? .ready : .notSignedIn
                status.accountLabel = account.isSignedIn ? account.plan : nil
            } else {
                status.state = .unavailable("无法读取 Claude Code 的登录状态。")
            }
        } catch {
            status.state = .unavailable(error.localizedDescription)
        }
        return status
    }

    public func models(refresh: Bool) async throws -> [ModelInfo] {
        try await catalogue.models(refresh: refresh) { [self] in
            try await withProbe { _, initialization in Catalog.models(from: initialization) }
        }
    }

    public func sessions() async throws -> [SessionSummary] {
        await store.sessions()
    }

    public func lastChange(of session: SessionSummary) async -> Date? {
        store.file(of: session.key.id).flatMap(SessionScanner.lastMessageDate)
    }

    public func history(of session: SessionSummary) async throws -> SessionHistory {
        guard let file = store.file(of: session.key.id) else {
            throw AgentError.requestFailed("找不到这个会话的记录。")
        }
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        return HistoryParser.parse(data, windows: windows, subagents: store.subagents(of: session.key.id))
    }

    public func subagentHistory(_ id: Subagent.ID, of session: SessionSummary) async throws -> SessionHistory {
        let subagents = store.subagents(of: session.key.id)
        // An agent that has not been recorded yet simply has no items.
        guard let agent = subagents[id] ?? store.unlistedSubagent(id, of: session.key.id),
              FileManager.default.fileExists(atPath: agent.transcript.path)
        else { return SessionHistory(items: []) }
        let data = try Data(contentsOf: agent.transcript, options: .alwaysMapped)
        return HistoryParser.parse(
            data, windows: windows, subagents: subagents, subagentID: id, isFinished: agent.isFinished
        )
    }

    public func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: configuration.directory, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw AgentError.directoryMissing(configuration.directory) }

        let sessionID = configuration.resuming ?? UUID().uuidString.lowercased()
        let arguments = ClaudeLaunch.sessionArguments(
            id: sessionID, isResuming: configuration.resuming != nil, settings: configuration.settings,
            hostTools: configuration.hostTools
        )
        let environment = configuration.hostTools.map { [ClaudeLaunch.hostToolsTokenVariable: $0.token] } ?? [:]
        let (connection, initialization) = try await connect(
            arguments: arguments, environment: environment,
            directory: URL(filePath: configuration.directory, directoryHint: .isDirectory)
        )
        let token = UUID()
        let session = ClaudeSession(
            id: sessionID, configuration: configuration, connection: connection,
            initialization: initialization, store: store, windows: windows,
            interruptTimeout: interruptTimeout,
            onEnd: { [processes] in await processes.remove(token) }
        )
        await processes.add(session, as: token)
        await session.start()
        return session
    }

    public func usageLimits() async throws -> UsageLimits? {
        for session in await processes.sessions {
            // A session that is just ending cannot answer; a fresh process can.
            if await session.isAlive, let usage = try? await session.usage() {
                return Catalog.usageLimits(from: usage)
            }
        }
        return try await withProbe { connection, _ in
            Catalog.usageLimits(from: try await connection.request(["subtype": "get_usage"]))
        }
    }

    public func shutdown() async {
        let (sessions, probes) = await processes.drain()
        await withTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { await session.shutdown() } }
            for probe in probes { group.addTask { await probe.shutdown() } }
        }
    }

    /// Starts a process and performs the handshake.
    private func connect(
        arguments: [String], environment: [String: String] = [:], directory: URL
    ) async throws -> (ClaudeConnection, JSON) {
        let connection = ClaudeConnection(transport: try await launch(arguments, environment, directory))
        do {
            return (connection, try await connection.request(["subtype": "initialize"]))
        } catch {
            connection.terminate()
            // The CLI explains start-up failures, such as an unknown session, on standard error.
            let detail = await connection.transport.exitDetail()
            if case .processExited = error as? AgentError { throw error }
            throw AgentError.requestFailed(
                ["Claude Code 启动失败：\(error.localizedDescription)", detail].compactMap(\.self).joined(separator: "\n")
            )
        }
    }

    /// Runs `body` against a short-lived process that leaves no session behind.
    private func withProbe<Value: Sendable>(
        _ body: (ClaudeConnection, JSON) async throws -> Value
    ) async throws -> Value {
        let (connection, initialization) = try await connect(
            arguments: ClaudeLaunch.probeArguments, directory: .temporaryDirectory
        )
        let token = UUID()
        await processes.add(connection, as: token)
        let outcome: Result<Value, any Error>
        do {
            outcome = .success(try await body(connection, initialization))
        } catch {
            outcome = .failure(error)
        }
        connection.terminate()
        await processes.remove(token)
        return try outcome.get()
    }
}

/// The child processes that `shutdown` has to end.
private actor ProcessRegistry {
    private var liveSessions: [UUID: ClaudeSession] = [:]
    private var probes: [UUID: ClaudeConnection] = [:]

    var sessions: [ClaudeSession] { Array(liveSessions.values) }

    func add(_ session: ClaudeSession, as token: UUID) { liveSessions[token] = session }
    func add(_ probe: ClaudeConnection, as token: UUID) { probes[token] = probe }

    func remove(_ token: UUID) {
        liveSessions[token] = nil
        probes[token] = nil
    }

    func drain() -> ([ClaudeSession], [ClaudeConnection]) {
        defer {
            liveSessions = [:]
            probes = [:]
        }
        return (Array(liveSessions.values), Array(probes.values))
    }
}

private actor ModelCache {
    private var models: [ModelInfo]?

    func models(refresh: Bool, load: @Sendable () async throws -> [ModelInfo]) async throws -> [ModelInfo] {
        if !refresh, let models { return models }
        let loaded = try await load()
        models = loaded
        return loaded
    }
}
