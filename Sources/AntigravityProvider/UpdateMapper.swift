import AgentCore
import Foundation

/// Turns the content of `session/update` notifications into transcript events. Live sessions and
/// history replays share it, so both produce the same items.
struct UpdateMapper {
    private struct Message {
        var id: String
        var isReasoning: Bool
        /// The client gave no `messageId`, so only an unbroken run of chunks belongs together.
        var isAnonymous: Bool
    }

    private struct Call {
        /// Fields of all `tool_call` and `tool_call_update` messages, later ones winning.
        var fields: JSON = [:]
        var isAwaitingApproval = false
        /// What AgentDesk knows about the outcome and the client may not report.
        var verdict: ToolCall.Status?
    }

    /// Distinguishes generated item IDs of a replay from those of live sessions.
    private let namespace: String
    private let conversationID: String
    /// A live agent is at work until the index says otherwise; a recorded one is done.
    private let isLive: Bool
    /// The `invoke_subagent` calls in order, and what is known about their agents.
    private var agentCalls: [String] = []
    private var agentStatuses: [String: ToolCall.Status] = [:]
    private var turn = 0
    private var serial = 0
    private var streaming: Message?
    private var texts: [String: String] = [:]
    private var calls: [String: Call] = [:]
    /// Calls without an outcome, in order, so that ending a turn need not revisit all the others.
    private var openCalls: [String] = []
    private var previousKind: String?

    init(namespace: String, conversationID: String, isLive: Bool) {
        self.namespace = namespace
        self.conversationID = conversationID
        self.isLive = isLive
    }

    // MARK: Sub-agents

    var subagentCalls: [SubagentCall] {
        agentCalls.compactMap { id in
            calls[id].map { call in
                let status = toolCall(call).status
                let input = Self.input(call.fields)
                return SubagentCall(
                    toolCallID: id, role: input["Role"].string ?? "", prompt: input["Prompt"].string ?? "",
                    didNotStart: status == .failed || status == .declined
                )
            }
        }
    }

    var runningSubagentCalls: [String] {
        agentCalls.filter { id in calls[id].map { toolCall($0).subagents.first?.status == .running } ?? false }
    }

    /// Re-emits the tool items whose agent changed state.
    mutating func updateSubagents(_ statuses: [String: ToolCall.Status]) -> [AgentEvent] {
        var events: [AgentEvent] = []
        for id in agentCalls {
            guard let status = statuses[id], let call = calls[id],
                  toolCall(call).subagents.first?.status != status
            else { continue }
            agentStatuses[id] = status
            events.append(item(id))
        }
        return events
    }

    private static func input(_ fields: JSON) -> JSON {
        fields["rawInput"].object != nil ? fields["rawInput"] : fields["args"]
    }

    private func subagent(of call: Call, toolStatus: ToolCall.Status) -> Subagent? {
        guard call.fields["name"].string == "invoke_subagent", let id = call.fields["toolCallId"].string
        else { return nil }
        let input = Self.input(call.fields)
        // `Role` names the individual agent. Prompts of agents started together often begin alike.
        let title = [input["Role"].string, input["Prompt"].string].lazy
            .map { $0?.asSessionTitle(limit: 120) ?? "" }
            .first { !$0.isEmpty }
        let type = input["TypeName"].string ?? ""
        let didNotStart = toolStatus == .failed || toolStatus == .declined || toolStatus == .cancelled
        return Subagent(
            id: SubagentID.make(conversation: conversationID, toolCallID: id),
            title: title ?? "子 Agent",
            // "self" is a copy of the calling agent.
            role: type.isEmpty || type == "self" ? nil : type,
            modelID: input["Model"].string.flatMap { $0.isEmpty ? nil : $0 },
            status: didNotStart ? toolStatus : agentStatuses[id] ?? (isLive ? .running : .completed)
        )
    }

    mutating func beginTurn() {
        turn += 1
        previousKind = nil
    }

    mutating func apply(_ update: JSON) -> [AgentEvent] {
        let kind = update["sessionUpdate"].string
        let events: [AgentEvent]
        switch kind {
        case "agent_message_chunk": events = append(update, isReasoning: false)
        case "agent_thought_chunk": events = append(update, isReasoning: true)
        case "tool_call", "tool_call_update": events = merge(update)
        case "plan": events = plan(update["entries"], titleKey: "content")
        default: return []
        }
        previousKind = kind
        return events
    }

    /// Finalises the streaming message and settles tool calls the client left open.
    mutating func endTurn(_ status: TurnSummary.Status) -> [AgentEvent] {
        var events = finishMessage()
        let verdict: ToolCall.Status = switch status {
        case .completed: .completed
        case .interrupted: .cancelled
        case .failed: .failed
        }
        for id in openCalls {
            calls[id]?.isAwaitingApproval = false
            calls[id]?.verdict = verdict
            events.append(item(id))
        }
        previousKind = nil
        return events
    }

    /// A permission request for `toolCall` is open.
    mutating func awaitApproval(_ toolCall: JSON) -> [AgentEvent] {
        guard let id = toolCall["toolCallId"].string else { return [] }
        let events = merge(toolCall)
        calls[id]?.isAwaitingApproval = true
        return events.dropLast() + [item(id)]
    }

