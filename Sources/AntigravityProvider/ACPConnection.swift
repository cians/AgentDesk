import AgentCore
import Foundation
import ProcessKit

/// What a session hears from its server, in wire order.
enum SessionMessage: Sendable {
    /// The `update` of a `session/update` notification.
    case update(JSON)
    case permission(id: JSON, params: JSON)
    /// Answer to `ACPConnection.submit`.
    case response(tag: String, Result<JSON, RPCError>)
    /// The server process is gone. Always last.
    case closed(detail: String?)
}

/// One consumer's share of a server connection.
struct SessionInbox: Sendable {
    let id = UUID()
    let sessionID: String
    let directory: String
    /// The MCP servers the session was given, in the form of `session/new`.
    let mcpServers: JSON
    let messages: AsyncStream<SessionMessage>
    fileprivate let continuation: AsyncStream<SessionMessage>.Continuation

    fileprivate init(sessionID: String, directory: String, mcpServers: JSON = []) {
        self.sessionID = sessionID
        self.directory = directory
        self.mcpServers = mcpServers
        (messages, continuation) = AsyncStream.makeStream()
    }

    fileprivate func close(detail: String?) {
        continuation.yield(.closed(detail: detail))
        continuation.finish()
    }
}

/// One running `agy acp` process. It serves many sessions and routes messages by `sessionId`. The
/// process ends with the last reference to the connection.
actor ACPConnection {
    private nonisolated let transport: any LineTransport
    private nonisolated let peer: JSONRPCPeer
    /// Live sessions.
    private var sessions: [String: SessionInbox] = [:]
    /// Running `session/load` calls. They receive a session's updates instead of the live session,
    /// which must not append a replay to what it already shows.
    private var replays: [String: SessionInbox] = [:]
    private var submissions: [String: SessionInbox] = [:]
    /// Parents of the sub-conversations loaded here.
    private var parents: [String: String] = [:]
    /// The conversations in the process's memory with the state it has read, see `ACPServer`. `nil`
    /// once a session here may have added to the conversation.
    private var readStates: [String: Date?] = [:]
    private var pendingCreations = 0
    /// Messages about sessions that `session/new` has not yet returned to us.
    private var unclaimed: [(sessionID: String, message: SessionMessage)] = []
    private(set) var isClosed = false

    private init(transport: any LineTransport) {
        self.transport = transport
        peer = JSONRPCPeer(transport: transport)
    }

    deinit { transport.terminate() }

    /// Connects and performs the handshake.
    static func open(_ transport: any LineTransport) async throws -> ACPConnection {
        let connection = ACPConnection(transport: transport)
        await connection.startRouting()
        do {
            _ = try await connection.call("initialize", [
                "protocolVersion": 1,
                "clientCapabilities": [
                    "fs": ["readTextFile": false, "writeTextFile": false] as JSON,
                    "terminal": false,
                ] as JSON,
                "clientInfo": ["name": "agentdesk", "title": "AgentDesk", "version": "0.1.0"] as JSON,
            ])
        } catch {
            transport.terminate()
            throw error
        }
        return connection
    }

    // MARK: Requests

    /// Throws `AgentError`.
    func call(_ method: String, _ params: JSON, timeout: Duration = .seconds(60)) async throws -> JSON {
        do {
            return try await peer.call(method, params, timeout: timeout)
        } catch let error as RPCError {
            throw await agentError(error)
        }
    }

    /// Sends a request whose answer arrives in `inbox`, behind everything the server said before it.
    func submit(_ method: String, _ params: JSON, tag: String, replyingTo inbox: SessionInbox) async throws {
        guard !isClosed else { throw await agentError(.connectionClosed) }
        submissions[tag] = inbox
        await peer.submit(method, params, tag: tag)
    }

    nonisolated func notify(_ method: String, _ params: JSON) {
        peer.notify(method, params)
    }

    nonisolated func reply(to id: JSON, result: JSON) {
        peer.reply(to: id, result: result)
    }

    nonisolated func terminate() {
        transport.terminate()
    }

    private func agentError(_ error: RPCError) async -> AgentError {
        let detail = error == .connectionClosed ? await transport.exitDetail() : nil
        return .antigravity(error, exitDetail: detail)
    }

    // MARK: Sessions

    /// Announces that the conversation is about to be loaded or resumed.
    /// - Returns: `false` when the process has an older copy in memory and would use that.
    func willRead(_ conversationID: String, lastChange: Date?) -> Bool {
        guard let known = readStates[conversationID] else {
            readStates.updateValue(lastChange, forKey: conversationID)
            return true
        }
        return known != nil && known == lastChange
    }

    /// Creates a conversation. This writes to disk at once, so only call it for a real session.
    func create(directory: String, mcpServers: JSON) async throws -> (result: JSON, inbox: SessionInbox) {
        pendingCreations += 1
        defer {
            pendingCreations -= 1
            if pendingCreations == 0 { unclaimed = [] }
        }
        let result = try await call("session/new", ["cwd": directory, "mcpServers": mcpServers])
        guard let sessionID = result["sessionId"].string else {
            throw AgentError.protocolViolation(.antigravity, detail: "新会话没有 ID")
        }
        return (result, attach(sessionID, directory: directory, mcpServers: mcpServers))
    }

    /// Makes the returned inbox the receiver of everything about a live session.
    func attach(_ sessionID: String, directory: String, mcpServers: JSON) -> SessionInbox {
        let inbox = SessionInbox(sessionID: sessionID, directory: directory, mcpServers: mcpServers)
        readStates.updateValue(nil, forKey: sessionID)
        for entry in unclaimed where entry.sessionID == sessionID { inbox.continuation.yield(entry.message) }
        unclaimed.removeAll { $0.sessionID == sessionID }
        if isClosed {
            inbox.close(detail: nil)
        } else {
            sessions[sessionID]?.continuation.finish()
            sessions[sessionID] = inbox
        }
        return inbox
    }

    func detach(_ inbox: SessionInbox) {
        if sessions[inbox.sessionID]?.id == inbox.id { sessions[inbox.sessionID] = nil }
        inbox.continuation.finish()
    }

    /// From now on a permission request of the sub-conversation belongs to its parent's session.
    func adopt(_ subconversationID: String, parent: String) {
        parents[subconversationID] = parent
    }

    /// The directory of the live session with this ID, if there is one.
    func liveDirectory(of sessionID: String) -> String? {
        sessions[sessionID]?.directory
    }

    /// The MCP servers of the live session with this ID.
    func liveServers(of sessionID: String) -> JSON? {
        sessions[sessionID]?.mcpServers
    }

    func beginReplay(_ sessionID: String, directory: String) -> SessionInbox {
        let inbox = SessionInbox(sessionID: sessionID, directory: directory)
        if isClosed {
            inbox.close(detail: nil)
        } else {
            replays[sessionID] = inbox
        }
        return inbox
    }

    func endReplay(_ inbox: SessionInbox) {
        if replays[inbox.sessionID]?.id == inbox.id { replays[inbox.sessionID] = nil }
        inbox.continuation.finish()
    }

    /// Closes a session on the server unless the app is using it.
    func release(_ sessionID: String) async {
        guard sessions[sessionID] == nil else { return }
        // Nothing depends on the outcome; a server that cannot close a session drops it on exit.
        _ = try? await call("session/close", ["sessionId": sessionID], timeout: .seconds(10))
    }

    // MARK: Routing

    private func startRouting() {
        Task { [weak self, peer] in
            for await message in peer.incoming { await self?.route(message) }
            await self?.disconnected()
        }
    }

    private func route(_ incoming: JSONRPCPeer.Incoming) {
        switch incoming {
        case .notification(let method, let params):
            guard method == "session/update", let sessionID = params["sessionId"].string else { return }
            let message = SessionMessage.update(params["update"])
            if let inbox = replays[sessionID] ?? sessions[sessionID] {
                inbox.continuation.yield(message)
            } else if pendingCreations > 0 {
                unclaimed.append((sessionID, message))
            }
        case .request(let id, let method, let params):
            guard method == "session/request_permission", let sessionID = params["sessionId"].string else {
                peer.reply(to: id, error: RPCError(code: -32_601, message: "Method not supported"))
                return
            }
            if let inbox = sessions[sessionID] {
                inbox.continuation.yield(.permission(id: id, params: params))
            } else if let inbox = parents[sessionID].flatMap({ sessions[$0] }),
                      let callID = params["toolCall"]["toolCallId"].string {
                // Name the call the way `agy` does when it forwards it to the parent itself.
                let call = params["toolCall"].setting("toolCallId", to: "\(sessionID):\(callID)")
                inbox.continuation.yield(.permission(id: id, params: params.setting("toolCall", to: call)))
            } else if pendingCreations > 0 {
                unclaimed.append((sessionID, .permission(id: id, params: params)))
            } else {
                peer.reply(to: id, result: ["outcome": ["outcome": "cancelled"] as JSON])
            }
        case .response(let tag, let result):
            submissions.removeValue(forKey: tag)?.continuation.yield(.response(tag: tag, result))
        }
    }

    private func disconnected() async {
        isClosed = true
        let detail = await transport.exitDetail()
        for inbox in Array(sessions.values) + Array(replays.values) { inbox.close(detail: detail) }
        sessions = [:]
        replays = [:]
        submissions = [:]
    }
}
