import AgentCore
import Foundation
import ProcessKit

/// A live conversation on an `agy acp` server.
actor AntigravitySession: AgentSession {
    nonisolated let key: SessionKey
    nonisolated let events: AsyncStream<AgentEvent>

    private struct Turn {
        let number: Int
        /// Started by the client, so no prompt response will end it. A prompt sent meanwhile joins
        /// the turn, which then ends like any other.
        var isSpontaneous = false
        /// `send` has not handed over the prompt yet and alone decides what becomes of the turn.
        var isSending = false
        let start = ContinuousClock.now
        /// Set once the prompt is on its way; from then on the turn must end with `.turnFinished`.
        var promptTag: String?
        /// Whether that prompt has reached the transport. A cancellation must not overtake it.
        var isPromptSent = false
        /// Reasons the user gave for denials, to be sent when the current prompt returns.
        var feedback: [String] = []
        /// Prompts sent while it runs that no step has followed yet.
        var steers: [Steer] = []
        var isInterrupted = false
        var interruptWatchdog: Task<Void, Never>?
    }

    /// A prompt sent during a turn takes the turn over: the previous prompt is answered at once
    /// although the work goes on, and the response to the new one ends the turn.
    private struct Steer {
        var id: String
        var promptTag: String
        /// The prompt it took over from, until that is answered.
        var previousTag: String?
    }

    private struct Approval {
        struct Option {
            var id: String
            var kind: String
            var name: String
        }

        var rpcID: JSON
        /// The sub-conversation whose call this is.
        var subconversationID: String?
        var toolCallID: String
        var options: [Option]

        func option(_ kind: String) -> String? {
            options.first { $0.kind == kind }?.id
        }

        /// `agy` also has "always allow" choices that are written to the user's settings. Only one
        /// that ends with the conversation may be offered as a session grant.
        var sessionGrant: String? {
            options.first { option in
                option.kind == "allow_always"
                    && !["persist", "settings", "global"].contains { option.name.lowercased().contains($0) }
            }?.id
        }
    }

    private let connection: ACPConnection
    private let inbox: SessionInbox
    private let store: AntigravityStore
    private let index: ConversationIndex
    private let directory: SubagentDirectory
    private let pollInterval: Duration
    private let namespace = String(UUID().uuidString.prefix(8))
    private let interruptTimeout: Duration
    private let isNew: Bool
    private let continuation: AsyncStream<AgentEvent>.Continuation

    /// Current value and offered values of each `configOptions` entry.
    private var options: [String: (current: String?, values: [String])]
    private var mapper: UpdateMapper
    /// Calls of sub-agents that reach this session, by sub-conversation.
    private var subagentMappers: [String: (id: Subagent.ID, mapper: UpdateMapper)] = [:]
    /// How often the index has not yet listed the agent of a call.
    private var unmatchedPolls: [String: Int] = [:]
    private var lastActivity = ContinuousClock.now
    /// The step whose text or thoughts arrived last.
    private var lastMessageID: String?
    private var watcher: Task<Void, Never>?
    private var permissionMode = PermissionMode.ask
    private var turn: Turn?
    private var turnCount = 0
    private var promptCount = 0
    /// The prompt of a turn that was given up on; what it still produces is dropped.
    private var abandonedTag: String?
    private var approvals: [String: Approval] = [:]
    private var baseline: ContextBaseline?
    private var firstPrompt: String?
    private var usage: ContextUsage?
    private var commands: [SlashCommand] = []
    private var exitError: AgentError?
    private var isClosed = false

    init(
        connection: ACPConnection,
        inbox: SessionInbox,
        store: AntigravityStore,
        index: ConversationIndex,
        directory: SubagentDirectory,
        configOptions: JSON,
        baseline: ContextBaseline?,
        isNew: Bool,
        interruptTimeout: Duration,
        pollInterval: Duration
    ) {
        self.connection = connection
        self.inbox = inbox
        self.store = store
        self.index = index
        self.directory = directory
        self.pollInterval = pollInterval
        mapper = UpdateMapper(namespace: namespace, conversationID: inbox.sessionID, isLive: true)
        self.baseline = baseline
        self.isNew = isNew
        self.interruptTimeout = interruptTimeout
        options = Self.parse(configOptions)
        key = SessionKey(.antigravity, inbox.sessionID)
        (events, continuation) = AsyncStream.makeStream()
    }

    /// Starts consuming the inbox. Call once, right after `init`.
    func listen() {
        Task { [weak self, messages = inbox.messages] in
            for await message in messages { await self?.receive(message) }
        }
    }

    // MARK: AgentSession

    func send(_ input: UserInput, settings: TurnSettings) async throws {
        try requireConnection()
        // A turn the client started on its own takes the prompt in and ends with it.
        let spontaneous = turn
        guard spontaneous?.isSpontaneous != false else { throw AgentError.requestFailed("上一轮对话尚未结束。") }
        turnCount += 1
        let number = turnCount
        turn = Turn(number: number, isSpontaneous: spontaneous != nil, isSending: true)
        abandonedTag = nil
        permissionMode = settings.permissionMode

        let blocks: [JSON]
        do {
            blocks = try PromptContent.blocks(for: input)
            try await apply(settings)
            try requireConnection()
        } catch {
            if turn?.number == number { turn = spontaneous }
            throw error
        }
        if promptCount == 0 { firstPrompt = input.promptText }
        mapper.beginTurn()
        if turn?.isInterrupted == true {
            if spontaneous != nil {
                connection.notify("session/cancel", ["sessionId": key.id])
                abandonedTag = "spontaneous"
            }
            finishTurn(.interrupted)
        } else {
            do {
                try await submit(blocks)
            } catch {
                // A disconnect handled meanwhile has already ended the turn.
                guard turn?.number == number else { return }
                turn = spontaneous
                throw error
            }
        }
    }

    func steer(_ input: UserInput, id: String) async throws {
        try requireConnection()
        guard let current = turn, !current.isInterrupted, !current.isSending,
              current.isPromptSent || current.isSpontaneous
        else { throw AgentError.requestFailed("当前没有可以引导的任务。") }
        let blocks = try PromptContent.blocks(for: input)
        turn?.steers.append(Steer(id: id, promptTag: nextPromptTag, previousTag: current.promptTag))
        do {
            try await submit(blocks)
        } catch {
            if turn?.number == current.number { withdrawSteer(id) }
            throw error
        }
    }

    func interrupt() async {
        guard let current = turn, !current.isInterrupted else { return }
        turn?.isInterrupted = true
        if current.isSpontaneous, !current.isSending {
            // There is no response to wait for.
            connection.notify("session/cancel", ["sessionId": key.id])
            abandonedTag = "spontaneous"
            finishTurn(.interrupted)
        } else if current.isPromptSent {
            // Otherwise whoever is sending the prompt cancels it right after.
            cancelPrompt()
        }
    }

    func respond(to requestID: String, with decision: ApprovalDecision) async {
        guard let approval = approvals.removeValue(forKey: requestID) else { return }
        var verdict: ToolCall.Status?
        let option: String?
        switch decision {
        case .allow:
            option = approval.option("allow_once")
        case .allowForSession:
            option = approval.sessionGrant ?? approval.option("allow_once")
        case .deny(let feedback):
            option = approval.option("reject_once")
            verdict = .declined
            if let feedback, !feedback.isEmpty { turn?.feedback.append(feedback) }
        case .answers:
            // `agy` asks its questions in the chat, never through a permission request.
            option = nil
            verdict = .declined
        }
        answer(approval.rpcID, with: option)
        resolve(approval, verdict: verdict)
        emit(.approvalResolved(id: requestID))
    }

    func contextUsage() async -> ContextUsage? {
        usage
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        watcher?.cancel()
        if turn?.promptTag != nil || turn?.isSpontaneous == true {
            connection.notify("session/cancel", ["sessionId": key.id])
            finishTurn(.interrupted)
        }
        cancelApprovals()
        if exitError == nil {
            // The process releases the session on exit if this fails.
            _ = try? await connection.call("session/close", ["sessionId": key.id], timeout: .seconds(10))
        }
        await connection.detach(inbox)
        continuation.finish()
    }

    // MARK: Sending

    private func requireConnection() throws {
        if let exitError { throw exitError }
        if isClosed { throw AgentError.requestFailed("会话已关闭。") }
    }

    private func apply(_ settings: TurnSettings) async throws {
        // Model first: the thinking levels on offer depend on it.
        if let model = settings.modelID {
            try await set("model", to: model)
        }
        if let effort = settings.effort?.rawValue, options["thought_level"]?.values.contains(effort) == true {
            try await set("thought_level", to: effort)
        }
        let mode = switch settings.permissionMode {
        case .plan: "plan"
        // The server has no mode that never asks; the session answers instead.
        case .ask, .fullAccess: "default"
        case .acceptEdits: "accept-edits"
        case .auto: "auto"
        }
        try await set("mode", to: mode)
    }

    private func set(_ option: String, to value: String) async throws {
        guard options[option]?.current != value else { return }
        let result = try await connection.call(
            "session/set_config_option", ["sessionId": key.id, "configId": option, "value": value]
        )
        if result["configOptions"].isNull {
            options[option] = (value, options[option]?.values ?? [])
        } else {
            options = Self.parse(result["configOptions"])
        }
    }

    private static func parse(_ configOptions: JSON) -> [String: (current: String?, values: [String])] {
        (configOptions.array ?? []).reduce(into: [:]) { result, option in
            guard let id = option["id"].string else { return }
            result[id] = (
                option["currentValue"].string, (option["options"].array ?? []).compactMap { $0["value"].string }
            )
        }
    }

    private var nextPromptTag: String { "\(inbox.id)-\(promptCount + 1)" }

    private func submit(_ blocks: [JSON]) async throws {
        let tag = nextPromptTag
        promptCount += 1
        turn?.promptTag = tag
        turn?.isPromptSent = false
        turn?.isSpontaneous = false
        turn?.isSending = false
        try await connection.submit(
            "session/prompt", ["sessionId": key.id, "prompt": blocks.json], tag: tag, replyingTo: inbox
        )
        // The turn may have ended while the prompt was on its way.
        guard turn?.promptTag == tag else { return }
        turn?.isPromptSent = true
        if turn?.isInterrupted == true { cancelPrompt() }
    }

    /// The turn goes on with the prompt before.
    private func withdrawSteer(_ id: String) {
        guard let index = turn?.steers.firstIndex(where: { $0.id == id }),
              let steer = turn?.steers.remove(at: index)
        else { return }
        turn?.promptTag = steer.previousTag
        turn?.isPromptSent = steer.previousTag != nil
        turn?.isSpontaneous = steer.previousTag == nil
    }

    /// Nothing announces that the model has seen a message sent during the turn, but it is part of
    /// every request from then on. Stopped before the next step, the conversation never gets it.
    private func settleSteers() {
        for steer in turn?.steers ?? [] { emit(.steered(id: steer.id)) }
        turn?.steers = []
    }

    private func cancelPrompt() {
        guard let number = turn?.number else { return }
        connection.notify("session/cancel", ["sessionId": key.id])
        cancelApprovals()
        turn?.interruptWatchdog = Task { [weak self, interruptTimeout] in
            guard (try? await Task.sleep(for: interruptTimeout)) != nil else { return }
            await self?.abandonTurn(number)
        }
    }

    // MARK: Receiving

    private func receive(_ message: SessionMessage) async {
        guard !isClosed else { return }
        switch message {
        case .update(let update): receive(update)
        case .permission(let id, let params): receivePermission(id: id, params: params)
        case .response(let tag, let result): await receiveResponse(tag: tag, result: result)
        case .closed(let detail): disconnected(detail: detail)
        }
    }

    private func receive(_ update: JSON) {
        switch update["sessionUpdate"].string {
        case "config_option_update":
            options = Self.parse(update["configOptions"])
        case "session_info_update":
            if let title = update["title"].string, !title.isEmpty { emit(.titleChanged(title)) }
        case "available_commands_update":
            let available = (update["availableCommands"].array ?? []).compactMap { command in
                command["name"].string.map {
                    SlashCommand(
                        name: $0, detail: command["description"].string ?? "",
                        argumentHint: command["input"]["hint"].string
                    )
                }
            }
            guard available != commands else { return }
            commands = available
            emit(.commandsChanged(available))
        case "usage_update":
            receiveUsage(update)
        default:
            guard turn != nil || abandonedTag == nil else { return }
            receiveContent(update)
        }
    }

    private func receiveContent(_ update: JSON) {
        lastActivity = .now
        let toolCallID = update["toolCallId"].string
        if let (subconversationID, callID) = toolCallID.flatMap(forwarded) {
            apply(to: subconversationID) { $0.apply(update.setting("toolCallId", to: callID)) }
            return
        }
        // Late news about an old call is not a new turn.
        let isWork = switch update["sessionUpdate"].string {
        case "agent_message_chunk", "agent_thought_chunk", "plan": true
        case "tool_call": toolCallID.map { !mapper.contains($0) } ?? false
        default: false
        }
        if isWork { startSpontaneousTurn() }
        switch update["sessionUpdate"].string {
        case "agent_message_chunk", "agent_thought_chunk":
            guard let id = update["messageId"].string, id != lastMessageID else { break }
            lastMessageID = id
            settleSteers()
        case "tool_call" where isWork:
            settleSteers()
        default:
            break
        }
        emit(mapper.apply(update))
        if update["name"].string == "invoke_subagent" {
            directory.record(mapper.subagentCalls, of: key.id, isComplete: isNew)
            watch()
        }
    }

    private func receiveUsage(_ update: JSON) {
        let request = update["_meta"]["antigravity"]["turnUsage"]
        // The counts add up over a turn, so only the first report is the first request.
        if isNew, baseline == nil, promptCount == 1, let input = request["inputTokens"].int {
            baseline = ContextBaseline(
                firstRequestTokens: input + (request["cachedReadTokens"].int ?? 0), firstPrompt: firstPrompt
            )
        }
        guard let usage = ContextUsage.antigravity(update, baseline: baseline) else { return }
        self.usage = usage
        emit(.contextUsage(usage))
    }

    private func receivePermission(id: JSON, params: JSON) {
        var toolCall = params["toolCall"]
        guard var toolCallID = toolCall["toolCallId"].string,
              turn.map({ !$0.isInterrupted }) ?? (abandonedTag == nil)
        else { return answer(id, with: nil) }
        var subconversationID: String?
        if let (conversation, callID) = forwarded(toolCallID) {
            subconversationID = conversation
            toolCallID = callID
            toolCall = toolCall.setting("toolCallId", to: callID)
        } else {
            startSpontaneousTurn()
        }

        let options = (params["options"].array ?? []).compactMap { option -> Approval.Option? in
            guard let optionID = option["optionId"].string, let kind = option["kind"].string else { return nil }
            return Approval.Option(id: optionID, kind: kind, name: option["name"].string ?? "")
        }
        let approval = Approval(
            rpcID: id, subconversationID: subconversationID, toolCallID: toolCallID, options: options
        )
        apply(to: subconversationID) { $0.awaitApproval(toolCall) }
        let isHostTool = toolCall["rawInput"]["ServerName"].string == HostTools.serverName
        if permissionMode == .fullAccess || isHostTool, let allow = approval.option("allow_once") {
            answer(id, with: allow)
            resolve(approval, verdict: nil)
            return
        }
        let subagent = subconversationID.flatMap { subagentMappers[$0] }
        guard let tool = (subagent?.mapper ?? mapper).toolCall(id: toolCallID) else { return answer(id, with: nil) }
        let requestID = UUID().uuidString
        approvals[requestID] = approval
        let subject: ApprovalRequest.Subject = switch tool.kind {
        case .command:
            .command(
                toolCall["rawInput"]["CommandLine"].string ?? tool.title,
                directory: toolCall["rawInput"]["Cwd"].string ?? inbox.directory
            )
        case .edit where !tool.fileChanges.isEmpty:
            .fileChanges(tool.fileChanges)
        default:
            .tool(name: tool.kind == .mcp ? tool.title : tool.name, input: tool.input ?? tool.title)
        }
        emit(.approvalRequested(ApprovalRequest(
            id: requestID, itemID: toolCallID, subagentID: subagent?.id, subject: subject, reason: tool.detail,
            sessionGrantLabel: approval.sessionGrant == nil ? nil : "本会话内不再询问"
        )))
    }

    private func answer(_ rpcID: JSON, with optionID: String?) {
        let outcome: JSON = if let optionID {
            ["outcome": "selected", "optionId": optionID]
        } else {
            ["outcome": "cancelled"]
        }
        connection.reply(to: rpcID, result: ["outcome": outcome])
    }

    private func cancelApprovals() {
        for (requestID, approval) in approvals {
            answer(approval.rpcID, with: nil)
            resolve(approval, verdict: .cancelled)
            emit(.approvalResolved(id: requestID))
        }
        approvals = [:]
    }

    private func receiveResponse(tag: String, result: Result<JSON, RPCError>) async {
        if tag == abandonedTag { abandonedTag = nil }
        if let index = turn?.steers.firstIndex(where: { $0.previousTag == tag }) {
            turn?.steers[index].previousTag = nil
        }
        guard let current = turn, current.promptTag == tag else { return }
        if case .success(let response) = result, response["stopReason"].string != "cancelled" { settleSteers() }
        switch result {
        case .success(let response):
            var notice: String?
            let status: TurnSummary.Status
            switch response["stopReason"].string {
            case "cancelled":
                status = .interrupted
            case "refusal":
                status = .completed
                notice = "模型拒绝了这个请求。"
            case "max_tokens":
                status = .completed
                notice = "回复达到长度上限，已被截断。"
            case "max_turn_requests":
                status = .completed
                notice = "本轮的模型请求次数达到上限。"
            default:
                if !current.feedback.isEmpty, !current.isInterrupted {
                    return await sendFeedback(current.feedback)
                }
                status = .completed
            }
            finishTurn(status, notice: notice)
        case .failure(let error):
            // `.closed` follows and knows why.
            guard error != .connectionClosed else { return }
            if current.isInterrupted {
                finishTurn(.interrupted)
            } else if let steer = current.steers.last, steer.promptTag == tag, steer.previousTag != nil {
                // Only the message was refused.
                withdrawSteer(steer.id)
            } else {
                finishTurn(.failed, error: .antigravity(error))
            }
        }
    }

    /// ACP's permission reply has no room for a reason, so it follows as a prompt of its own.
    private func sendFeedback(_ feedback: [String]) async {
        turn?.feedback = []
        do {
            try await submit([PromptContent.text(feedback.joined(separator: "\n"))])
        } catch {
            finishTurn(.failed, error: AgentError(error))
        }
    }

    private func abandonTurn(_ number: Int) {
        guard let turn, turn.number == number else { return }
        abandonedTag = turn.promptTag
        finishTurn(.interrupted)
    }

    private func disconnected(detail: String?) {
        let error = AgentError.processExited(.antigravity, detail: detail)
        exitError = error
        watcher?.cancel()
        if turn?.promptTag != nil || turn?.isSpontaneous == true { finishTurn(.failed, error: error) }
        cancelApprovals()
        continuation.finish()
    }

    private func finishTurn(_ status: TurnSummary.Status, error: AgentError? = nil, notice: String? = nil) {
        guard let current = turn else { return }
        turn = nil
        current.interruptWatchdog?.cancel()
        cancelApprovals()
        emit(mapper.endTurn(status))
        for subconversationID in subagentMappers.keys.sorted() {
            apply(to: subconversationID) { $0.endTurn(status) }
        }
        // Cancelling a prompt stops its sub-agents too.
        if status != .completed {
            let verdict: ToolCall.Status = status == .interrupted ? .cancelled : .failed
            let stopped = mapper.runningSubagentCalls.map { ($0, verdict) }
            emit(mapper.updateSubagents(Dictionary(uniqueKeysWithValues: stopped)))
        }
        if let notice {
            emit(.item(TranscriptItem(
                id: "notice-\(UUID().uuidString)", content: .notice(Notice(level: .warning, text: notice))
            )))
        }
        let elapsed = (ContinuousClock.now - current.start).components
        let durationMs = Int(elapsed.seconds) * 1_000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
        emit(.item(TranscriptItem(
            id: "turn-end-\(UUID().uuidString)",
            timestamp: .now,
            content: .turnEnd(TurnSummary(status: status, durationMs: durationMs))
        )))
        emit(.turnFinished(TurnResult(status: status, error: error, durationMs: durationMs)))
    }

    // MARK: Sub-agents

    /// `agy` passes a sub-agent's call to its parent, when it needs permission, as
    /// `<sub-conversation>:<call>`. Returns `nil` for the session's own calls, and when the
    /// sub-conversation cannot be placed yet, which leaves the call in the main transcript.
    private func forwarded(_ toolCallID: String) -> (subconversationID: String, callID: String)? {
        let parts = toolCallID.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, UUID(uuidString: parts[0]) != nil else { return nil }
        if subagentMappers[parts[0]] == nil {
            let matches = SubagentID.match(directory.calls(of: key.id), with: index.subagents(of: key.id, in: store))
            guard let callID = matches.first(where: { $0.value.conversationID == parts[0] })?.key else { return nil }
            subagentMappers[parts[0]] = (
                SubagentID.make(conversation: key.id, toolCallID: callID),
                UpdateMapper(namespace: namespace, conversationID: parts[0], isLive: true)
            )
        }
        return (parts[0], parts[1])
    }

    /// Runs `change` on the mapper of the session, or of a sub-agent, and reports what it did.
    private func apply(to subconversationID: String?, _ change: (inout UpdateMapper) -> [AgentEvent]) {
        guard let subconversationID else { return emit(change(&mapper)) }
        guard var subagent = subagentMappers[subconversationID] else { return }
        let events = change(&subagent.mapper)
        subagentMappers[subconversationID] = subagent
        emit(events.map { .subagent(id: subagent.id, event: $0) })
    }

    private func resolve(_ approval: Approval, verdict: ToolCall.Status?) {
        apply(to: approval.subconversationID) { $0.resolveApproval(of: approval.toolCallID, verdict: verdict) }
    }

    // MARK: Watching the index

    private func startSpontaneousTurn() {
        guard turn == nil else { return }
        turnCount += 1
        turn = Turn(number: turnCount, isSpontaneous: true)
        mapper.beginTurn()
        emit(.turnStarted)
        watch()
    }

    /// Neither the state of a sub-agent nor the end of a spontaneous turn is announced.
    private func watch() {
        guard watcher == nil, !isClosed else { return }
        watcher = Task { [weak self, pollInterval] in
            while (try? await Task.sleep(for: pollInterval)) != nil {
                guard await self?.poll() == true else { return }
            }
        }
    }

    /// - Returns: Whether there is still something to watch.
    private func poll() -> Bool {
        let calls = mapper.subagentCalls
        if !calls.isEmpty {
            let matches = SubagentID.match(directory.calls(of: key.id), with: index.subagents(of: key.id, in: store))
            // Only agents still running: a stopped one stays stopped, although the index, which
            // may lag behind, does not record that it was.
            var statuses: [String: ToolCall.Status] = [:]
            for id in mapper.runningSubagentCalls {
                if let record = matches[id] {
                    statuses[id] = .init(subagent: record)
                } else {
                    unmatchedPolls[id, default: 0] += 1
                    // An agent that never shows up must not count as running for ever.
                    if unmatchedPolls[id, default: 0] > 15 { statuses[id] = .completed }
                }
            }
            emit(mapper.updateSubagents(statuses))
        }
        if let turn, turn.isSpontaneous, !turn.isSending, approvals.isEmpty,
           ContinuousClock.now - lastActivity >= pollInterval, index.isRunning(key.id, in: store) != true {
            finishTurn(.completed)
        }
        let isNeeded = turn?.isSpontaneous == true || !mapper.runningSubagentCalls.isEmpty
            || (turn != nil && !calls.isEmpty)
        if !isNeeded { watcher = nil }
        return isNeeded
    }

    private func emit(_ event: AgentEvent) {
        continuation.yield(event)
    }

    private func emit(_ events: [AgentEvent]) {
        for event in events { continuation.yield(event) }
    }
}