    /// The request is answered. `verdict` is set when the tool will not run.
    mutating func resolveApproval(of id: String, verdict: ToolCall.Status?) -> [AgentEvent] {
        guard calls[id] != nil else { return [] }
        calls[id]?.isAwaitingApproval = false
        calls[id]?.verdict = verdict
        return [item(id)]
    }

    func contains(_ id: String) -> Bool {
        calls[id] != nil
    }

    func toolCall(id: String) -> ToolCall? {
        calls[id].map(toolCall)
    }

    // MARK: Messages

    private mutating func append(_ update: JSON, isReasoning: Bool) -> [AgentEvent] {
        guard let text = update["content"]["text"].string, !text.isEmpty else { return [] }
        let prefix = isReasoning ? "reasoning" : "assistant"
        let messageID = update["messageId"].string
        let id: String
        if let messageID {
            id = "\(prefix)-\(messageID)"
        } else if let streaming, streaming.isAnonymous, streaming.isReasoning == isReasoning,
                  previousKind == update["sessionUpdate"].string {
            id = streaming.id
        } else {
            serial += 1
            id = "\(prefix)-\(namespace)-\(serial)"
        }

        if streaming?.id == id {
            texts[id, default: ""] += text
            return [.textDelta(itemID: id, delta: text)]
        }
        var events = finishMessage()
        texts[id, default: ""] += text
        let message = Message(id: id, isReasoning: isReasoning, isAnonymous: messageID == nil)
        streaming = message
        events.append(item(message, isStreaming: true))
        return events
    }

    mutating func finishMessage() -> [AgentEvent] {
        guard let message = streaming else { return [] }
        streaming = nil
        return [item(message, isStreaming: false)]
    }

    private func item(_ message: Message, isStreaming: Bool) -> AgentEvent {
        let text = texts[message.id] ?? ""
        return .item(TranscriptItem(
            id: message.id,
            content: message.isReasoning
                ? .reasoning(Reasoning(text: text, isStreaming: isStreaming))
                : .assistant(AssistantMessage(text: text, isStreaming: isStreaming))
        ))
    }

    // MARK: Tools and plans

    private mutating func merge(_ update: JSON) -> [AgentEvent] {
        guard let id = update["toolCallId"].string else { return [] }
        let isNew = calls[id] == nil
        var call = calls[id] ?? Call()
        for (key, value) in update.object ?? [:] where key != "sessionUpdate" && !value.isNull {
            call.fields = call.fields.setting(key, to: value)
        }
        calls[id] = call
        if isNew, call.fields["name"].string == "invoke_subagent" { agentCalls.append(id) }

        var events = isNew ? finishMessage() : []
        if isPlan(call.fields) {
            events += plan(call.fields["rawInput"]["steps"], titleKey: "title")
        } else {
            events.append(item(id))
        }
        return events
    }

    /// `agy` keeps its to-do list with a tool instead of ACP's `plan` update.
    private func isPlan(_ fields: JSON) -> Bool {
        fields["name"].string == "update_steps" && fields["rawInput"]["steps"].array?.isEmpty == false
    }

    private mutating func plan(_ entries: JSON, titleKey: String) -> [AgentEvent] {
        let steps = (entries.array ?? []).compactMap { entry -> Plan.Step? in
            guard let title = entry[titleKey].string else { return nil }
            let status: Plan.Step.Status = switch entry["status"].string {
            case "completed", "done": .completed
            case "in_progress": .inProgress
            default: .pending
            }
            return Plan.Step(title: title, status: status)
        }
        guard !steps.isEmpty else { return [] }
        return finishMessage() + [.item(TranscriptItem(
            id: "plan-\(namespace)-\(turn)", content: .plan(Plan(steps: steps))
        ))]
    }

    private mutating func item(_ id: String) -> AgentEvent {
        let tool = toolCall(calls[id] ?? Call())
        if tool.status.isFinished {
            openCalls.removeAll { $0 == id }
        } else if !openCalls.contains(id) {
            openCalls.append(id)
        }
        return .item(TranscriptItem(id: id, content: .tool(tool)))
    }

    private func toolCall(_ call: Call) -> ToolCall {
        var tool = ToolCall(acp: call.fields)
        var reported = call.fields["status"].string
        // Without a form UI `agy` asks in the chat and records the question as failed.
        if tool.name == "ask_question", reported == "failed" { reported = "completed" }
        tool.status = if call.verdict == .declined {
            .declined
        } else if reported == "completed" {
            tool.exitCode.map { $0 == 0 } == false ? .failed : .completed
        } else if call.verdict == .cancelled {
            .cancelled
        } else if reported == "failed" {
            .failed
        } else if let verdict = call.verdict {
            verdict
        } else if call.isAwaitingApproval {
            .awaitingApproval
        } else {
            .running
        }
        tool.subagents = subagent(of: call, toolStatus: tool.status).map { [$0] } ?? []
        return tool
    }
}
