import AgentCore
import Foundation

/// Turns the records of a session file into a transcript.
struct HistoryParser {
    /// Set when reading the transcript of a sub-agent, which has no turns of its own.
    private let subagentID: Subagent.ID?
    private var transcript = TranscriptBuffer()
    private var seenRecords: Set<String> = []
    /// Content blocks met so far per API message, which numbers them like the live stream does.
    private var blockCounts: [String: Int] = [:]
    private var planCalls: Set<String> = []
    private var planID: String?
    /// Agent ID → the `tool_use` ID of the call that started the agent.
    private var agentCalls: [String: String] = [:]
    private var didReplyEndTurn = false
    private var startTimes: [String: Date] = [:]
    private var turn: Turn?
    /// Where the transcript stood before the prompt that follows a given record, for rewinds.
    private var branchPoints: [String: BranchPoint] = [:]
    private var lastReply: Reply?
    private var firstRequestTokens: Int?
    private var firstPrompt: String?

    private struct Turn {
        var id: String
        var startedAt: Date?
        var endedAt: Date?
        var wasInterrupted = false
        var didFail = false
        /// Length of the transcript when the turn began; a turn that added nothing is not closed.
        var firstItem: Int
    }

    private struct BranchPoint {
        var itemCount: Int
        var reply: Reply?
    }

    private struct Reply {
        var model: String
        var tokens: Int
    }

    /// - Parameters:
    ///   - subagents: What is recorded about the agents started from this transcript.
    ///   - subagentID: Set when the data is the transcript of that sub-agent.
    ///   - isFinished: That sub-agent is done, so whatever it left open will stay so.
    static func parse(
        _ data: Data, windows: ContextWindows, subagents: [String: SubagentFile] = [:],
        subagentID: Subagent.ID? = nil, isFinished: Bool = true
    ) -> SessionHistory {
        var parser = HistoryParser(subagentID: subagentID)
        for line in data.jsonLines where line.mayBeMessageRecord {
            // JSONSerialization leaves autoreleased objects behind for every line.
            autoreleasepool {
                if let record = try? JSON(parsing: line) { parser.add(record) }
            }
        }
        return parser.finish(windows: windows, subagents: subagents, isFinished: isFinished)
    }

    private var isSubagent: Bool { subagentID != nil }

    private init(subagentID: Subagent.ID?) {
        self.subagentID = subagentID
    }

    private mutating func add(_ record: JSON) {
        guard isSubagent || record["isSidechain"].bool != true else { return }
        if let uuid = record["uuid"].string, !seenRecords.insert(uuid).inserted { return }
        switch record["type"].string {
        case "user": addUser(record)
        case "assistant": addAssistant(record)
        case "system" where record["subtype"].string == "compact_boundary": addCompaction(record)
        case "system" where record["subtype"].string == "local_command": addCommandOutput(record)
        // What arrived while a turn was running is stored as a queued command: completions of
        // background tasks, and messages of the user.
        case "attachment" where record["attachment"]["type"].string == "queued_command":
            if record["attachment"]["commandMode"].string == "prompt" {
                addSteer(record)
            } else {
                addNotification(record["attachment"]["prompt"].string)
            }
        default: break
        }
    }

    private mutating func addUser(_ record: JSON) {
        let timestamp = ClaudeTimestamp.date(record["timestamp"])
        let results = ToolResult.all(in: record)
        if !results.isEmpty {
            results.forEach { apply($0, at: timestamp) }
            markActivity(at: timestamp)
            return
        }
        let content = record["message"]["content"]
        let firstText = content.string ?? content.array?.first { $0["type"].string == "text" }?["text"].string
        if firstText?.hasPrefix(TypedPrompt.interruptionMarker) == true {
            turn?.wasInterrupted = true
            markActivity(at: timestamp)
            return
        }
        if firstText?.hasPrefix("<task-notification>") == true {
            startOwnTurn(after: record, at: timestamp)
            addNotification(firstText)
            return
        }
        guard let prompt = TypedPrompt(record: record, inSubagent: isSubagent) else { return }

        let parent = record["parentUuid"].string ?? ""
        if let point = branchPoints[parent] {
            // A second prompt after the same record means the user rewound to it.
            transcript = TranscriptBuffer(Array(transcript.items.prefix(point.itemCount)))
            lastReply = point.reply
            turn = nil
        }
        closeTurn()
        branchPoints[parent] = BranchPoint(itemCount: transcript.items.count, reply: lastReply)

        let isFirstInstruction = firstPrompt == nil
        let id = subagentID.flatMap { isFirstInstruction ? TypedPrompt.subagentPromptID($0) : nil }
            ?? record["uuid"].string ?? "prompt:\(transcript.items.count)"
        firstPrompt = firstPrompt ?? prompt.text
        let firstItem = transcript.items.count
        transcript.upsert(TranscriptItem(
            id: id, timestamp: timestamp,
            content: .user(UserMessage(text: prompt.text, attachments: prompt.attachments))
        ))
        turn = Turn(id: id, startedAt: timestamp, endedAt: timestamp, firstItem: firstItem)
        planID = nil
        didReplyEndTurn = false
    }

