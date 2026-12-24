import AgentCore
import Foundation

/// Turns Codex thread items into transcript items, for live notifications and history alike.
enum CodexItemMapper {
    /// Tags of the text blocks Codex, its front ends and imported sessions put into user messages.
    private static let injectedTags = [
        "environment_context", "user_instructions", "turn_aborted", "subagent_notification", "skill",
        "user_shell_command", "ide_context", "recommended_plugins", "codex_internal_context",
        "in-app-browser-context", "system-reminder", "task-notification", "local-command-caveat",
        "local-command-stdout",
    ]

    /// Headings under which front ends describe their state ahead of what the user typed.
    private static let preambleHeadings = [
        "# Context from my IDE", "# Files mentioned by the user", "# In app browser", "# Selected text",
        "## My request",
    ]

    /// - Returns: `nil` for user messages (see `userMessage`), unknown types and items with nothing
    ///   to show.
    static func item(from json: JSON, isStreaming: Bool) -> TranscriptItem? {
        guard let id = json["id"].string, let content = content(of: json, isStreaming: isStreaming) else {
            return nil
        }
        return TranscriptItem(id: id, timestamp: date(milliseconds: json["startedAtMs"]), content: content)
    }

    static func userMessage(from json: JSON) -> TranscriptItem? {
        guard let id = json["id"].string else { return nil }
        var texts: [String] = []
        var attachments: [Attachment] = []
        for (index, input) in (json["content"].array ?? []).enumerated() {
            let attachmentID = "\(id):\(index)"
            switch input["type"].string {
            case "text":
                guard let text = input["text"].string else { continue }
                if let typed = typedText(text) { texts.append(typed) }
                attachments += mentionedFiles(in: text, id: attachmentID)
            case "localImage":
                guard let path = input["path"].string else { continue }
                attachments.append(Attachment(
                    id: attachmentID, kind: .image, name: (path as NSString).lastPathComponent, path: path
                ))
            case "image":
                guard let url = input["url"].string else { continue }
                attachments.append(Attachment(
                    id: attachmentID, kind: .image, name: "图片",
                    dataURL: url.hasPrefix("data:") ? url : nil
                ))
            default:
                continue
            }
        }
        let message = UserMessage(text: texts.joined(separator: "\n"), attachments: attachments)
        guard !message.text.isEmpty || !message.attachments.isEmpty else { return nil }
        return TranscriptItem(id: id, timestamp: date(milliseconds: json["startedAtMs"]), content: .user(message))
    }

    /// What the user typed in a text input, without what was added around it. `nil` when nothing was.
    static func typedText(_ text: String) -> String? {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        while let tag = injectedTags.first(where: { rest.hasPrefix("<\($0)>") || rest.hasPrefix("<\($0) ") }),
              let end = rest.firstRange(of: "</\(tag)>") {
            rest = rest[end.upperBound...].drop(while: \.isWhitespace)
        }
        // The request follows a heading such as "## My request for Codex:".
        if preambleHeadings.contains(where: rest.hasPrefix),
           let heading = rest.firstMatch(of: /(?m)^## My request.*$/) {
            rest = rest[heading.range.upperBound...].drop(while: \.isWhitespace)
        }
        return rest.isEmpty ? nil : String(rest)
    }

