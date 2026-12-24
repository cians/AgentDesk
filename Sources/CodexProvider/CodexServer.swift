import AgentCore
import Foundation
import ProcessKit

typealias CodexTransportFactory = @Sendable () async throws -> any LineTransport

/// One handshaken `codex app-server` process. A new one, with a new `id`, replaces it if it dies.
struct CodexConnection: Sendable {
    let id: Int
    let peer: JSONRPCPeer

    /// A request on this very process: never falls over to a newer one, which would not know
    /// the threads loaded here.
    func call(_ method: String, _ params: JSON = [:], timeout: Duration = .seconds(60)) async throws -> JSON {
        do {
            return try await peer.call(method, params, timeout: timeout)
        } catch let error as RPCError where error == .connectionClosed {
            throw AgentError.processExited(.codex, detail: await peer.transport.exitDetail())
        } catch let error as RPCError {
            throw CodexCatalog.requestError(error)
        }
    }
}

/// Owns the shared app-server process and routes what it sends to the session of each thread.
actor CodexServer {
    /// Notifications nothing here reads. Suppressing them keeps long turns cheap to decode.
    private static let ignoredNotifications = [
        "account/rateLimits/updated", "app/list/updated", "configWarning", "deprecationNotice",
        "guardianWarning", "hook/completed", "hook/started", "item/commandExecution/terminalInteraction",
        "item/fileChange/outputDelta", "item/fileChange/patchUpdated", "item/mcpToolCall/progress",
        "item/plan/delta", "item/reasoning/summaryPartAdded", "item/reasoning/textDelta",
        "mcpServer/startupStatus/updated", "model/rerouted", "rawResponse/completed",
        "rawResponseItem/completed", "remoteControl/status/changed", "skills/changed", "thread/compacted",
        "thread/settings/updated", "thread/status/changed", "turn/diff/updated", "turn/moderationMetadata",
        "warning",
    ]

    private let makeTransport: CodexTransportFactory
    private var lastConnectionID = 0
    /// The current process, or its handshake in progress, shared by everyone who asks meanwhile.
    private var connecting: (id: Int, task: Task<CodexConnection, any Error>)?
    private var sessions: [String: CodexSession] = [:]
    /// Sub-agents run in threads of their own, which belong to the session that spawned them.
    private var parentThreads: [String: String] = [:]

    init(makeTransport: @escaping CodexTransportFactory) {
        self.makeTransport = makeTransport
    }

    func connect() async throws -> CodexConnection {
        if let connecting { return try await connecting.task.value }
        lastConnectionID += 1
        let id = lastConnectionID
        let task = Task { try await self.open(id) }
        connecting = (id, task)
        do {
            return try await task.value
        } catch {
            forget(id)
            throw error
        }
    }

    func call(_ method: String, _ params: JSON = [:], timeout: Duration = .seconds(60)) async throws -> JSON {
        try await connect().call(method, params, timeout: timeout)
    }

    func register(_ session: CodexSession) throws {
        // The process may have died between connecting and now, in which case nobody would tell
        // the session about it.
        guard connecting?.id == session.connection.id else {
            throw AgentError.processExited(.codex, detail: nil)
        }
        sessions[session.key.id] = session
    }

    /// - Returns: Whether this session was the one receiving the thread's messages.
    func unregister(_ session: CodexSession) -> Bool {
        guard sessions[session.key.id] === session else { return false }
        sessions[session.key.id] = nil
        return true
    }

    func shutdown() async {
        let open = Array(sessions.values)
        sessions = [:]
        for session in open { await session.end() }
        guard let connecting else { return }
        self.connecting = nil
        (try? await connecting.task.value)?.peer.transport.terminate()
    }

    // MARK: Private

    private func open(_ id: Int) async throws -> CodexConnection {
        let transport = try await makeTransport()
        let connection = CodexConnection(id: id, peer: JSONRPCPeer(transport: transport))
        Task { [weak self] in
            for await message in connection.peer.incoming {
                await self?.route(message, from: connection)
            }
            await self?.connectionLost(connection)
        }
        do {
            _ = try await connection.call(
                "initialize",
                [
                    "clientInfo": ["name": "agentdesk", "title": "AgentDesk", "version": "0.1.0"] as JSON,
                    "capabilities": [
                        "experimentalApi": true,
                        "optOutNotificationMethods": Self.ignoredNotifications,
                    ] as JSON,
                ],
                timeout: .seconds(30)
            )
        } catch {
            transport.terminate()
            throw error
        }
        connection.peer.notify("initialized")
        return connection
    }

    private func forget(_ id: Int) {
        if connecting?.id == id { connecting = nil }
    }

    private func connectionLost(_ connection: CodexConnection) async {
        // Forget the process first, so that calls made from now on start a new one.
        forget(connection.id)
        let orphans = sessions.filter { $0.value.connection.id == connection.id }
        for threadID in orphans.keys { sessions[threadID] = nil }
        guard !orphans.isEmpty else { return }
        let detail = await connection.peer.transport.exitDetail()
        for session in orphans.values { await session.disconnected(detail: detail) }
    }

    private func route(_ message: JSONRPCPeer.Incoming, from connection: CodexConnection) async {
        switch message {
        case .notification("thread/started", let params):
            guard let profile = CodexAgentProfile(thread: params["thread"]), let parent = profile.parentID else {
                return
            }
            parentThreads[profile.threadID] = parent
            await ancestorSession(of: profile.threadID)?.adopt(profile)

        case .notification(let method, let params):
            guard let threadID = params["threadId"].string,
                  let session = sessions[threadID] ?? ancestorSession(of: threadID)
            else { return }
            // An agent spawned before this process started has not announced its thread here.
            for child in CodexAgentRoster.agentIDs(of: params["item"])
            where child != threadID && sessions[child] == nil && parentThreads[child] == nil {
                parentThreads[child] = threadID
            }
            await session.receive(method, params)

        case .request(let id, let method, let params):
            if let threadID = params["threadId"].string,
               let session = sessions[threadID] ?? ancestorSession(of: threadID),
               await session.handle(method, params, requestID: id) {
                return
            }
            // An unanswered request would block its turn for ever.
            connection.peer.reply(to: id, error: RPCError(code: -32_601, message: "AgentDesk 无法处理该请求"))

        case .response:
            break
        }
    }

    private func ancestorSession(of threadID: String) -> CodexSession? {
        var visited: Set<String> = [threadID]
        var current = threadID
        while let parent = parentThreads[current], visited.insert(parent).inserted {
            if let session = sessions[parent] { return session }
            current = parent
        }
        return nil
    }
}