    /// A message the user sent into the running turn, which goes on with it.
    private mutating func addSteer(_ record: JSON) {
        let attachment = record["attachment"]
        guard !isSubagent, let id = record["uuid"].string else { return }
        let message: JSON = [
            "type": "user", "uuid": id, "origin": attachment["origin"], "isMeta": attachment["isMeta"],
            "message": ["role": "user", "content": attachment["prompt"]] as JSON,
        ]
        guard let prompt = TypedPrompt(record: message) else { return }
        let timestamp = ClaudeTimestamp.date(record["timestamp"])
        transcript.upsert(TranscriptItem(
            id: id, timestamp: timestamp,
            content: .user(UserMessage(text: prompt.text, attachments: prompt.attachments))
        ))
        markActivity(at: timestamp)
    }

    /// Reports the end of a background task.
    private mutating func addNotification(_ text: String?) {
        guard let text, text.hasPrefix("<task-notification>") else { return }
        func element(_ tag: String) -> String? {
            guard let opening = text.range(of: "<\(tag)>"),
                  let closing = text.range(of: "</\(tag)>", range: opening.upperBound..<text.endIndex)
            else { return nil }
            return String(text[opening.upperBound..<closing.lowerBound])
        }
        guard let status = ToolMapping.agentStatus(element("status")),
              let id = element("tool-use-id") ?? element("task-id").flatMap({ agentCalls[$0] })
        else { return }
        updateCall(id) { ToolMapping.updateAgent(of: &$0, status: status, report: element("result")) }
    }

    /// A notification that finds the previous turn over starts a turn of the CLI's own.
    private mutating func startOwnTurn(after record: JSON, at timestamp: Date?) {
        guard !isSubagent, didReplyEndTurn || turn?.wasInterrupted == true else { return }
        closeTurn()
        didReplyEndTurn = false
        let id = record["uuid"].string ?? "notification:\(transcript.items.count)"
        turn = Turn(id: id, startedAt: timestamp, endedAt: timestamp, firstItem: transcript.items.count)
        planID = nil
    }

    private mutating func addAssistant(_ record: JSON) {
        let message = record["message"]
        guard let messageID = message["id"].string else { return }
        let timestamp = ClaudeTimestamp.date(record["timestamp"])
        let isSynthetic = message["model"].string == "<synthetic>"
        markActivity(at: timestamp)
        turn?.didFail = record["isApiErrorMessage"].bool == true
        didReplyEndTurn = message["stop_reason"].string != "tool_use"

        for block in message["content"].array ?? [] {
            let index = blockCounts[messageID, default: 0]
            blockCounts[messageID] = index + 1
            let id = "\(messageID):\(index)"
            switch block["type"].string {
            case "text":
                let text = block["text"].string ?? ""
                // The CLI's placeholder after an interrupted turn, never shown by the client.
                guard !text.isEmpty, !(isSynthetic && text == "No response requested.") else { continue }
                transcript.upsert(TranscriptItem(
                    id: id, timestamp: timestamp, content: .assistant(AssistantMessage(text: text))
                ))
            case "thinking":
                let text = block["thinking"].string ?? ""
                guard !text.isEmpty else { continue }
                transcript.upsert(TranscriptItem(
                    id: id, timestamp: timestamp, content: .reasoning(Reasoning(text: text))
                ))
            case "tool_use":
                addToolUse(block, at: timestamp)
            default:
                continue
            }
        }

        let usage = message["usage"]
        guard !isSynthetic, !usage.isNull, let model = message["model"].string else { return }
        let request = TokenUsage.requestTokens(usage)
        firstRequestTokens = firstRequestTokens ?? request
        lastReply = Reply(model: model, tokens: request + (usage["output_tokens"].int ?? 0))
    }

