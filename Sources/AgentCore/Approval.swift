import Foundation

/// The agent is blocked until the user answers.
public struct ApprovalRequest: Identifiable, Sendable, Hashable {
    public enum Subject: Sendable, Hashable {
        case command(String, directory: String?)
        case fileChanges([FileChange])
        /// Any other tool; `input` is pretty-printed.
        case tool(name: String, input: String)
        /// Something AgentDesk's own tools would do. Both texts are for the user; `name` completes
        /// "允许…吗？".
        case action(String, detail: String)
        /// The agent finished planning and asks to start working. Markdown.
        case plan(String)
        case questions([UserQuestion])
    }

    public var id: String
    /// The transcript item this request belongs to, when there is one.
    public var itemID: String?
    /// Set when a sub-agent asks rather than the main agent.
    public var subagentID: Subagent.ID?
    public var subject: Subject
    /// The agent's justification.
    public var reason: String?
    /// Label of the "don't ask again" choice, e.g. "本会话内允许编辑文件". `nil` when not offered.
    public var sessionGrantLabel: String?

    public init(
        id: String,
        itemID: String? = nil,
        subagentID: Subagent.ID? = nil,
        subject: Subject,
        reason: String? = nil,
        sessionGrantLabel: String? = nil
    ) {
        self.id = id
        self.itemID = itemID
        self.subagentID = subagentID
        self.subject = subject
        self.reason = reason
        self.sessionGrantLabel = sessionGrantLabel
    }
}

public struct UserQuestion: Identifiable, Sendable, Hashable {
    public struct Option: Sendable, Hashable {
        public var label: String
        public var detail: String?

        public init(label: String, detail: String? = nil) {
            self.label = label
            self.detail = detail
        }
    }

    public var id: String
    /// Very short topic label.
    public var header: String?
    public var question: String
    public var options: [Option]
    public var allowsMultiple: Bool

    public init(id: String, header: String? = nil, question: String, options: [Option], allowsMultiple: Bool = false) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.allowsMultiple = allowsMultiple
    }
}

public enum ApprovalDecision: Sendable, Hashable {
    case allow
    /// Only offered when `ApprovalRequest.sessionGrantLabel` is set.
    case allowForSession
    /// `feedback` is passed to the agent so it can adjust.
    case deny(feedback: String?)
    /// Answers to `.questions`, keyed by `UserQuestion.id`. Free text counts as an answer.
    case answers([String: [String]])
}
