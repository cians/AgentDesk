import AgentCore
import Foundation

/// What the user typed, recovered from a `user` record of the history.
///
/// The CLI and its front ends store much more than that under the `user` type: tool results,
/// notifications, command output, and context they prepend to a prompt in tags.
struct TypedPrompt {
    var text: String
    var attachments: [Attachment]
    /// A slash command or `!` shell line rather than a prompt for the model.
    var isCommand: Bool

    static let interruptionMarker = "[Request interrupted by user"

    /// Item ID of the prompt a sub-agent was started with. The record's `uuid` will not do: the CLI
    /// does not forward the prompt of a background agent, only `task_started` carries it.
    static func subagentPromptID(_ id: Subagent.ID) -> String { "prompt:\(id)" }

    /// Tags wrapping text the client inserted on its own.
    private static let injectedTags: Set<Substring> = [
        "system-reminder", "task-notification", "local-command-stdout", "local-command-stderr",
        "local-command-caveat", "bash-stdout", "bash-stderr", "artifact-view-context", "wake", "relay",
    ]

    /// - Parameter inSubagent: A sub-agent's "user" is the agent that instructs it, whose text is
    ///   shown as written and recorded on the side chain.
    init?(record: JSON, inSubagent: Bool = false) {
        guard record["type"].string == "user",
              inSubagent || record["isSidechain"].bool != true,
              record["isMeta"].bool != true,
              record["isCompactSummary"].bool != true,
              record["isVisibleInTranscriptOnly"].bool != true,
              record["promptSource"].string != "system"
        else { return nil }
        let origin = record["origin"]["kind"].string
        guard origin == nil || origin == "human" else { return nil }

        let content = record["message"]["content"]
        let blocks = content.string.map { [["type": "text", "text": $0] as JSON] } ?? content.array ?? []
        let prefix = record["uuid"].string ?? UUID().uuidString

        var parts: [String] = []
        var images: [Attachment] = []
        var isCommand = false
        for block in blocks {
            switch block["type"].string {
            case "tool_result":
                return nil
            case "image":
                let source = block["source"]
                guard let data = source["data"].string, let type = source["media_type"].string else { continue }
                images.append(Attachment(
                    id: "\(prefix):image\(images.count)", kind: .image, name: "图片 \(images.count + 1)",
                    dataURL: "data:\(type);base64,\(data)"
                ))
            case "text":
                let raw = block["text"].string ?? ""
                if raw.hasPrefix(Self.interruptionMarker) { return nil }
                guard let typed = Self.strip(raw, isHuman: inSubagent || origin == "human") else { return nil }
                if !typed.text.isEmpty { parts.append(typed.text) }
                isCommand = isCommand || typed.isCommand
            default:
                continue
            }
        }
        guard !parts.isEmpty || !images.isEmpty else { return nil }
        text = parts.joined(separator: "\n")
        attachments = images
        self.isCommand = isCommand
    }

    /// Removes the tags in front of a text block. `nil` when the block shows that the record was
    /// not written by the user.
    private static func strip(_ raw: String, isHuman: Bool) -> (text: String, isCommand: Bool)? {
        var rest = Substring(raw)
        var kept = ""
        while true {
            let trimmed = rest.drop(while: \.isWhitespace)
            guard let match = trimmed.prefixMatch(of: /<([a-z][a-z0-9_\-]*)(?:\s[^>]*)?>/) else { break }
            let tag = match.1
            if tag == "command-name" || tag == "command-message" {
                let name = element("command-name", in: trimmed) ?? ""
                let arguments = element("command-args", in: trimmed) ?? ""
                let command = name.hasPrefix("/") ? name : "/\(name)"
                return (arguments.isEmpty ? command : "\(command) \(arguments)", true)
            }
            if tag == "bash-input" {
                return ("!\(element("bash-input", in: trimmed) ?? "")", true)
            }
            guard tag == "pasted_content" || injectedTags.contains(tag) else {
                // Without a stated human origin, any tag marks an inserted record.
                if isHuman { break }
                return nil
            }
            let body = trimmed[match.range.upperBound...]
            let closing = body.range(of: "</\(tag)")
            if tag == "pasted_content" { kept += body[..<(closing?.lowerBound ?? body.endIndex)] }
            rest = closing.flatMap { body[$0.upperBound...].drop { $0 != ">" }.dropFirst() } ?? ""
        }
        return ((kept + rest).trimmingCharacters(in: .whitespacesAndNewlines), false)
    }

    private static func element(_ tag: String, in text: Substring) -> String? {
        guard let opening = text.range(of: "<\(tag)>"),
              let closing = text.range(of: "</\(tag)>", range: opening.upperBound..<text.endIndex)
        else { return nil }
        return text[opening.upperBound..<closing.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