    static func history(turns: [JSON], roster: CodexAgentRoster = CodexAgentRoster()) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        for turn in turns {
            let turnID = turn["id"].string ?? "turn-\(items.count)"
            // `nil` while another client is still running the turn.
            let status = turnStatus(turn["status"])
            let started = date(seconds: turn["startedAt"])
            for json in turn["items"].array ?? [] {
                let isUser = json["type"].string == "userMessage"
                guard var item = isUser ? userMessage(from: json) : item(from: json, isStreaming: false) else {
                    continue
                }
                item = roster.decorating(item, from: json)
                item.timestamp = item.timestamp ?? started
                if let status { item = closing(item, turnStatus: status) ?? item }
                items.append(item)
            }
            guard let status else { continue }
            let completed = date(seconds: turn["completedAt"])
            if status == .failed {
                let error = CodexCatalog.turnError(turn["error"])
                items.append(errorNotice(turnID: turnID, error: error, timestamp: completed))
            }
            items.append(turnEnd(
                turnID: turnID, status: status, durationMs: turn["durationMs"].int, timestamp: completed
            ))
        }
        return items
    }

    static func turnStatus(_ status: JSON) -> TurnSummary.Status? {
        status.string.flatMap(TurnSummary.Status.init(rawValue:))
    }

    static func turnEnd(
        turnID: String, status: TurnSummary.Status, durationMs: Int?, timestamp: Date? = nil
    ) -> TranscriptItem {
        TranscriptItem(
            id: "end:\(turnID)", timestamp: timestamp,
            content: .turnEnd(TurnSummary(status: status, durationMs: durationMs))
        )
    }

    static func errorNotice(turnID: String, error: AgentError, timestamp: Date? = nil) -> TranscriptItem {
        TranscriptItem(
            id: "error:\(turnID)", timestamp: timestamp,
            content: .notice(Notice(level: .error, text: error.localizedDescription))
        )
    }

    static func plan(turnID: String, steps: JSON) -> TranscriptItem {
        let steps = (steps.array ?? []).compactMap { step -> Plan.Step? in
            guard let title = step["step"].string else { return nil }
            let status = step["status"].string.flatMap(Plan.Step.Status.init(rawValue:)) ?? .pending
            return Plan.Step(title: title, status: status)
        }
        return TranscriptItem(id: "plan:\(turnID)", content: .plan(Plan(steps: steps)))
    }

    /// The finished form of an item its turn left open, or `nil` when there is nothing to close.
    static func closing(_ item: TranscriptItem, turnStatus: TurnSummary.Status) -> TranscriptItem? {
        var item = item
        switch item.content {
        case .assistant(var message) where message.isStreaming:
            message.isStreaming = false
            item.content = .assistant(message)
        case .reasoning(var reasoning) where reasoning.isStreaming:
            reasoning.isStreaming = false
            item.content = .reasoning(reasoning)
        case .tool(var call) where !call.status.isFinished:
            call.status = switch turnStatus {
            case .completed: .completed
            case .interrupted: .cancelled
            case .failed: .failed
            }
            item.content = .tool(call)
        default:
            return nil
        }
        return item
    }

    static func fileChanges(_ changes: JSON) -> [FileChange] {
        (changes.array ?? []).compactMap { change in
            guard let path = change["path"].string else { return nil }
            let diff = change["diff"].string ?? ""
            switch change["kind"]["type"].string {
            // For added and deleted files `diff` holds the raw content.
            case "add": return .comparing(path: path, old: nil, new: diff)
            case "delete": return .comparing(path: path, old: diff, new: nil)
            default:
                return FileChange(path: change["kind"]["move_path"].string ?? path, kind: .update, unifiedDiff: diff)
            }
        }
    }

    /// What the user would have typed. `commandActions` carry it without the shell wrapper.
    static func readableCommand(_ command: String, actions: JSON) -> String {
        let parts = (actions.array ?? []).compactMap { $0["command"].string }
        return parts.isEmpty ? unwrappedCommand(command) : parts.joined(separator: " && ")
    }

    /// Strips `/bin/zsh -lc <quoted>`; anything else is returned unchanged.
    static func unwrappedCommand(_ command: String) -> String {
        guard let match = command.wholeMatch(of: /(?:\S*\/)?(?:zsh|bash|sh) -l?c (.+)/.dotMatchesNewlines()) else {
            return command
        }
        return unquotedWord(match.1) ?? String(match.1)
    }

    /// Undoes POSIX shell quoting. `nil` when `text` is not exactly one word.
    private static func unquotedWord(_ text: Substring) -> String? {
        var word = ""
        var quote: Character?
        var isEscaped = false
        for character in text {
            if isEscaped {
                // Inside double quotes a backslash only escapes these.
                if quote == "\"", !"\"\\$`\n".contains(character) { word.append("\\") }
                word.append(character)
                isEscaped = false
            } else if character == "\\", quote != "'" {
                isEscaped = true
            } else if character == quote {
                quote = nil
            } else if quote == nil, character == "'" || character == "\"" {
                quote = character
            } else if quote == nil, character.isWhitespace {
                return nil
            } else {
                word.append(character)
            }
        }
        return quote == nil && !isEscaped ? word : nil
    }

    // MARK: Private

    private static func content(of json: JSON, isStreaming: Bool) -> TranscriptItem.Content? {
        switch json["type"].string {
        case "agentMessage", "plan":
            let text = json["text"].string ?? ""
            // A message that has just started is empty until its deltas arrive.
            guard !text.isEmpty || isStreaming && json["type"].string == "agentMessage" else { return nil }
            return .assistant(AssistantMessage(text: text, isStreaming: isStreaming))

        case "reasoning":
            var text = joinedParts(json["summary"])
            if text.isEmpty { text = joinedParts(json["content"]) }
            return text.isEmpty ? nil : .reasoning(Reasoning(text: text, isStreaming: isStreaming))

        case "commandExecution":
            return .tool(command(json, isStreaming: isStreaming))

        case "fileChange":
            let changes = fileChanges(json["changes"])
            return .tool(ToolCall(
                kind: .edit,
                name: "apply_patch",
                title: changes.count == 1 ? changes[0].path : "\(changes.count) 个文件",
                fileChanges: changes,
                status: status(json, isStreaming: isStreaming)
            ))

        case "mcpToolCall":
            let tool = json["tool"].string ?? ""
            let result = json["result"]
            let output = json["error"]["message"].string
                ?? nonEmpty(texts(result["content"]))
                ?? nonEmpty(result["structuredContent"].displayText)
            return .tool(ToolCall(
                kind: .mcp,
                name: tool,
                title: "\(json["server"].string ?? "MCP") · \(tool)",
                input: arguments(json["arguments"]),
                output: output?.clippedForDisplay(),
                status: status(json, isStreaming: isStreaming),
                durationMs: json["durationMs"].int
            ))

        case "dynamicToolCall":
            let tool = json["tool"].string ?? "tool"
            var state = status(json, isStreaming: isStreaming)
            if json["success"].bool == false { state = .failed }
            return .tool(ToolCall(
                kind: .other,
                name: tool,
                title: [json["namespace"].string, tool].compactMap(\.self).joined(separator: " · "),
                input: arguments(json["arguments"]),
                output: nonEmpty(texts(json["contentItems"]))?.clippedForDisplay(),
                status: state,
                durationMs: json["durationMs"].int
            ))

        case "functionCallOutput":
            let name = json["name"].string ?? "function"
            let output = json["output"].string ?? texts(json["output"])
            return .tool(ToolCall(
                kind: .other,
                name: name,
                title: [json["namespace"].string, name].compactMap(\.self).joined(separator: " · "),
                output: nonEmpty(output)?.clippedForDisplay(),
                status: status(json, isStreaming: isStreaming)
            ))

        case "webSearch":
            let action = json["action"]
            let query = nonEmpty(json["query"].string)
                ?? nonEmpty(action["query"].string) ?? nonEmpty(action["url"].string)
            return .tool(ToolCall(
                kind: .web,
                name: "web_search",
                title: query ?? "网页搜索",
                status: status(json, isStreaming: isStreaming)
            ))

        case "imageView":
            return .tool(ToolCall(
                kind: .read,
                name: "view_image",
                title: json["path"].string ?? "图片",
                status: status(json, isStreaming: isStreaming)
            ))

        case "imageGeneration":
            // `result` is the image itself in base64 and is deliberately left out.
            let failed = !json["failure"].isNull
            return .tool(ToolCall(
                kind: .other,
                name: "image_generation",
                title: nonEmpty(json["revisedPrompt"].string?.asSessionTitle()) ?? "生成图片",
                output: json["savedPath"].string,
                status: failed ? .failed : status(json, isStreaming: isStreaming)
            ))

        case "collabAgentToolCall":
            let tool = json["tool"].string ?? "agent"
            let prompt = nonEmpty(json["prompt"].string)
            return .tool(ToolCall(
                kind: .agent,
                name: tool,
                title: nonEmpty(prompt?.asSessionTitle()) ?? tool,
                input: prompt,
                status: status(json, isStreaming: isStreaming)
            ))

        case "subAgentActivity":
            var state = status(json, isStreaming: isStreaming)
            if json["kind"].string == "interrupted" { state = .cancelled }
            return .tool(ToolCall(
                kind: .agent,
                name: "subagent",
                title: nonEmpty(json["agentPath"].string) ?? "子代理",
                status: state
            ))

        case "contextCompaction":
            return isStreaming ? nil : .notice(Notice(level: .info, text: "上下文已压缩"))

        default:
            return nil
        }
    }

    private static func command(_ json: JSON, isStreaming: Bool) -> ToolCall {
        let command = json["command"].string ?? ""
        let actions = json["commandActions"]
        let types = Set((actions.array ?? []).compactMap { $0["type"].string })
        let isLookup = !types.isEmpty && types.isSubset(of: ["read", "listFiles", "search"])
        let kind: ToolCall.Kind = !isLookup ? .command : types.contains("search") ? .search : .read
        let title = readableCommand(command, actions: actions)
        let full = unwrappedCommand(command)
        return ToolCall(
            kind: kind,
            name: "shell",
            title: title,
            input: full != title || full.contains("\n") ? full : nil,
            output: json["aggregatedOutput"].string?.clippedForDisplay(),
            exitCode: json["exitCode"].int,
            status: status(json, isStreaming: isStreaming),
            durationMs: json["durationMs"].int
        )
    }

    private static func status(_ json: JSON, isStreaming: Bool) -> ToolCall.Status {
        switch json["status"].string {
        case "inProgress", "generating": .running
        case "completed": .completed
        case "failed": .failed
        case "declined": .declined
        case "interrupted": .cancelled
        default: isStreaming ? .running : .completed
        }
    }

    /// Codex Desktop lists attached files as "## <name>: <path>" ahead of the request. Images also
    /// arrive as inputs of their own.
    private static func mentionedFiles(in text: String, id: String) -> [Attachment] {
        guard text.hasPrefix("# Files mentioned by the user") else { return [] }
        let preamble = text.prefix(upTo: text.firstRange(of: "\n## My request")?.lowerBound ?? text.endIndex)
        return preamble.split(separator: "\n").enumerated().compactMap { index, line in
            guard let match = line.wholeMatch(of: /## (.+?): (\/.+)/) else { return nil }
            let path = String(match.2)
            guard !["png", "jpg", "jpeg", "gif", "webp"].contains((path as NSString).pathExtension.lowercased())
            else { return nil }
            return Attachment(id: "\(id):\(index)", kind: .file, name: String(match.1), path: path)
        }
    }

    private static func joinedParts(_ parts: JSON) -> String {
        (parts.array ?? []).compactMap(\.string).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The text blocks of a tool result.
    private static func texts(_ blocks: JSON) -> String {
        (blocks.array ?? []).compactMap { $0["text"].string }.joined(separator: "\n")
    }

    private static func arguments(_ arguments: JSON) -> String? {
        if arguments.object?.isEmpty == true { return nil }
        return nonEmpty(arguments.displayText)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        text?.isEmpty == false ? text : nil
    }

    private static func date(milliseconds: JSON) -> Date? {
        milliseconds.double.map { Date(timeIntervalSince1970: $0 / 1_000) }
    }

    private static func date(seconds: JSON) -> Date? {
        seconds.double.map { Date(timeIntervalSince1970: $0) }
    }
}
