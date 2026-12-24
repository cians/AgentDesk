import AgentCore
import Foundation
import ProcessKit

/// A live connection to one Codex thread.
actor CodexSession: AgentSession {
    /// Live output beyond this is left to the completed item, which keeps head and tail.
    private static let liveOutputLimit = 32_000

    private struct Turn {
        let token = UUID()
        var id: String?
        /// The server has acknowledged the turn, so it is owed a `.turnFinished`.
        var isAccepted = false
        var wantsInterrupt = false
    }

    nonisolated let key: SessionKey
    nonisolated let events: AsyncStream<AgentEvent>
    nonisolated let connection: CodexConnection

    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let server: CodexServer
    private let interruptTimeout: Duration

    private var turn: Turn?
    /// Turns given up on locally, whose late messages must not bring them back.
    private var abandonedTurnIDs: Set<String> = []
    private var interruptWatchdog: Task<Void, Never>?
    /// The items of the running turn as the app currently shows them.
    private var shown = TranscriptBuffer()
    private var approvals: [String: CodexApproval] = [:]
    /// File change approvals only name the item; its changes were announced when it started.
    private var announcedChanges: [String: [FileChange]] = [:]
    private var summaryIndices: [String: Int] = [:]
    private var usedTokens: Int?
    private var windowTokens: Int?
    private var firstRequestTokens: Int?
    private var firstPrompt: String?
    private var isClosed = false
    private var isDisconnected = false

    init(threadID: String, connection: CodexConnection, server: CodexServer, interruptTimeout: Duration) {
        key = SessionKey(.codex, threadID)
        self.connection = connection
        self.server = server
        self.interruptTimeout = interruptTimeout
        (events, continuation) = AsyncStream.makeStream()
    }

    /// Takes over what a resumed thread already used, so that the context is known before a turn.
    func restore(from thread: JSON) {
        firstPrompt = thread["preview"].string.flatMap(CodexItemMapper.typedText)
        guard let path = thread["path"].string, let counts = RolloutReader.tokenCounts(atPath: path) else { return }
        firstRequestTokens = counts.first.inputTokens
        // A notification that arrived while resuming is newer than the file.
        if usedTokens == nil {
            usedTokens = counts.last.usedTokens
            windowTokens = counts.last.windowTokens
        }
    }

    // MARK: AgentSession

    func send(_ input: UserInput, settings: TurnSettings) async throws {
        if isDisconnected { throw AgentError.processExited(.codex, detail: nil) }
        if isClosed { throw AgentError.requestFailed("会话已关闭") }
        guard turn == nil else { throw AgentError.requestFailed("上一轮尚未结束") }

        let pending = Turn()
        turn = pending
        if firstPrompt == nil { firstPrompt = input.promptText }
        let permissions = CodexPermissions(settings.permissionMode)
        do {
            let response = try await connection.call("turn/start", [
                "threadId": key.id,
                "input": Self.encode(input),
                "model": settings.modelID,
                "effort": settings.effort?.rawValue,
                "approvalPolicy": permissions.approvalPolicy,
                "approvalsReviewer": permissions.approvalsReviewer,
                "sandboxPolicy": permissions.sandboxPolicy,
            ])
            // Otherwise the turn has already been reported as finished.
            guard turn?.token == pending.token else { return }
            turnAccepted(id: response["turn"]["id"].string)
            if isDisconnected { endDisconnected(detail: await connection.peer.transport.exitDetail()) }
        } catch {
            guard let turn, turn.token == pending.token else { return }
            // `turn/started` proves the server took the turn even though the reply got lost.
            if turn.isAccepted { return }
            self.turn = nil
            if isDisconnected { continuation.finish() }
            throw error
        }
    }

    func interrupt() async {
        guard var current = turn, !current.wantsInterrupt else { return }
        current.wantsInterrupt = true
        turn = current
        if let id = current.id { requestInterrupt(of: id) }
        let token = current.token
        interruptWatchdog = Task { [weak self, interruptTimeout] in
            guard (try? await Task.sleep(for: interruptTimeout)) != nil else { return }
            await self?.abandonTurn(token)
        }
    }

    func respond(to requestID: String, with decision: ApprovalDecision) async {
        guard let approval = approvals[requestID], let reply = approval.reply(to: decision) else { return }
        approvals[requestID] = nil
        connection.peer.reply(to: approval.rpcID, result: reply.result)
        approvalSettled(approval)
        if let feedback = reply.feedback, let turnID = turn?.id {
            // Decisions carry no text, so the feedback joins the running turn as further input.
            let params: JSON = [
                "threadId": key.id,
                "expectedTurnId": turnID,
                "input": [["type": "text", "text": feedback] as JSON],
            ]
            // The turn may end first; then there is nothing left to steer.
            Task { [connection] in _ = try? await connection.call("turn/steer", params) }
        }
    }

    func contextUsage() async -> ContextUsage? {
        guard let usedTokens, let windowTokens else { return nil }
        return .estimating(
            usedTokens: usedTokens, windowTokens: windowTokens,
            firstRequestTokens: firstRequestTokens, firstPrompt: firstPrompt
        )
    }

    func close() async {
        guard !isClosed else { return }
        let runningTurn = turn?.id
        end()
        guard await server.unregister(self), !isDisconnected else { return }
        // Nobody will be watching, so the turn must not go on by itself.
        if let runningTurn {
            _ = try? await connection.call(
                "turn/interrupt", ["threadId": key.id, "turnId": runningTurn], timeout: .seconds(5)
            )
        }
        _ = try? await connection.call("thread/unsubscribe", ["threadId": key.id], timeout: .seconds(5))
    }

    /// Settles everything the app is waiting for without talking to the server, which is all there
    /// is to do when the process is about to go.
    func end() {
        guard !isClosed else { return }
        isClosed = true
        finishTurn(.interrupted)
        resolveApprovals()
        continuation.finish()
    }

    // MARK: From the server

    func disconnected(detail: String?) {
        guard !isClosed else { return }
        isDisconnected = true
        // A turn not yet acknowledged is settled by `send`, whose request is about to fail.
        if turn == nil || turn?.isAccepted == true { endDisconnected(detail: detail) }
    }

    func receive(_ method: String, _ params: JSON) {
        guard !isClosed else { return }
        if method.hasPrefix("item/") || method == "turn/plan/updated" || method == "error",
           let turnID = params["turnId"].string, abandonedTurnIDs.contains(turnID) {
            return
        }
        switch method {
        case "turn/started":
            turnAccepted(id: params["turn"]["id"].string)
        case "turn/completed":
            completeTurn(params["turn"])
        case "item/started":
            itemStarted(params["item"])
        case "item/completed":
            itemCompleted(params["item"])
        case "item/agentMessage/delta":
            guard let id = params["itemId"].string, let delta = params["delta"].string else { return }
            if shown[id] == nil {
                emit(.item(TranscriptItem(id: id, content: .assistant(AssistantMessage(text: "", isStreaming: true)))))
            }
            emit(.textDelta(itemID: id, delta: delta))
        case "item/reasoning/summaryTextDelta":
            appendReasoning(params)
        case "item/commandExecution/outputDelta":
            guard let id = params["itemId"].string, let delta = params["delta"].string,
                  case .tool(let call) = shown[id]?.content,
                  (call.output?.utf8.count ?? 0) < Self.liveOutputLimit
            else { return }
            emit(.textDelta(itemID: id, delta: delta.clippedForDisplay()))
        case "turn/plan/updated":
            guard let turnID = params["turnId"].string else { return }
            emit(.item(CodexItemMapper.plan(turnID: turnID, steps: params["plan"])))
        case "serverRequest/resolved":
            for (id, approval) in approvals where approval.rpcID == params["requestId"] {
                approvals[id] = nil
                approvalSettled(approval)
            }
        case "thread/name/updated":
            if let name = params["threadName"].string, !name.isEmpty { continuation.yield(.titleChanged(name)) }
        case "thread/tokenUsage/updated":
            updateUsage(params["tokenUsage"])
        case "error":
            // A final error also fails the turn, which reports it.
            guard params["willRetry"].bool == true, let message = params["error"]["message"].string else { return }
            let id = "retry:\(params["turnId"].string ?? key.id)"
            emit(.item(TranscriptItem(id: id, content: .notice(Notice(level: .warning, text: message)))))
        default:
            break
        }
    }

    /// Sub-agent threads share this session only for the sake of their approval prompts.
    func receiveFromSubagent(_ method: String, _ params: JSON) {
        switch method {
        case "item/started": announceChanges(of: params["item"])
        case "serverRequest/resolved": receive(method, params)
        default: break
        }
    }

    /// - Returns: `false` when the request cannot be handled and needs an error reply.
    func handle(_ method: String, _ params: JSON, requestID: JSON) -> Bool {
        if isClosed { return false }
        if let turnID = params["turnId"].string, abandonedTurnIDs.contains(turnID) { return false }
        let itemID = params["itemId"].string
        let changes = itemID.flatMap { announcedChanges[$0] } ?? []
        switch CodexApproval.make(method: method, params: params, requestID: requestID, changes: changes) {
        case .ask(let approval):
            approvals[approval.request.id] = approval
            setStatus(of: itemID, from: .running, to: .awaitingApproval)
            continuation.yield(.approvalRequested(approval.request))
            return true
        case .refuse(let result, let explanation):
            connection.peer.reply(to: requestID, result: result)
            emit(.item(TranscriptItem(
                id: UUID().uuidString, content: .notice(Notice(level: .warning, text: explanation))
            )))
            return true
        case .unsupported:
            return false
        }
    }

    // MARK: Turns

    private func turnAccepted(id: String?) {
        guard var current = turn else { return }
        current.isAccepted = true
        if current.id == nil, let id {
            current.id = id
            if current.wantsInterrupt { requestInterrupt(of: id) }
        }
        turn = current
    }

    private func requestInterrupt(of turnID: String) {
        let params: JSON = ["threadId": key.id, "turnId": turnID]
        // Failure is covered by the watchdog.
        Task { [connection] in _ = try? await connection.call("turn/interrupt", params) }
    }

    /// The server did not confirm an interruption in time.
    private func abandonTurn(_ token: UUID) {
        guard let turn, turn.token == token else { return }
        if let id = turn.id { abandonedTurnIDs.insert(id) }
        finishTurn(.interrupted)
    }

    private func completeTurn(_ completed: JSON) {
        guard let current = turn, let id = completed["id"].string else { return }
        guard current.id == id || current.id == nil && !abandonedTurnIDs.contains(id) else { return }
        turn?.id = id
        let status = CodexItemMapper.turnStatus(completed["status"]) ?? .completed
        finishTurn(
            status,
            error: status == .failed ? CodexCatalog.turnError(completed["error"]) : nil,
            durationMs: completed["durationMs"].int
        )
    }

    private func finishTurn(_ status: TurnSummary.Status, error: AgentError? = nil, durationMs: Int? = nil) {
        guard let current = turn else { return }
        turn = nil
        interruptWatchdog?.cancel()
        let turnID = current.id ?? current.token.uuidString
        resolveApprovals()
        for item in shown.items {
            if let closed = CodexItemMapper.closing(item, turnStatus: status) { emit(.item(closed)) }
        }
        if let error { emit(.item(CodexItemMapper.errorNotice(turnID: turnID, error: error))) }
        emit(.item(CodexItemMapper.turnEnd(turnID: turnID, status: status, durationMs: durationMs)))
        continuation.yield(.turnFinished(TurnResult(status: status, error: error, durationMs: durationMs)))
        shown = TranscriptBuffer()
        announcedChanges = [:]
        summaryIndices = [:]
    }

    private func endDisconnected(detail: String?) {
        finishTurn(.failed, error: .processExited(.codex, detail: detail))
        resolveApprovals()
        continuation.finish()
    }

    /// Declines whatever is still open, in case the server is still waiting for it.
    private func resolveApprovals() {
        for approval in approvals.values {
            if let reply = approval.reply(to: .deny(feedback: nil)) {
                connection.peer.reply(to: approval.rpcID, result: reply.result)
            }
            continuation.yield(.approvalResolved(id: approval.request.id))
        }
        approvals = [:]
    }

    private func approvalSettled(_ approval: CodexApproval) {
        continuation.yield(.approvalResolved(id: approval.request.id))
        setStatus(of: approval.request.itemID, from: .awaitingApproval, to: .running)
    }

    // MARK: Items

    private func emit(_ event: AgentEvent) {
        shown.apply(event)
        continuation.yield(event)
    }

    private func itemStarted(_ json: JSON) {
        announceChanges(of: json)
        if let item = CodexItemMapper.item(from: json, isStreaming: true) { emit(.item(item)) }
    }

    private func itemCompleted(_ json: JSON) {
        if let item = CodexItemMapper.item(from: json, isStreaming: false) {
            emit(.item(item))
        } else if let id = json["id"].string, let item = shown[id],
                  let closed = CodexItemMapper.closing(item, turnStatus: .completed) {
            // Completed without content of its own: keep what was streamed.
            emit(.item(closed))
        }
    }

    private func announceChanges(of item: JSON) {
        guard item["type"].string == "fileChange", let id = item["id"].string else { return }
        announcedChanges[id] = CodexItemMapper.fileChanges(item["changes"])
    }

    private func appendReasoning(_ params: JSON) {
        guard let id = params["itemId"].string, let delta = params["delta"].string else { return }
        let index = params["summaryIndex"].int ?? 0
        if shown[id] == nil {
            emit(.item(TranscriptItem(id: id, content: .reasoning(Reasoning(text: "", isStreaming: true)))))
        }
        let startsNewPart = summaryIndices[id].map { $0 != index } ?? false
        summaryIndices[id] = index
        emit(.textDelta(itemID: id, delta: startsNewPart ? "\n\n" + delta : delta))
    }

    private func setStatus(of itemID: String?, from old: ToolCall.Status, to new: ToolCall.Status) {
        guard let itemID, var item = shown[itemID], case .tool(var call) = item.content, call.status == old
        else { return }
        call.status = new
        item.content = .tool(call)
        emit(.item(item))
    }

    private func updateUsage(_ tokenUsage: JSON) {
        let last = tokenUsage["last"]
        guard let used = last["totalTokens"].int else { return }
        if firstRequestTokens == nil { firstRequestTokens = last["inputTokens"].int ?? used }
        usedTokens = used
        windowTokens = tokenUsage["modelContextWindow"].int ?? windowTokens
        guard let windowTokens else { return }
        continuation.yield(.contextUsage(.estimating(
            usedTokens: used, windowTokens: windowTokens,
            firstRequestTokens: firstRequestTokens, firstPrompt: firstPrompt
        )))
    }

    private static func encode(_ input: UserInput) -> [JSON] {
        var encoded: [JSON] = []
        if !input.promptText.isEmpty { encoded.append(["type": "text", "text": input.promptText]) }
        for image in input.images {
            if let path = image.path {
                encoded.append(["type": "localImage", "path": path])
            } else if let url = image.dataURL {
                encoded.append(["type": "image", "url": url])
            }
        }
        return encoded
    }
}
