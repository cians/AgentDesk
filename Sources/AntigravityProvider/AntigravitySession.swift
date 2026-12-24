import AgentCore
import Foundation
import ProcessKit

/// A live conversation on an `agy acp` server.
actor AntigravitySession: AgentSession {
    nonisolated let key: SessionKey
    nonisolated let events: AsyncStream<AgentEvent>

    private struct Turn {
        let number: Int
        let start = ContinuousClock.now
        /// Set once the prompt is on its way; from then on the turn must end with `.turnFinished`.
        var promptTag: String?
        /// Whether that prompt has reached the transport. A cancellation must not overtake it.
        var isPromptSent = false
        /// Reasons the user gave for denials, to be sent when the current prompt returns.
        var feedback: [String] = []
        var isInterrupted = false
        var interruptWatchdog: Task<Void, Never>?
    }

    private struct Approval {
        struct Option {
            var id: String
            var kind: String
            var name: String
        }

        var rpcID: JSON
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
    private let interruptTimeout: Duration
    private let isNew: Bool
    private let continuation: AsyncStream<AgentEvent>.Continuation

    /// Current value and offered values of each `configOptions` entry.
    private var options: [String: (current: String?, values: [String])]
    private var mapper = UpdateMapper(namespace: String(UUID().uuidString.prefix(8)))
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
        configOptions: JSON,
        baseline: ContextBaseline?,
        isNew: Bool,
        interruptTimeout: Duration
    ) {
        self.connection = connection
        self.inbox = inbox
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
        guard turn == nil else { throw AgentError.requestFailed("上一轮对话尚未结束。") }
        turnCount += 1
        let number = turnCount
        turn = Turn(number: number)
        abandonedTag = nil
        permissionMode = settings.permissionMode

        let blocks: [JSON]
        do {
            blocks = try PromptContent.blocks(for: input)
            try await apply(settings)
            try requireConnection()
        } catch {
            turn = nil
            throw error
        }
        if promptCount == 0 { firstPrompt = input.promptText }
        mapper.beginTurn()
        if turn?.isInterrupted == true {
            finishTurn(.interrupted)
        } else {
            do {
                try await submit(blocks)
            } catch {
                // A disconnect handled meanwhile has already ended the turn.
                guard turn?.number == number else { return }
                turn = nil
                throw error
            }
        }
    }

    func interrupt() async {
        guard let current = turn, !current.isInterrupted else { return }
        turn?.isInterrupted = true
        // Otherwise whoever is sending the prompt cancels it right after.
        if current.isPromptSent { cancelPrompt() }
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
        emit(mapper.resolveApproval(of: approval.toolCallID, verdict: verdict))
        emit(.approvalResolved(id: requestID))
    }

    func contextUsage() async -> ContextUsage? {
        usage
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        if turn?.promptTag != nil {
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

    private func submit(_ blocks: [JSON]) async throws {
        promptCount += 1
        let tag = "\(inbox.id)-\(promptCount)"
        turn?.promptTag = tag
        turn?.isPromptSent = false
        try await connection.submit(
            "session/prompt", ["sessionId": key.id, "prompt": blocks.json], tag: tag, replyingTo: inbox
        )
        // The turn may have ended while the prompt was on its way.
        guard turn?.promptTag == tag else { return }
        turn?.isPromptSent = true
        if turn?.isInterrupted == true { cancelPrompt() }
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
            emit(mapper.apply(update))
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
        let toolCall = params["toolCall"]
        guard let toolCallID = toolCall["toolCallId"].string,
              turn.map({ !$0.isInterrupted }) ?? (abandonedTag == nil)
        else { return answer(id, with: nil) }

        let approval = Approval(rpcID: id, toolCallID: toolCallID, options: (params["options"].array ?? []).compactMap {
            guard let optionID = $0["optionId"].string, let kind = $0["kind"].string else { return nil }
            return Approval.Option(id: optionID, kind: kind, name: $0["name"].string ?? "")
        })
        emit(mapper.awaitApproval(toolCall))
        if permissionMode == .fullAccess, let allow = approval.option("allow_once") {
            answer(id, with: allow)
            emit(mapper.resolveApproval(of: toolCallID, verdict: nil))
            return
        }
        guard let tool = mapper.toolCall(id: toolCallID) else { return answer(id, with: nil) }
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
            id: requestID, itemID: toolCallID, subject: subject, reason: tool.detail,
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
            emit(mapper.resolveApproval(of: approval.toolCallID, verdict: .cancelled))
            emit(.approvalResolved(id: requestID))
        }
        approvals = [:]
    }

    private func receiveResponse(tag: String, result: Result<JSON, RPCError>) async {
        if tag == abandonedTag { abandonedTag = nil }
        guard let current = turn, current.promptTag == tag else { return }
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
        if turn?.promptTag != nil { finishTurn(.failed, error: error) }
        cancelApprovals()
        continuation.finish()
    }

    private func finishTurn(_ status: TurnSummary.Status, error: AgentError? = nil, notice: String? = nil) {
        guard let current = turn else { return }
        turn = nil
        current.interruptWatchdog?.cancel()
        cancelApprovals()
        emit(mapper.endTurn(status))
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

    private func emit(_ event: AgentEvent) {
        continuation.yield(event)
    }

    private func emit(_ events: [AgentEvent]) {
        for event in events { continuation.yield(event) }
    }
}
