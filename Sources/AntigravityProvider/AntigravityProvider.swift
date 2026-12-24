import AgentCore
import Foundation
import ProcessKit
import Synchronization

/// Drives Antigravity through `agy acp` (Agent Client Protocol over stdio).
public final class AntigravityProvider: AgentProvider {
    public let id = ProviderID.antigravity

    private let launcher: AgyLauncher
    private let index: ConversationIndex
    private let interruptTimeout: Duration
    private let cliServer: ACPServer
    private let desktopServer: ACPServer
    private let modelCache = Mutex<[ModelInfo]?>(nil)
    /// Two replays of one conversation at once would take each other's updates.
    private let runningHistories = Mutex<[String: Task<SessionHistory, any Error>]>([:])

    /// - Parameter executablePath: Overrides the `agy` found in the login shell's `PATH`.
    public convenience init(executablePath: String? = nil) {
        self.init(
            launcher: .installed(executablePath: executablePath),
            geminiDirectory: .homeDirectory.appending(path: ".gemini")
        )
    }

    init(launcher: AgyLauncher, geminiDirectory: URL, interruptTimeout: Duration = .seconds(10)) {
        self.launcher = launcher
        self.interruptTimeout = interruptTimeout
        index = ConversationIndex(gemini: geminiDirectory)
        cliServer = ACPServer { try await launcher.connect(AntigravityStore.cli.serverArguments) }
        desktopServer = ACPServer { try await launcher.connect(AntigravityStore.desktop.serverArguments) }
    }

    private func server(_ store: AntigravityStore) -> ACPServer {
        switch store {
        case .cli: cliServer
        case .desktop: desktopServer
        }
    }

    // MARK: Status and models

    public func status() async -> ProviderStatus {
        guard let executable = await launcher.locate() else { return ProviderStatus(state: .notInstalled) }
        var status = ProviderStatus(state: .ready, executablePath: executable.path(percentEncoded: false))
        do {
            status.version = try await launcher.run(["--version"]).output
                .split(whereSeparator: \.isNewline).first.map(String.init)
            // Listing models needs an account and, unlike a session, leaves nothing behind.
            let listing = try await launcher.run(["models"])
            if listing.exitCode != 0 || CommandOutput.models(listing.output).isEmpty {
                status.state = .notSignedIn
            }
        } catch {
            status.state = .unavailable(error.localizedDescription)
        }
        return status
    }

    public func models(refresh: Bool) async throws -> [ModelInfo] {
        if !refresh, let cached = modelCache.withLock({ $0 }) { return cached }
        let listing = try await launcher.run(["models"])
        let models = CommandOutput.models(listing.output)
        guard listing.exitCode == 0, !models.isEmpty else { throw AgentError.notSignedIn(.antigravity) }
        modelCache.withLock { $0 = models }
        return models
    }

    public func usageLimits() async throws -> UsageLimits? {
        let report = try await launcher.run(["usage", "--json"])
        guard report.exitCode == 0 else {
            throw AgentError.requestFailed("无法获取 Antigravity 用量。")
        }
        return try CommandOutput.usageLimits(report.output)
    }

    // MARK: Sessions

    public func sessions() async throws -> [SessionSummary] {
        try await index.sessions()
    }

    public func history(of session: SessionSummary) async throws -> SessionHistory {
        let sessionID = session.key.id
        let task = runningHistories.withLock { running in
            if let task = running[sessionID] { return task }
            let task = Task {
                defer { runningHistories.withLock { $0[sessionID] = nil } }
                return try await replay(sessionID, directory: session.directory)
            }
            running[sessionID] = task
            return task
        }
        return try await task.value
    }

    private func replay(_ sessionID: String, directory: String?) async throws -> SessionHistory {
        let store = index.store(of: sessionID)
        let connection = try await server(store).connection()
        // Loading moves a session to the given directory, so a live one must keep its own.
        let cwd = await connection.liveDirectory(of: sessionID)
            ?? directory.flatMap { Self.isDirectory($0) ? $0 : nil }
            ?? FileManager.default.temporaryDirectory.path(percentEncoded: false)

        let inbox = await connection.beginReplay(sessionID, directory: cwd)
        func deadline(_ timeout: Duration) -> Task<Void, Never> {
            Task {
                if (try? await Task.sleep(for: timeout)) != nil { await connection.endReplay(inbox) }
            }
        }
        var watchdog = deadline(.seconds(120))
        defer { watchdog.cancel() }

        var builder = HistoryBuilder()
        var usageUpdate: JSON?
        var isLoaded = false
        do {
            try await connection.submit(
                "session/load", ["sessionId": sessionID, "cwd": cwd, "mcpServers": [] as JSON],
                tag: inbox.id.uuidString, replyingTo: inbox
            )
            messages: for await message in inbox.messages {
                switch message {
                case .update(let update):
                    if update["sessionUpdate"].string == "usage_update" {
                        usageUpdate = update
                        if isLoaded { break messages }
                    } else {
                        builder.apply(update)
                    }
                case .response(_, .success):
                    isLoaded = true
                    if usageUpdate != nil { break messages }
                    // The context size is reported just after the answer.
                    watchdog.cancel()
                    watchdog = deadline(.seconds(1))
                case .response(_, .failure(let error)) where error != .connectionClosed:
                    throw AgentError.antigravity(error)
                case .closed(let detail):
                    throw AgentError.processExited(.antigravity, detail: detail)
                case .response, .permission:
                    break
                }
            }
        } catch {
            await connection.endReplay(inbox)
            throw error
        }
        await connection.endReplay(inbox)
        guard isLoaded else { throw AgentError.requestFailed("加载 Antigravity 会话超时。") }
        await connection.release(sessionID)

        let items = builder.finish()
        let baseline = ContextBaseline.read(from: store.transcriptLog(sessionID, in: index.gemini))
            .map { ContextBaseline(firstRequestTokens: $0.firstRequestTokens, firstPrompt: builder.firstPrompt) }
        return SessionHistory(
            items: items,
            contextUsage: usageUpdate.flatMap { ContextUsage.antigravity($0, baseline: baseline) }
        )
    }

    public func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        let directory = configuration.directory
        guard Self.isDirectory(directory) else { throw AgentError.directoryMissing(directory) }

        let connection: ACPConnection
        let inbox: SessionInbox
        let result: JSON
        var baseline: ContextBaseline?
        if let sessionID = configuration.resuming {
            let store = index.store(of: sessionID)
            connection = try await server(store).connection()
            inbox = await connection.attach(sessionID, directory: directory)
            do {
                result = try await connection.call(
                    "session/resume", ["sessionId": sessionID, "cwd": directory, "mcpServers": [] as JSON]
                )
            } catch {
                await connection.detach(inbox)
                throw error
            }
            baseline = ContextBaseline.read(from: store.transcriptLog(sessionID, in: index.gemini))
        } else {
            connection = try await server(.cli).connection()
            (result, inbox) = try await connection.create(directory: directory)
        }

        let session = AntigravitySession(
            connection: connection, inbox: inbox, configOptions: result["configOptions"], baseline: baseline,
            isNew: configuration.resuming == nil, interruptTimeout: interruptTimeout
        )
        await session.listen()
        return session
    }

    public func shutdown() async {
        await cliServer.shutdown()
        await desktopServer.shutdown()
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
