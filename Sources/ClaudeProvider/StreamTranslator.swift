import AgentCore
import Foundation

/// Translates the CLI's messages into transcript events, those of sub-agents included.
struct StreamTranslator {
    /// The session's live items as the app sees them, needed to update them later.
    private var transcript = TranscriptBuffer()
    /// The sub-agent each item belongs to; items of the conversation itself have none.
    private var owners: [String: String] = [:]
    /// Task ID, which permission prompts call `agent_id` → the `tool_use` ID that started the agent.
    private var agentCalls: [String: String] = [:]
    private var messageID: String?
    /// Kind of each text or thinking block of the streaming message, by index.
    private var streamingBlocks: [Int: String] = [:]
    private var blockCounts: [String: Int] = [:]
    /// One plan per turn and conversation, keyed by the owner.
    private var planIDs: [String?: String] = [:]
    private var planCalls: Set<String> = []
    private var declinedCalls: Set<String> = []
    private var startTimes: [String: Date] = [:]
    private var events: [AgentEvent] = []

    /// A turn the CLI started itself may still be streaming, so only per-turn state is reset.
    mutating func beginTurn() {
        planIDs[nil] = nil
    }

    mutating func handle(_ message: JSON) -> [AgentEvent] {
        let owner = message["parent_tool_use_id"].string
        switch message["type"].string {
        // Sub-agents only report whole blocks.
        case "stream_event" where owner == nil: handleStream(message["event"])
        case "assistant": handleAssistant(message, owner: owner)
        case "user":
            if let owner { handlePrompt(message, owner: owner) }
            handleResults(message)
        case "system": handleSystem(message)
        default: break
        }
        return drain()
    }

    /// Marks a call that is waiting for the user, or has been answered.
    mutating func setStatus(_ status: ToolCall.Status, ofCall id: String) -> [AgentEvent] {
        if status == .declined { declinedCalls.insert(id) }
        updateCall(id) { $0.status = status }
        return drain()
    }

    func contains(call id: String) -> Bool {
        transcript[id] != nil
    }

    /// The sub-agent the CLI calls `agentID`.
    func subagentID(forAgent agentID: String) -> Subagent.ID? {
        agentCalls[agentID]
    }

    /// Whether the agent, or one it works for, outlived the call that started it and is still at work.
    func isRunningInBackground(_ id: Subagent.ID) -> Bool {
        sequence(first: id, next: { owners[$0] }).contains { id in
            guard case .tool(let call) = transcript[id]?.content else { return false }
            return call.status.isFinished && call.subagents.first?.status.isFinished == false
        }
    }

    /// Settles what the turn left open. Background agents carry on.
    mutating func finishTurn() -> [AgentEvent] {
        settle(owner: nil)
        return drain()
    }

    /// Settles everything: without a process nothing carries on.
    mutating func finishSession() -> [AgentEvent] {
        for item in transcript.items {
            if case .tool(let call) = item.content, call.subagents.first?.status.isFinished == false {
                updateCall(item.id) { ToolMapping.updateAgent(of: &$0, status: .cancelled) }
                settle(owner: item.id)
            }
        }
        settle(owner: nil)
        return drain()
    }

    private mutating func settle(owner: String?) {
        for item in transcript.items where owners[item.id] == owner {
            var item = item
            var abandonedAgent = false
            switch item.content {
            case .assistant(var message) where message.isStreaming:
                message.isStreaming = false
                item.content = .assistant(message)
            case .reasoning(var reasoning) where reasoning.isStreaming:
                reasoning.isStreaming = false
                item.content = .reasoning(reasoning)
            case .tool(var call) where !call.status.isFinished:
                call.status = declinedCalls.contains(item.id) ? .declined : .cancelled
                if call.subagents.first?.status.isFinished == false {
                    call.subagents[0].status = .cancelled
                    abandonedAgent = true
                }
                item.content = .tool(call)
            default:
                continue
            }
            emit(item, owner: owner)
            if abandonedAgent { settle(owner: item.id) }
        }
    }

