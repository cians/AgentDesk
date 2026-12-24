import AgentCore
import Foundation

/// Translates the CLI's messages into transcript events.
struct StreamTranslator {
    /// The session's live items as the app sees them, needed to update them later.
    private var transcript = TranscriptBuffer()
    private var messageID: String?
    /// Kind of each text or thinking block of the streaming message, by index.
    private var streamingBlocks: [Int: String] = [:]
    private var blockCounts: [String: Int] = [:]
    private var planID: String?
    private var planCalls: Set<String> = []
    private var declinedCalls: Set<String> = []
    private var startTimes: [String: Date] = [:]
    private var events: [AgentEvent] = []

    /// A turn the CLI started itself may still be streaming, so only per-turn state is reset.
    mutating func beginTurn() {
        planID = nil
    }

    mutating func handle(_ message: JSON) -> [AgentEvent] {
        // Sub-agent traffic belongs to the `Agent` call, not to the conversation.
        guard message["parent_tool_use_id"].isNull else { return [] }
        switch message["type"].string {
        case "stream_event": handleStream(message["event"])
        case "assistant": handleAssistant(message)
        case "user": handleResults(message)
        case "system" where message["subtype"].string == "compact_boundary":
            emit(TranscriptItem(
                id: message["uuid"].string ?? UUID().uuidString, timestamp: Date(),
                content: .notice(Notice(level: .info, text: "上下文已压缩"))
            ))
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

    /// Settles everything the CLI left open.
    mutating func finishTurn() -> [AgentEvent] {
        for item in transcript.items {
            var item = item
            switch item.content {
            case .assistant(var message) where message.isStreaming:
                message.isStreaming = false
                item.content = .assistant(message)
            case .reasoning(var reasoning) where reasoning.isStreaming:
                reasoning.isStreaming = false
                item.content = .reasoning(reasoning)
            case .tool(var call) where !call.status.isFinished:
                call.status = declinedCalls.contains(item.id) ? .declined : .cancelled
                item.content = .tool(call)
            default:
                continue
            }
            emit(item)
        }
        return drain()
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
                emit(TranscriptItem(id: id, timestamp: Date(), content: .tool(ToolMapping.placeholder(name: name))))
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
                emit(TranscriptItem(id: id, timestamp: Date(), content: content))
            }
            emit(.textDelta(itemID: id, delta: text))
        default:
            break
        }
    }

    // MARK: Finished blocks

    private mutating func handleAssistant(_ message: JSON) {
        let body = message["message"]
        guard let messageID = body["id"].string else { return }
        let timestamp = ClaudeTimestamp.date(message["timestamp"]) ?? Date()
        // Output of a slash command is stored as a `system` record under this message's `uuid`,
        // not under the message ID.
        let commandID = message["local_command_run"].isNull ? nil : message["uuid"].string
        for block in body["content"].array ?? [] {
            let index = blockCounts[messageID, default: 0]
            blockCounts[messageID] = index + 1
            let id = commandID ?? "\(messageID):\(index)"
            switch block["type"].string {
            case "text":
                guard let text = block["text"].string, !text.isEmpty else { continue }
                emit(TranscriptItem(id: id, timestamp: timestamp, content: .assistant(AssistantMessage(text: text))))
            case "thinking":
                guard let text = block["thinking"].string, !text.isEmpty else { continue }
                emit(TranscriptItem(id: id, timestamp: timestamp, content: .reasoning(Reasoning(text: text))))
            case "tool_use":
                handleToolUse(block, at: timestamp)
            default:
                continue
            }
        }
    }

    private mutating func handleToolUse(_ block: JSON, at timestamp: Date) {
        guard let id = block["id"].string, let name = block["name"].string else { return }
        if let plan = ToolMapping.plan(from: block["input"]) {
            planCalls.insert(id)
            let planID = planID ?? id
            self.planID = planID
            // A later list may already be on screen as a call, which has nothing more to show.
            if planID != id { updateCall(id) { $0.status = .completed } }
            emit(TranscriptItem(id: planID, timestamp: timestamp, content: .plan(plan)))
            return
        }
        var call = ToolMapping.call(name: name, input: block["input"])
        // The permission prompt can overtake this message.
        if case .tool(let shown) = transcript[id]?.content { call.status = shown.status }
        startTimes[id] = startTimes[id] ?? timestamp
        emit(TranscriptItem(id: id, timestamp: timestamp, content: .tool(call)))
    }

    private mutating func handleResults(_ message: JSON) {
        for var result in ToolResult.all(in: message) where !planCalls.contains(result.id) {
            result.isRejected = result.isRejected || declinedCalls.contains(result.id)
            let duration = startTimes[result.id].map { Int(Date().timeIntervalSince($0) * 1_000) }
            updateCall(result.id) { call in
                ToolMapping.complete(&call, with: result)
                call.durationMs = duration
            }
        }
    }

    // MARK: Private

    private mutating func updateCall(_ id: String, _ change: (inout ToolCall) -> Void) {
        guard var item = transcript[id], case .tool(var call) = item.content else { return }
        change(&call)
        item.content = .tool(call)
        emit(item)
    }

    private mutating func emit(_ item: TranscriptItem) {
        emit(.item(item))
    }

    private mutating func emit(_ event: AgentEvent) {
        transcript.apply(event)
        events.append(event)
    }

    private mutating func drain() -> [AgentEvent] {
        defer { events = [] }
        return events
    }
}
