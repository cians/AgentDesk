import AgentCore
import Foundation

extension ToolCall {
    /// Describes an ACP tool call from the fields its updates have accumulated. The status is the
    /// caller's business, except that a non-zero exit code is visible in `exitCode`.
    init(acp fields: JSON) {
        let title = fields["title"].string
        let name = fields["name"].string ?? title ?? "tool"
        let input = fields["rawInput"].object != nil ? fields["rawInput"] : fields["args"]
        let kind = Self.kind(name: name, acpKind: fields["kind"].string)
        let changes = kind == .edit ? Self.fileChanges(fields) : []

        var output = Self.output(fields)
        var exitCode = fields["rawOutput"]["exit_code"].int
        if kind == .command, let text = output {
            // The exit status is repeated as a header of the output.
            if let match = text.prefixMatch(of: /Command exited with code (-?\d+)\.\n\nCommand output:\n/) {
                exitCode = exitCode ?? Int(match.1)
                output = String(text[match.range.upperBound...])
            }
        }

        let path = fields["locations"][0]["path"].string ?? changes.first?.path ?? input["Path"].string
        // `agy` titles tools it has no special wording for "Run <name>".
        let fallback = title.flatMap { $0 == "Run \(name)" ? nil : $0 } ?? name
        let headline: String
        var inputText = input.object.map { $0.isEmpty } == false ? input.prettyText : nil
        switch kind {
        case .command:
            let command = input["CommandLine"].string
            headline = command ?? fallback
            inputText = command.flatMap { $0.contains("\n") ? $0 : nil }
        case .edit:
            headline = path ?? fallback
            if !changes.isEmpty { inputText = nil }
        case .read:
            headline = path ?? fallback
            inputText = nil
        case .search:
            headline = input["query"].string ?? fallback
            inputText = nil
        case .web:
            headline = input["Url"].string ?? fallback
            inputText = nil
        case .mcp:
            let parts = [input["ServerName"].string, input["ToolName"].string].compactMap(\.self)
            headline = parts.isEmpty ? fallback : parts.joined(separator: " / ")
            if !input["Arguments"].isNull { inputText = input["Arguments"].displayText }
        case .agent:
            headline = input["Role"].string ?? input["title"].string ?? fallback
        case .other:
            headline = input["questions"][0]["question"].string ?? fallback
        }

        self.init(
            kind: kind,
            name: name,
            title: String(headline.prefix { !$0.isNewline }),
            detail: input["toolSummary"].string,
            input: inputText?.clippedForDisplay(),
            output: output.flatMap { $0.isEmpty ? nil : $0.clippedForDisplay() },
            exitCode: exitCode,
            fileChanges: changes
        )
    }

    private static func kind(name: String, acpKind: String?) -> Kind {
        // MCP calls are labelled `execute`, so names come first.
        if name == "call_mcp_tool" || name.hasPrefix("mcp_") { return .mcp }
        if name.contains("subagent") || name.hasPrefix("swarm") { return .agent }
        return switch acpKind {
        case "execute": .command
        case "edit", "delete", "move": .edit
        case "read": .read
        case "search": .search
        case "fetch": .web
        default: .other
        }
    }

    private static func output(_ fields: JSON) -> String? {
        if let text = fields["rawOutput"]["output"].string ?? fields["rawOutput"].string { return text }
        let texts = (fields["content"].array ?? [])
            .filter { $0["type"].string == "content" }
            .compactMap { $0["content"]["text"].string ?? $0["content"]["uri"].string }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    /// One entry per file: `agy` sends a separate diff for every edited passage.
    private static func fileChanges(_ fields: JSON) -> [FileChange] {
        var changes: [FileChange] = []
        for block in fields["content"].array ?? [] where block["type"].string == "diff" {
            guard let path = block["path"].string else { continue }
            let old = block["oldText"].string
            let new = block["newText"].string
            let deleted = fields["kind"].string == "delete" && new == nil
            let change = FileChange.comparing(path: path, old: old, new: deleted ? nil : new ?? "")
            if let index = changes.firstIndex(where: { $0.path == path }) {
                changes[index].diff += "\n" + change.diff
                changes[index].additions += change.additions
                changes[index].deletions += change.deletions
            } else {
                changes.append(change)
            }
        }
        return changes
    }
}
