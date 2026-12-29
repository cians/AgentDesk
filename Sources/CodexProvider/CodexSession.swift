import AgentCore
import Foundation
import ProcessKit

/// A live connection to one Codex thread.
actor CodexSession: AgentSession {
    /// Live output beyond this is left to the completed item, which keeps head and tail.
    private static let liveOutputLimit = 32_000

    /// What the app currently shows of one thread: the session's own, or a sub-agent's.
    private struct Transcript {
        var shown = TranscriptBuffer()
        /// File change approvals only name the item; its changes were announced when it started.
        var announcedChanges: [String: [FileChange]] = [:]
        var summaryIndices: [String: Int] = [:]
    }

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
    private var steersInFlight = 0
    /// The end of the turn, held back until it is known whether the turn took in a message that
    /// was on its way; the app would otherwise send that message again.
    private var heldCompletion: JSON?
    /// The running turn of each thread, by thread ID.
    private var transcripts: [String: Transcript] = [:]
    private var roster = CodexAgentRoster()
    /// The tool item that started each sub-agent, as last shown, and the thread it is part of.
    private var starters: [String: (thread: String, item: TranscriptItem)] = [:]
    private var approvals: [String: CodexApproval] = [:]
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

    /// Takes over what history told about the sub-agents, whose spawns a resumed thread does not
    /// replay.
    func seed(_ roster: CodexAgentRoster) {
        self.roster = roster
    }

    /// A sub-agent's thread has started.
    func adopt(_ profile: CodexAgentProfile) {
        roster.adopt(profile)
        reemitStarter(of: profile.threadID)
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

    func steer(_ input: UserInput, id: String) async throws {
        guard !isClosed, !isDisconnected, let current = turn, let turnID = current.id, !current.wantsInterrupt
        else { throw AgentError.requestFailed("当前没有可以引导的任务。") }
        steersInFlight += 1
        defer {
            steersInFlight -= 1
            if steersInFlight == 0, let completed = heldCompletion {
                heldCompletion = nil
                completeTurn(completed)
            }
        }
        _ = try await connection.call("turn/steer", [
            "threadId": key.id,
            "expectedTurnId": turnID,
            "input": Self.encode(input),
        ])
        continuation.yield(.steered(id: id))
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
        resolveApprovals { _ in true }
        continuation.finish()
    }

    // MARK: From the server

    func disconnected(detail: String?) {
        guard !isClosed else { return }
        isDisconnected = true
        // A turn not yet acknowledged is settled by `send`, whose request is about to fail.
        if turn == nil || turn?.isAccepted == true { endDisconnected(detail: detail) }
    }

    /// Notifications of the session's thread and of its sub-agents' threads.
    func receive(_ method: String, _ params: JSON) {
        guard !isClosed else { return }
        if method.hasPrefix("item/") || method == "turn/plan/updated" || method == "error",
           let turnID = params["turnId"].string, abandonedTurnIDs.contains(turnID) {
            return
        }
        let thread = params["threadId"].string ?? key.id
        let isOwn = thread == key.id
        switch method {
        case "turn/started":
            if isOwn {
                turnStarted(id: params["turn"]["id"].string)
            } else {
                setAgent(thread, status: .running)
            }
        case "turn/completed":
            if isOwn {
                completeTurn(params["turn"])
            } else {
                completeAgentTurn(thread, params["turn"])
            }
        case "thread/closed":
            if !isOwn, roster.status(of: thread)?.isFinished == false { endAgent(thread, turnStatus: .completed) }
        case "item/started":
            itemStarted(params["item"], in: thread)
        case "item/completed":
            itemCompleted(params["item"], in: thread)
        case "item/agentMessage/delta":
            guard let id = params["itemId"].string, let delta = params["delta"].string else { return }
            if shown(id, in: thread) == nil {
                let message = AssistantMessage(text: "", isStreaming: true)
                emit(.item(TranscriptItem(id: id, content: .assistant(message))), in: thread)
            }
            emit(.textDelta(itemID: id, delta: delta), in: thread)
        case "item/reasoning/summaryTextDelta":
            appendReasoning(params, in: thread)
        case "item/commandExecution/outputDelta":
            guard let id = params["itemId"].string, let delta = params["delta"].string,
                  case .tool(let call) = shown(id, in: thread)?.content,
                  (call.output?.utf8.count ?? 0) < Self.liveOutputLimit
            else { return }
            emit(.textDelta(itemID: id, delta: delta.clippedForDisplay()), in: thread)
        case "turn/plan/updated":
            guard let turnID = params["turnId"].string else { return }
            emit(.item(CodexItemMapper.plan(turnID: turnID, steps: params["plan"])), in: thread)
        case "serverRequest/resolved":
            for (id, approval) in approvals where approval.rpcID == params["requestId"] {
                approvals[id] = nil
                approvalSettled(approval)
            }
        case "thread/name/updated":
            guard isOwn, let name = params["threadName"].string, !name.isEmpty else { return }
            continuation.yield(.titleChanged(name))
        case "thread/tokenUsage/updated":
            if isOwn { updateUsage(params["tokenUsage"]) }
        case "error":
            // A final error also fails the turn, which reports it.
            guard params["willRetry"].bool == true, let message = params["error"]["message"].string else { return }
            let id = "retry:\(params["turnId"].string ?? thread)"
            emit(.item(TranscriptItem(id: id, content: .notice(Notice(level: .warning, text: message)))), in: thread)
        default:
            break
        }
    }

    /// - Returns: `false` when the request cannot be handled and needs an error reply.
    func handle(_ method: String, _ params: JSON, requestID: JSON) -> Bool {
        if isClosed { return false }
        if let turnID = params["turnId"].string, abandonedTurnIDs.contains(turnID) { return false }
        let thread = params["threadId"].string ?? key.id
        let itemID = params["itemId"].string
        let changes = itemID.flatMap { transcripts[thread]?.announcedChanges[$0] } ?? []
        switch CodexApproval.make(method: method, params: params, requestID: requestID, changes: changes) {
        case .ask(var approval):
            if thread != key.id { approval.request.subagentID = thread }
            approvals[approval.request.id] = approval
            setStatus(of: itemID, in: thread, from: .running, to: .awaitingApproval)
            continuation.yield(.approvalRequested(approval.request))
            return true
        case .refuse(let result, let explanation):
            connection.peer.reply(to: requestID, result: result)
            let notice = Notice(level: .warning, text: explanation)
            emit(.item(TranscriptItem(id: UUID().uuidString, content: .notice(notice))), in: thread)
            return true
        case .unsupported:
            return false
        }
    }

    // MARK: Turns

    private func turnStarted(id: String?) {
        if turn != nil {
            turnAccepted(id: id)
        } else if let id, !abandonedTurnIDs.contains(id) {
            // Nobody asked for this one: Codex started it by itself.
            turn = Turn(id: id, isAccepted: true)
            continuation.yield(.turnStarted)
        }
    }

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
        guard steersInFlight == 0 else {
            heldCompletion = completed
            return
        }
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
        heldCompletion = nil
        interruptWatchdog?.cancel()
        let turnID = current.id ?? current.token.uuidString
        // A sub-agent may well go on, and keep waiting for its answer.
        resolveApprovals { $0.request.subagentID == nil }
        closeItems(in: key.id, turnStatus: status)
        if let error { emit(.item(CodexItemMapper.errorNotice(turnID: turnID, error: error)), in: key.id) }
        let end = CodexItemMapper.turnEnd(turnID: turnID, status: status, durationMs: durationMs)
        emit(.item(end), in: key.id)
        continuation.yield(.turnFinished(TurnResult(status: status, error: error, durationMs: durationMs)))
        transcripts[key.id] = nil
    }

    private func endDisconnected(detail: String?) {
        finishTurn(.failed, error: .processExited(.codex, detail: detail))
        for thread in Set(starters.keys).union(transcripts.keys)
        where thread != key.id && roster.status(of: thread)?.isFinished == false {
            endAgent(thread, turnStatus: .failed)
        }
        resolveApprovals { _ in true }
        continuation.finish()
    }

    // MARK: Sub-agents

    private func completeAgentTurn(_ thread: String, _ completed: JSON) {
        let status = CodexItemMapper.turnStatus(completed["status"]) ?? .completed
        closeItems(in: thread, turnStatus: status)
        if let turnID = completed["id"].string {
            if status == .failed {
                let error = CodexCatalog.turnError(completed["error"])
                emit(.item(CodexItemMapper.errorNotice(turnID: turnID, error: error)), in: thread)
            }
            let durationMs = completed["durationMs"].int
            emit(.item(CodexItemMapper.turnEnd(turnID: turnID, status: status, durationMs: durationMs)), in: thread)
        }
        endAgent(thread, turnStatus: status)
    }

    private func endAgent(_ thread: String, turnStatus: TurnSummary.Status) {
        resolveApprovals { $0.request.subagentID == thread }
        closeItems(in: thread, turnStatus: turnStatus)
        transcripts[thread] = nil
        let status: ToolCall.Status = switch turnStatus {
        case .completed: .completed
        case .interrupted: .cancelled
        case .failed: .failed
        }
        setAgent(thread, status: status)
    }

    private func setAgent(_ thread: String, status: ToolCall.Status) {
        if roster.observe(thread, status: status) { reemitStarter(of: thread) }
    }

    /// Shows the item that started an agent again, with what is now known about the agent.
    private func reemitStarter(of agent: String) {
        guard let starter = starters[agent], case .tool(var call) = starter.item.content,
              let index = call.subagents.firstIndex(where: { $0.id == agent }),
              call.subagents[index] != roster.subagent(agent)
        else { return }
        call.subagents[index] = roster.subagent(agent)
        var item = starter.item
        item.content = .tool(call)
        emit(.item(item), in: starter.thread)
    }

    /// Declines whatever is still open, in case the server is still waiting for it.
    private func resolveApprovals(where isOver: (CodexApproval) -> Bool) {
        for approval in approvals.values.filter(isOver) {
            approvals[approval.request.id] = nil
            if let reply = approval.reply(to: .deny(feedback: nil)) {
                connection.peer.reply(to: approval.rpcID, result: reply.result)
            }
            continuation.yield(.approvalResolved(id: approval.request.id))
        }
    }

    private func approvalSettled(_ approval: CodexApproval) {
        continuation.yield(.approvalResolved(id: approval.request.id))
        let thread = approval.request.subagentID ?? key.id
        setStatus(of: approval.request.itemID, in: thread, from: .awaitingApproval, to: .running)
    }

    // MARK: Items

    private func emit(_ event: AgentEvent, in thread: String) {
        transcripts[thread, default: Transcript()].shown.apply(event)
        if case .item(let item) = event, case .tool(let call) = item.content {
            for agent in call.subagents where starters[agent.id].map({ $0.item.id == item.id }) ?? true {
                starters[agent.id] = (thread, item)
            }
        }
        continuation.yield(thread == key.id ? event : .subagent(id: thread, event: event))
    }

    private func shown(_ itemID: String, in thread: String) -> TranscriptItem? {
        transcripts[thread]?.shown[itemID]
    }

    private func closeItems(in thread: String, turnStatus: TurnSummary.Status) {
        for item in transcripts[thread]?.shown.items ?? [] {
            if let closed = CodexItemMapper.closing(item, turnStatus: turnStatus) {
                emit(.item(closed), in: thread)
            }
        }
    }

    private func itemStarted(_ json: JSON, in thread: String) {
        if json["type"].string == "fileChange", let id = json["id"].string {
            let changes = CodexItemMapper.fileChanges(json["changes"])
            transcripts[thread, default: Transcript()].announcedChanges[id] = changes
        }
        show(json, in: thread, isStreaming: true)
    }

    private func itemCompleted(_ json: JSON, in thread: String) {
        if !show(json, in: thread, isStreaming: false),
           let id = json["id"].string, let item = shown(id, in: thread),
           let closed = CodexItemMapper.closing(item, turnStatus: .completed) {
            // Completed without content of its own: keep what was streamed.
            emit(.item(closed), in: thread)
        }
    }

    /// - Returns: Whether the item had anything to show.
    @discardableResult
    private func show(_ json: JSON, in thread: String, isStreaming: Bool) -> Bool {
        // What a sub-agent is told is not the user's own input, so the app has not added it.
        let isPrompt = thread != key.id && json["type"].string == "userMessage"
        let changed = roster.note(json)
        let mapped = isPrompt
            ? CodexItemMapper.userMessage(from: json)
            : CodexItemMapper.item(from: json, isStreaming: isStreaming)
        if let mapped { emit(.item(roster.decorating(mapped, from: json)), in: thread) }
        // A call such as `wait` reports on agents another item started.
        for agent in changed { reemitStarter(of: agent) }
        return mapped != nil
    }

    private func appendReasoning(_ params: JSON, in thread: String) {
        guard let id = params["itemId"].string, let delta = params["delta"].string else { return }
        let index = params["summaryIndex"].int ?? 0
        if shown(id, in: thread) == nil {
            let reasoning = Reasoning(text: "", isStreaming: true)
            emit(.item(TranscriptItem(id: id, content: .reasoning(reasoning))), in: thread)
        }
        let startsNewPart = transcripts[thread]?.summaryIndices[id].map { $0 != index } ?? false
        transcripts[thread]?.summaryIndices[id] = index
        emit(.textDelta(itemID: id, delta: startsNewPart ? "\n\n" + delta : delta), in: thread)
    }

    private func setStatus(of itemID: String?, in thread: String, from old: ToolCall.Status, to new: ToolCall.Status) {
        guard let itemID, var item = shown(itemID, in: thread), case .tool(var call) = item.content,
              call.status == old
        else { return }
        call.status = new
        item.content = .tool(call)
        emit(.item(item), in: thread)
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