    // MARK: Sub-agents

    private mutating func handlePrompt(_ message: JSON, owner: String) {
        guard let prompt = TypedPrompt(record: message, inSubagent: true) else { return }
        emitPrompt(
            UserMessage(text: prompt.text, attachments: prompt.attachments), owner: owner,
            uuid: message["uuid"].string, timestamp: ClaudeTimestamp.date(message["timestamp"])
        )
    }

    /// The first prompt has a derived ID; `task_started` and the forwarded message report it both.
    private mutating func emitPrompt(_ prompt: UserMessage, owner: String, uuid: String?, timestamp: Date?) {
        var id = TypedPrompt.subagentPromptID(owner)
        let known = transcript[id]
        if case .user(let first) = known?.content, first.text != prompt.text {
            guard let uuid else { return }
            id = uuid
        }
        emit(TranscriptItem(
            id: id, timestamp: transcript[id]?.timestamp ?? timestamp ?? Date(), content: .user(prompt)
        ), owner: owner)
    }

    private mutating func handleSystem(_ message: JSON) {
        let call = message["task_id"].string.flatMap { agentCalls[$0] }
        switch message["subtype"].string {
        case "compact_boundary":
            emit(TranscriptItem(
                id: message["uuid"].string ?? UUID().uuidString, timestamp: Date(),
                content: .notice(Notice(level: .info, text: "上下文已压缩"))
            ), owner: nil)
        case "task_started":
            if let call {
                // A finished agent was sent another message.
                updateCall(call) { ToolMapping.updateAgent(of: &$0, status: .running) }
            } else if let task = message["task_id"].string, let id = message["tool_use_id"].string,
                      case .tool(let started) = transcript[id]?.content, !started.subagents.isEmpty {
                // Shell commands are tasks too; only agent calls have a sub-agent.
                agentCalls[task] = id
                if let prompt = message["prompt"].string {
                    emitPrompt(UserMessage(text: prompt), owner: id, uuid: nil, timestamp: nil)
                }
            }
        case "task_updated":
            guard let call, let status = ToolMapping.agentStatus(message["patch"]["status"].string) else { return }
            finishAgent(call, status: status, report: nil)
        case "task_notification":
            guard let call, let status = ToolMapping.agentStatus(message["status"].string) else { return }
            let isReport = message["summary_is_report"].bool == true
            finishAgent(call, status: status, report: isReport ? message["summary"].string : nil)
        default:
            break
        }
    }

    private mutating func finishAgent(_ id: String, status: ToolCall.Status, report: String?) {
        updateCall(id) { ToolMapping.updateAgent(of: &$0, status: status, report: report) }
        settle(owner: id)
    }

    // MARK: Streaming

    private mutating func handleStream(_ event: JSON) {
        switch event["type"].string {
        case "message_start":
            messageID = event["message"]["id"].string
            streamingBlocks = [:]
        case "content_block_start":
            guard let index = event["index"].int else { return }
            let block = event["content_block"]
            switch block["type"].string {
            case "tool_use":
                guard let id = block["id"].string, let name = block["name"].string,
                      !ToolMapping.mayBePlan(name: name)
                else { return }
                startTimes[id] = Date()
                emit(TranscriptItem(
                    id: id, timestamp: Date(), content: .tool(ToolMapping.placeholder(name: name))
                ), owner: nil)
            case let type?:
                streamingBlocks[index] = type
            case nil:
                return
            }
        case "content_block_delta":
            guard let messageID, let index = event["index"].int, let type = streamingBlocks[index] else { return }
            let delta = event["delta"]
            let text = type == "thinking" ? delta["thinking"].string : delta["text"].string
            guard let text, !text.isEmpty else { return }
            let id = "\(messageID):\(index)"
            // Items appear with their first text, so hidden thinking leaves no empty entry.
            if transcript[id] == nil {
                let content: TranscriptItem.Content = type == "thinking"
                    ? .reasoning(Reasoning(text: "", isStreaming: true))
                    : .assistant(AssistantMessage(text: "", isStreaming: true))
                emit(TranscriptItem(id: id, timestamp: Date(), content: content), owner: nil)
            }
            let update = AgentEvent.textDelta(itemID: id, delta: text)
            transcript.apply(update)
            events.append(update)
        default:
            break
        }
    }

