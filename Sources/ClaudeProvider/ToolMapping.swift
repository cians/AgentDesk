import AgentCore
import Foundation

/// The outcome of one tool call, as found in a `user` message.
struct ToolResult {
    var id: String
    var text: String
    var isError: Bool
    /// `tool_use_result` (live) / `toolUseResult` (history).
    var structured: JSON
    /// The user or a permission rule refused the call.
    var isRejected: Bool

    /// The results carried by a `user` message or history record.
    static func all(in record: JSON) -> [ToolResult] {
        let blocks = record["message"]["content"].array ?? []
        let structured = record["tool_use_result"].isNull ? record["toolUseResult"] : record["tool_use_result"]
        return blocks.compactMap { block in
            guard block["type"].string == "tool_result", let id = block["tool_use_id"].string else { return nil }
            let meta = record["tool_result_meta"].array?.first { $0["id"].string == id }
            let decision = meta?["permission_decision"] ?? record["permissionDecision"]
            return ToolResult(
                id: id,
                text: text(of: block["content"]),
                isError: block["is_error"].bool ?? false,
                structured: structured,
                isRejected: decision["decision"].string == "reject"
            )
        }
    }

    private static func text(of content: JSON) -> String {
        if let string = content.string { return string }
        return (content.array ?? [])
            .compactMap { block in
                switch block["type"].string {
                case "text": block["text"].string
                case "image": "[图片]"
                default: nil
                }
            }
            .joined(separator: "\n")
    }
}

/// Maps the CLI's tools onto `ToolCall` and `Plan`.
enum ToolMapping {
    static let editTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    /// `Task` in old sessions.
    static let agentTools: Set<String> = ["Agent", "Task"]

    /// A call whose input is still streaming.
    static func placeholder(name: String) -> ToolCall {
        ToolCall(kind: kind(of: name), name: name, title: name)
    }

    static func call(id: String, name: String, input: JSON) -> ToolCall {
        var call = placeholder(name: name)
        switch name {
        case "Bash":
            let command = input["command"].string ?? ""
            let lines = command.split(whereSeparator: \.isNewline)
            call.title = lines.first.map(String.init) ?? name
            call.input = lines.count > 1 ? command : nil
            call.detail = input["description"].string
        case _ where editTools.contains(name):
            let path = path(in: input)
            call.title = path ?? name
            call.fileChanges = path.map { inputChanges(name: name, path: $0, input: input) } ?? []
        case "Read":
            describe(&call, input: input, titleKey: "file_path")
        case "Grep", "Glob":
            describe(&call, input: input, titleKey: "pattern")
        case "LS":
            describe(&call, input: input, titleKey: "path")
        case "WebSearch":
            describe(&call, input: input, titleKey: "query")
        case "WebFetch":
            describe(&call, input: input, titleKey: "url")
        case _ where agentTools.contains(name):
            call.title = input["description"].string ?? name
            call.input = input["prompt"].string
            call.subagents = [Subagent(id: id, title: call.title, role: input["subagent_type"].string)]
        case "ExitPlanMode":
            call.title = "提交计划"
            call.input = input["plan"].string
        case "AskUserQuestion":
            call.title = input["questions"][0]["question"].string ?? name
            call.input = input.prettyText
        default:
            let parts = name.split(separator: "__", maxSplits: 2).map(String.init)
            if call.kind == .mcp, parts.count == 3 { call.title = "\(parts[1]) · \(parts[2])" }
            call.input = input.object?.isEmpty == false ? input.prettyText : nil
        }
        return call
    }

    static func complete(_ call: inout ToolCall, with result: ToolResult) {
        let previousOutput = call.output
        var output = result.text
        if result.isError {
            output = output.replacingOccurrences(of: "<tool_use_error>", with: "")
                .replacingOccurrences(of: "</tool_use_error>", with: "")
            if call.name == "Bash", let match = output.prefixMatch(of: /Exit code (\d+)\n?/) {
                call.exitCode = Int(match.1)
                output = String(output[match.range.upperBound...])
            }
        }
        call.output = output.isEmpty ? nil : output.clippedForDisplay()
        call.status = if result.isRejected {
            .declined
        } else if result.text.hasPrefix(TypedPrompt.interruptionMarker) {
            .cancelled
        } else if result.isError {
            .failed
        } else {
            .completed
        }
        if editTools.contains(call.name), let change = patchedChange(result.structured) {
            call.fileChanges = [change]
        }
        if agentTools.contains(call.name) {
            completeAgentCall(&call, with: result, previousOutput: previousOutput)
        }
    }

    // MARK: Sub-agents

    /// The state named by `task_updated`, `task_notification` and `<task-notification>`.
    static func agentStatus(_ name: String?) -> ToolCall.Status? {
        switch name {
        case "completed": .completed
        case "failed": .failed
        case "killed", "stopped", "cancelled": .cancelled
        default: nil
        }
    }

    static func updateAgent(of call: inout ToolCall, status: ToolCall.Status, report: String? = nil) {
        guard !call.subagents.isEmpty else { return }
        call.subagents[0].status = status
        if let report, !report.isEmpty { call.output = report.clippedForDisplay() }
    }

