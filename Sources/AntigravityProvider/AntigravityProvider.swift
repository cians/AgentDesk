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
    private let pollInterval: Duration
    private let subagents = SubagentDirectory()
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

    init(
        launcher: AgyLauncher,
        geminiDirectory: URL,
        interruptTimeout: Duration = .seconds(10),
        pollInterval: Duration = .seconds(2)
    ) {
        self.launcher = launcher
        self.interruptTimeout = interruptTimeout
        self.pollInterval = pollInterval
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

    /// The server process to read the conversation with.
    private func connection(for conversationID: String, in store: AntigravityStore) async throws -> ACPConnection {
        try await server(store).connection(
            for: conversationID, lastChange: index.lastChange(of: conversationID, in: store)
        )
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

    public func lastChange(of session: SessionSummary) async -> Date? {
        index.lastChange(of: session.key.id, in: index.store(of: session.key.id))
    }

    public func history(of session: SessionSummary) async throws -> SessionHistory {
        try await shared(session.key.id) { [self] in
            let conversationID = session.key.id
            let store = index.store(of: conversationID)
            // Closing stops what a sub-conversation is doing, and a caller may name one.
            var replay = try await replay(
                conversationID, store: store, on: connection(for: conversationID, in: store), directory: session.directory,
                mayClose: index.isRunning(conversationID, in: store) != true
            )
            let matches = recordSubagents(replay.builder, of: conversationID, in: store)
            let items = replay.builder.finish(subagents: matches.mapValues(ToolCall.Status.init(subagent:)))
            return SessionHistory(items: items, contextUsage: replay.contextUsage)
        }
    }

    public func subagentHistory(_ id: Subagent.ID, of session: SessionSummary) async throws -> SessionHistory {
        guard let (parentID, toolCallID) = SubagentID.parse(id) else { return SessionHistory(items: []) }
        let store = index.store(of: parentID)
        // After a restart nothing is known about the call, so read the conversation that made it.
        if !subagents.calls(of: parentID).contains(where: { $0.toolCallID == toolCallID }) {
            var parent = session
            parent.key.id = parentID
            _ = try await history(of: parent)
        }
        guard let call = subagents.calls(of: parentID).first(where: { $0.toolCallID == toolCallID }) else {
            return SessionHistory(items: [])
        }
        // The replay lacks the prompt.
        let prompt = TranscriptItem(id: "prompt-\(id)", content: .user(UserMessage(text: call.prompt)))
        let matches = SubagentID.match(
            subagents.calls(of: parentID), with: index.subagents(of: parentID, in: store)
        )
        // Not created yet.
        guard let record = matches[toolCallID] else { return SessionHistory(items: [prompt]) }

        return try await shared(id) { [self] in
            // While the parent is live its process runs the agent and has the latest state.
            let live = await server(store).liveConnection(of: parentID)
            let connection = if let live { live } else {
                try await self.connection(for: record.conversationID, in: store)
            }
            await connection.adopt(record.conversationID, parent: parentID)
            // Closing a sub-conversation stops its agent, so only ever close one that is surely idle.
            var replay = try await replay(
                record.conversationID, store: store, on: connection,
                directory: await connection.liveDirectory(of: parentID) ?? session.directory,
                mayClose: !record.isRunning && live == nil
            )
            let matches = recordSubagents(replay.builder, of: record.conversationID, in: store)
            let items = replay.builder.finish(
                subagents: matches.mapValues(ToolCall.Status.init(subagent:)),
                isRunning: !ToolCall.Status(subagent: record).isFinished
            )
            return SessionHistory(items: [prompt] + items, contextUsage: replay.contextUsage)
        }
    }

    public func subagentStatuses(
        _ ids: Set<Subagent.ID>, of session: SessionSummary
    ) async -> [Subagent.ID: ToolCall.Status]? {
        let callers = Set(ids.compactMap { SubagentID.parse($0)?.conversation })
        // A new provider instance has not seen the calls. Those of a sub-conversation are known as soon as
        // its transcript is shown; loading it just for this could disturb a working agent.
        if callers.contains(session.key.id), !subagents.isComplete(session.key.id) {
            guard (try? await history(of: session)) != nil else { return nil }
        }
        var statuses: [Subagent.ID: ToolCall.Status] = [:]
        for caller in callers where subagents.isComplete(caller) {
            let records = index.subagents(of: caller, in: index.store(of: caller))
            for (callID, record) in SubagentID.match(subagents.calls(of: caller), with: records) {
                let id = SubagentID.make(conversation: caller, toolCallID: callID)
                if ids.contains(id) { statuses[id] = .init(subagent: record) }
            }
        }
        return statuses
    }

    /// Runs `load`, or waits for the run under the same key that is already going on.
    private func shared(
        _ key: String, _ load: @escaping @Sendable () async throws -> SessionHistory
    ) async throws -> SessionHistory {
        let task = runningHistories.withLock { running in
            if let task = running[key] { return task }
            let task = Task {
                defer { runningHistories.withLock { $0[key] = nil } }
                return try await load()
            }
            running[key] = task
            return task
        }
        return try await task.value
    }

    private func recordSubagents(
        _ builder: HistoryBuilder, of conversationID: String, in store: AntigravityStore
    ) -> [String: SubagentRecord] {
        let calls = builder.subagentCalls
        subagents.record(calls, of: conversationID, isComplete: true)
        guard !calls.isEmpty else { return [:] }
        return SubagentID.match(
            subagents.calls(of: conversationID), with: index.subagents(of: conversationID, in: store)
        )
    }

    private func replay(
        _ conversationID: String, store: AntigravityStore, on connection: ACPConnection, directory: String?,
        mayClose: Bool
    ) async throws -> (builder: HistoryBuilder, contextUsage: ContextUsage?) {
        // Loading moves a session to the given directory, so a live one must keep its own. The same
        // goes for its MCP servers.
        let cwd = await connection.liveDirectory(of: conversationID)
            ?? directory.flatMap { Self.isDirectory($0) ? $0 : nil }
            ?? FileManager.default.temporaryDirectory.path(percentEncoded: false)

        let servers = await connection.liveServers(of: conversationID) ?? []

        let inbox = await connection.beginReplay(conversationID, directory: cwd)
        func deadline(_ timeout: Duration) -> Task<Void, Never> {
            Task {
                if (try? await Task.sleep(for: timeout)) != nil { await connection.endReplay(inbox) }
            }
        }
        var watchdog = deadline(.seconds(120))
        defer { watchdog.cancel() }

        var builder = HistoryBuilder(conversationID: conversationID)
        var usageUpdate: JSON?
        var isLoaded = false
        do {
            try await connection.submit(
                "session/load", ["sessionId": conversationID, "cwd": cwd, "mcpServers": servers],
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
        if mayClose { await connection.release(conversationID) }

        let firstPrompt = builder.firstPrompt
        let baseline = ContextBaseline.read(from: store.transcriptLog(conversationID, in: index.gemini))
            .map { ContextBaseline(firstRequestTokens: $0.firstRequestTokens, firstPrompt: firstPrompt) }
        return (builder, usageUpdate.flatMap { ContextUsage.antigravity($0, baseline: baseline) })
    }

    public func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        let directory = configuration.directory
        guard Self.isDirectory(directory) else { throw AgentError.directoryMissing(directory) }

        let connection: ACPConnection
        let inbox: SessionInbox
        let result: JSON
        var baseline: ContextBaseline?
        var store = AntigravityStore.cli
        let servers = configuration.hostTools.map(Self.mcpServers) ?? []
        if let sessionID = configuration.resuming {
            store = index.store(of: sessionID)
            // New calls can only be matched to their agents when the earlier ones are known.
            if !subagents.isComplete(sessionID), !index.subagents(of: sessionID, in: store).isEmpty {
                _ = try await history(of: SessionSummary(
                    key: SessionKey(.antigravity, sessionID), title: "", directory: directory, updatedAt: .now
                ))
            }
            connection = try await self.connection(for: sessionID, in: store)
            inbox = await connection.attach(sessionID, directory: directory, mcpServers: servers)
            do {
                result = try await connection.call(
                    "session/resume", ["sessionId": sessionID, "cwd": directory, "mcpServers": servers]
                )
            } catch {
                await connection.detach(inbox)
                throw error
            }
            baseline = ContextBaseline.read(from: store.transcriptLog(sessionID, in: index.gemini))
        } else {
            connection = try await server(store).connection()
            (result, inbox) = try await connection.create(directory: directory, mcpServers: servers)
        }

        let session = AntigravitySession(
            connection: connection, inbox: inbox, store: store, index: index, directory: subagents,
            configOptions: result["configOptions"], baseline: baseline, isNew: configuration.resuming == nil,
            interruptTimeout: interruptTimeout, pollInterval: pollInterval
        )
        await session.listen()
        return session
    }

    public func shutdown() async {
        await cliServer.shutdown()
        await desktopServer.shutdown()
    }

    private static func mcpServers(for hostTools: HostTools) -> JSON {
        [[
            "type": "http", "name": HostTools.serverName, "url": hostTools.url.absoluteString,
            "headers": [["name": "Authorization", "value": "Bearer \(hostTools.token)"] as JSON],
        ] as JSON]
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