    // MARK: Finished blocks

    private mutating func handleAssistant(_ message: JSON, owner: String?) {
        let body = message["message"]
        guard let messageID = body["id"].string else { return }
        let timestamp = ClaudeTimestamp.date(message["timestamp"]) ?? Date()
        // Output of a slash command is stored as a `system` record under this message's `uuid`,
        // not under the message ID.
        let commandID = message["local_command_run"].isNull ? nil : message["uuid"].string
        if let owner, let model = body["model"].string, model != "<synthetic>" {
            updateCall(owner) { call in
                if !call.subagents.isEmpty { call.subagents[0].modelID = model }
            }
        }
        for block in body["content"].array ?? [] {
            let index = blockCounts[messageID, default: 0]
            blockCounts[messageID] = index + 1
            let id = commandID ?? "\(messageID):\(index)"
            switch block["type"].string {
            case "text":
                guard let text = block["text"].string, !text.isEmpty else { continue }
                emit(TranscriptItem(
                    id: id, timestamp: timestamp, content: .assistant(AssistantMessage(text: text))
                ), owner: owner)
            case "thinking":
                guard let text = block["thinking"].string, !text.isEmpty else { continue }
                emit(TranscriptItem(
                    id: id, timestamp: timestamp, content: .reasoning(Reasoning(text: text))
                ), owner: owner)
            case "tool_use":
                handleToolUse(block, at: timestamp, owner: owner)
            default:
                continue
            }
        }
    }

    private mutating func handleToolUse(_ block: JSON, at timestamp: Date, owner: String?) {
        guard let id = block["id"].string, let name = block["name"].string else { return }
        if let plan = ToolMapping.plan(from: block["input"]) {
            planCalls.insert(id)
            let planID = planIDs[owner] ?? id
            planIDs[owner] = planID
            // A later list may already be on screen as a call, which has nothing more to show.
            if planID != id { updateCall(id) { $0.status = .completed } }
            emit(TranscriptItem(id: planID, timestamp: timestamp, content: .plan(plan)), owner: owner)
            return
        }
        var call = ToolMapping.call(id: id, name: name, input: block["input"])
        // The permission prompt can overtake this message.
        if case .tool(let shown) = transcript[id]?.content { call.status = shown.status }
        startTimes[id] = startTimes[id] ?? timestamp
        emit(TranscriptItem(id: id, timestamp: timestamp, content: .tool(call)), owner: owner)
    }

    private mutating func handleResults(_ message: JSON) {
        for var result in ToolResult.all(in: message) where !planCalls.contains(result.id) {
            result.isRejected = result.isRejected || declinedCalls.contains(result.id)
            let duration = startTimes[result.id].map { Int(Date().timeIntervalSince($0) * 1_000) }
            updateCall(result.id) { call in
                ToolMapping.complete(&call, with: result)
                call.durationMs = duration
            }
            // A foreground agent that ended has nothing left running.
            if case .tool(let call) = transcript[result.id]?.content,
               call.subagents.first?.status.isFinished == true {
                settle(owner: result.id)
            }
        }
    }

    // MARK: Private

    private mutating func updateCall(_ id: String, _ change: (inout ToolCall) -> Void) {
        guard var item = transcript[id], case .tool(var call) = item.content else { return }
        let before = call
        change(&call)
        guard call != before else { return }
        item.content = .tool(call)
        emit(item, owner: owners[id])
    }

    private mutating func emit(_ item: TranscriptItem, owner: String?) {
        transcript.upsert(item)
        owners[item.id] = owner
        events.append(owner.map { .subagent(id: $0, event: .item(item)) } ?? .item(item))
    }

    private mutating func drain() -> [AgentEvent] {
        defer { events = [] }
        return events
    }
}
