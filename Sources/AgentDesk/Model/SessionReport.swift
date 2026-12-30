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

    /// A request an agent may decide for the user. `nil` for all others: plans, other tools, AgentDesk's
    /// own questions, and whatever is too long to be shown in full, as nobody should allow what they
    /// have not seen.
    static func decidable(_ request: ApprovalRequest) -> String? {
        var text: String
        switch request.subject {
        case .command(let command, let directory):
            guard !command.isEmpty else { return nil }
            text = "run a command" + (directory.map { " in \($0)" } ?? "") + ":\n\(command)"
        case .fileChanges(let changes):
            guard !changes.isEmpty else { return nil }
            text = "change files:\n" + changes.map { "\($0.kind.rawValue) \($0.path)\n\($0.diff)" }.joined(separator: "\n")
        case .tool, .action, .plan, .questions:
            return nil
        }
        if let reason = request.reason { text += "\n(reason given: \(reason))" }
        return text.count <= requestLimit ? text : nil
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