    /// A foreground agent ends with the call; a background one only starts here.
    private static func completeAgentCall(
        _ call: inout ToolCall, with result: ToolResult, previousOutput: String?
    ) {
        let isLaunch = !result.isError && (
            result.structured["isAsync"].bool == true || result.text.hasPrefix("Async agent launched")
        )
        if isLaunch {
            // The launch text is internal metadata; the report arrives with the completion.
            call.output = previousOutput
        } else if !result.isError {
            let blocks = result.structured["content"].array?.compactMap { $0["text"].string } ?? []
            let report = blocks.isEmpty ? agentReport(from: result.text) : blocks.joined(separator: "\n")
            call.output = report.isEmpty ? nil : report.clippedForDisplay()
        }
        guard !call.subagents.isEmpty else { return }
        if !isLaunch { call.subagents[0].status = call.status }
        if let model = result.structured["resolvedModel"].string { call.subagents[0].modelID = model }
    }

    /// Removes what the CLI wraps around a report for the model's benefit.
    static func agentReport(from text: String) -> String {
        var report = Substring(text)
        if let trailer = report.range(of: "\nagentId: ", options: .backwards) {
            report = report[..<trailer.lowerBound]
        }
        if report.hasSuffix("</usage>"), let usage = report.range(of: "<usage>", options: .backwards) {
            report = report[..<usage.lowerBound]
        }
        if report.hasPrefix("[Subagent hand-back]"), let start = report.range(of: "The report follows:\n") {
            // The preamble announces that every line of the report is indented.
            report = Substring(report[start.upperBound...]
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.hasPrefix("  ") ? $0.dropFirst(2) : $0 }
                .joined(separator: "\n"))
        }
        return report.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Plans

    /// Tools whose item is only created once the input shows whether it is a to-do list.
    static func mayBePlan(name: String) -> Bool {
        name == "TodoWrite" || (name.hasPrefix("mcp__") && (name.contains("plan") || name.contains("todo")))
    }

    /// Any input that lists steps with a status, which covers `TodoWrite` and the planning tools
    /// that front ends add through MCP.
    static func plan(from input: JSON) -> Plan? {
        for value in (input.object ?? [:]).values {
            guard let entries = value.array, !entries.isEmpty else { continue }
            let steps = entries.compactMap(step)
            if steps.count == entries.count { return Plan(steps: steps) }
        }
        return nil
    }

    private static func step(_ entry: JSON) -> Plan.Step? {
        let status: Plan.Step.Status? = switch entry["status"].string {
        case "pending": .pending
        case "in_progress", "inProgress": .inProgress
        case "completed": .completed
        default: nil
        }
        let title = ["content", "step", "title", "description", "text"].lazy.compactMap { entry[$0].string }.first
        guard let status, let title else { return nil }
        return Plan.Step(title: title, status: status)
    }

    // MARK: File changes

    static func path(in input: JSON) -> String? {
        input["file_path"].string ?? input["notebook_path"].string
    }

    /// The change as far as the input alone describes it; line numbers are relative to the snippet.
    static func inputChanges(name: String, path: String, input: JSON) -> [FileChange] {
        switch name {
        case "Write":
            return [.comparing(path: path, old: nil, new: input["content"].string ?? "")]
        case "NotebookEdit":
            return [.comparing(path: path, old: "", new: input["new_source"].string ?? "")]
        default:
            let edits = input["edits"].array ?? [input]
            let changes = edits.map {
                FileChange.comparing(path: path, old: $0["old_string"].string ?? "", new: $0["new_string"].string ?? "")
            }
            return [FileChange(
                path: path, kind: .update,
                diff: changes.map(\.diff).joined(separator: "\n"),
                additions: changes.map(\.additions).reduce(0, +),
                deletions: changes.map(\.deletions).reduce(0, +)
            )]
        }
    }

    /// The change the CLI reports after applying it, with real line numbers.
    private static func patchedChange(_ structured: JSON) -> FileChange? {
        guard let path = structured["filePath"].string,
              let hunks = structured["structuredPatch"].array, !hunks.isEmpty
        else { return nil }
        let diff = hunks.map { hunk in
            let header = "@@ -\(hunk["oldStart"].int ?? 0),\(hunk["oldLines"].int ?? 0)"
                + " +\(hunk["newStart"].int ?? 0),\(hunk["newLines"].int ?? 0) @@"
            return ([header] + (hunk["lines"].array ?? []).compactMap(\.string)).joined(separator: "\n")
        }
        return FileChange(
            path: path,
            kind: structured["type"].string == "create" ? .add : .update,
            unifiedDiff: diff.joined(separator: "\n")
        )
    }

    // MARK: Private

    private static func kind(of name: String) -> ToolCall.Kind {
        switch name {
        case "Bash": .command
        case _ where editTools.contains(name): .edit
        case "Read": .read
        case "Grep", "Glob", "LS": .search
        case "WebSearch", "WebFetch": .web
        case _ where agentTools.contains(name): .agent
        case _ where name.hasPrefix("mcp__"): .mcp
        default: .other
        }
    }

    /// Uses one input field as the title and keeps the whole input only when it says more.
    private static func describe(_ call: inout ToolCall, input: JSON, titleKey: String) {
        call.title = input[titleKey].string ?? call.name
        if (input.object?.count ?? 0) > 1 { call.input = input.prettyText }
    }
}
