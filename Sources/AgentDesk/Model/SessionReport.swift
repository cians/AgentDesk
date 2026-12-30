import AgentCore
import Foundation

/// Puts sessions into words for a model.
enum SessionReport {
    /// Clients cut off or refuse longer tool results.
    private static let pageLimit = 24_000
    private static let messageLimit = 8_000
    private static let outputLimit = 600
    private static let requestLimit = 12_000

    /// One page of a transcript, in chronological order. Entries are numbered from 1.
    static func page(of items: [TranscriptItem], before: Int?, limit: Int) -> String {
        let entries = items.enumerated().compactMap { index, item in
            describe(item).map { (number: index + 1, text: $0) }
        }
        let candidates = entries.filter { $0.number < before ?? .max }
        var page: [String] = []
        var length = 0
        var first: Int?
        for entry in candidates.reversed().prefix(limit) {
            let text = "[\(entry.number)] \(entry.text)"
            guard page.isEmpty || length + text.count <= pageLimit else { break }
            page.append(text)
            length += text.count
            first = entry.number
        }
        guard let first else { return "(no entries)" }
        let hasMore = candidates.contains { $0.number < first }
        return (hasMore ? "(earlier entries: call again with before=\(first))\n\n" : "")
            + page.reversed().joined(separator: "\n\n")
    }

    private static func describe(_ item: TranscriptItem) -> String? {
        switch item.content {
        case .user(let message):
            let files = message.attachments.map { "\n(attachment: \($0.path ?? $0.name))" }.joined()
            return "user: \(message.text.clippedForDisplay(limit: messageLimit))\(files)"
        case .assistant(let message):
            return message.text.isEmpty ? nil : "agent: \(message.text.clippedForDisplay(limit: messageLimit))"
        case .tool(let call):
            var text = "tool \(call.name) (\(call.status.rawValue)): \(call.title.clippedForDisplay(limit: outputLimit))"
            for change in call.fileChanges { text += "\n\(change.path) +\(change.additions) -\(change.deletions)" }
            if let output = call.output { text += "\n\(output.clippedForDisplay(limit: outputLimit))" }
            return text
        case .plan(let plan):
            return "to-do list:\n" + plan.steps.map { "- \($0.title) (\($0.status.rawValue))" }.joined(separator: "\n")
        case .notice(let notice):
            return "\(notice.level.rawValue): \(notice.text)"
        case .turnEnd(let summary):
            return summary.status == .completed ? nil : "turn \(summary.status.rawValue)"
        case .reasoning:
            return nil
        }
    }

    /// Describes a request that an agent may decide for the user; `nil` when it may not.
    ///
    /// An agent with full access decides everything. Others leave to the user what is too long to be shown
    /// in full, as nobody should allow what they have not seen, and AgentDesk's own questions, as allowing
    /// those would pass the user's consent on to further sessions.
    /// - Parameter mode: The permission mode of the agent that decides.
    static func decidable(_ request: ApprovalRequest, in mode: PermissionMode) -> String? {
        let hasFullAccess = mode == .fullAccess
        var text: String
        switch request.subject {
        case .command(let command, let directory):
            guard hasFullAccess || !command.isEmpty else { return nil }
            text = "run a command" + (directory.map { " in \($0)" } ?? "") + ":\n\(command)"
        case .fileChanges(let changes):
            guard hasFullAccess || !changes.isEmpty else { return nil }
            text = "change files:\n" + changes.map { "\($0.kind.rawValue) \($0.path)\n\($0.diff)" }.joined(separator: "\n")
        case .tool(let name, let input):
            text = "use the tool \(name):\n\(input)"
        case .plan(let plan):
            text = "carry out this plan:\n\(plan)"
        case .action(let name, let detail):
            guard hasFullAccess else { return nil }
            text = "\(name):\n\(detail)"
        case .questions:
            return nil
        }
        if let reason = request.reason { text += "\n(reason given: \(reason))" }
        guard text.count > requestLimit else { return text }
        return hasFullAccess ? text.clippedForDisplay(limit: requestLimit) : nil
    }

    static func questions(_ questions: [UserQuestion]) -> String {
        questions.map { question in
            let options = question.options.map { option in
                "\n  - \(option.label)" + (option.detail.map { ": \($0)" } ?? "")
            }.joined()
            let rule = question.allowsMultiple ? " (several answers possible)" : ""
            return "- ID \(JSON(question.id).text)\(rule): \(question.question)\(options)"
        }.joined(separator: "\n")
    }

    /// Whether the agent seems to have come to an end, judging by what the client has stored. Clients
    /// do not record that a turn is still running.
    static func looksFinished(_ items: [TranscriptItem]) -> Bool {
        for item in items.reversed() {
            switch item.content {
            case .turnEnd(let summary) where summary.status != .completed: return true
            case .assistant: return true
            case .user, .tool, .reasoning: return false
            case .turnEnd, .notice, .plan: continue
            }
        }
        return true
    }
}