    private mutating func addToolUse(_ block: JSON, at timestamp: Date?) {
        guard let id = block["id"].string, let name = block["name"].string else { return }
        if let plan = ToolMapping.plan(from: block["input"]) {
            planCalls.insert(id)
            let planID = planID ?? id
            self.planID = planID
            transcript.upsert(TranscriptItem(id: planID, timestamp: timestamp, content: .plan(plan)))
        } else {
            startTimes[id] = timestamp
            transcript.upsert(TranscriptItem(
                id: id, timestamp: timestamp,
                content: .tool(ToolMapping.call(id: id, name: name, input: block["input"]))
            ))
        }
    }

    private mutating func apply(_ result: ToolResult, at timestamp: Date?) {
        if result.text.hasPrefix(TypedPrompt.interruptionMarker) { turn?.wasInterrupted = true }
        guard !planCalls.contains(result.id) else { return }
        if let agentID = result.structured["agentId"].string { agentCalls[agentID] = result.id }
        let startedAt = startTimes[result.id]
        updateCall(result.id) { call in
            ToolMapping.complete(&call, with: result)
            if let start = startedAt, let timestamp {
                call.durationMs = Int(timestamp.timeIntervalSince(start) * 1_000)
            }
        }
    }

    private mutating func updateCall(_ id: String, _ change: (inout ToolCall) -> Void) {
        guard var item = transcript[id], case .tool(var call) = item.content else { return }
        change(&call)
        item.content = .tool(call)
        transcript.upsert(item)
    }

    /// What a slash command such as `/context` printed.
    private mutating func addCommandOutput(_ record: JSON) {
        guard let id = record["uuid"].string,
              let match = record["content"].string?
                  .firstMatch(of: /<local-command-stdout>((?s:.*?))<\/local-command-stdout>/)
        else { return }
        let text = match.1.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let timestamp = ClaudeTimestamp.date(record["timestamp"])
        transcript.upsert(TranscriptItem(
            id: id, timestamp: timestamp, content: .assistant(AssistantMessage(text: text))
        ))
        markActivity(at: timestamp)
    }

    private mutating func addCompaction(_ record: JSON) {
        let timestamp = ClaudeTimestamp.date(record["timestamp"])
        transcript.upsert(TranscriptItem(
            id: record["uuid"].string ?? "compact:\(transcript.items.count)",
            timestamp: timestamp,
            content: .notice(Notice(level: .info, text: "上下文已压缩"))
        ))
        markActivity(at: timestamp)
        // The usage before compaction no longer describes the context.
        lastReply = nil
    }

    private mutating func markActivity(at timestamp: Date?) {
        if let timestamp { turn?.endedAt = timestamp }
    }

    private mutating func closeTurn() {
        guard !isSubagent, let turn, transcript.items.count > turn.firstItem else { return }
        let duration = turn.startedAt.flatMap { start in
            turn.endedAt.map { Int($0.timeIntervalSince(start) * 1_000) }
        }
        let status: TurnSummary.Status = turn.wasInterrupted ? .interrupted : turn.didFail ? .failed : .completed
        transcript.upsert(TranscriptItem(
            id: "turn:\(turn.id)", timestamp: turn.endedAt,
            content: .turnEnd(TurnSummary(status: status, durationMs: duration))
        ))
        self.turn = nil
    }

    private mutating func finish(
        windows: ContextWindows, subagents: [String: SubagentFile], isFinished: Bool
    ) -> SessionHistory {
        let isSettled = isFinished || turn?.wasInterrupted == true
        closeTurn()
        let items = transcript.items.map { item in
            guard case .tool(var call) = item.content else { return item }
            if isSettled, !call.status.isFinished { call.status = .cancelled }
            if let agent = call.subagents.first {
                let recorded = subagents[agent.id]
                call.subagents[0].modelID = agent.modelID ?? recorded?.model
                if !agent.status.isFinished {
                    if recorded?.isFinished == true {
                        call.subagents[0].status = .completed
                    } else if isSettled {
                        call.subagents[0].status = .cancelled
                    }
                }
            }
            var item = item
            item.content = .tool(call)
            return item
        }
        let usage = lastReply.map { reply in
            ContextUsage.estimating(
                usedTokens: reply.tokens, windowTokens: windows.size(for: reply.model),
                firstRequestTokens: firstRequestTokens, firstPrompt: firstPrompt
            )
        }
        return SessionHistory(items: items, contextUsage: usage)
    }
}

enum TokenUsage {
    /// Everything the model read for a request.
    static func requestTokens(_ usage: JSON) -> Int {
        ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
            .map { usage[$0].int ?? 0 }
            .reduce(0, +)
    }
}
