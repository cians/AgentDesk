import Foundation

/// One entry of a conversation, normalised across clients.
///
/// The JSON encoding is flat and stable: `{"id", "timestamp", "type", "data"}`. The web renderer
/// and the third-party API session store both depend on it.
public struct TranscriptItem: Identifiable, Sendable, Hashable {
    /// Stable across live streaming and history loading whenever the client provides an ID.
    public let id: String
    public var timestamp: Date?
    public var content: Content

    public enum Content: Sendable, Hashable {
        case user(UserMessage)
        case assistant(AssistantMessage)
        case reasoning(Reasoning)
        case tool(ToolCall)
        case plan(Plan)
        case notice(Notice)
        /// Closes a turn. Everything since the preceding `user` item belongs to it.
        case turnEnd(TurnSummary)
    }

    public init(id: String, timestamp: Date? = nil, content: Content) {
        self.id = id
        self.timestamp = timestamp
        self.content = content
    }
}

public struct UserMessage: Codable, Sendable, Hashable {
    public var text: String
    public var attachments: [Attachment]

    public init(text: String, attachments: [Attachment] = []) {
        self.text = text
        self.attachments = attachments
    }
}

public struct Attachment: Identifiable, Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case image, file }

    public var id: String
    public var kind: Kind
    public var name: String
    /// Absolute path of a local file. Always set for attachments the user adds in AgentDesk.
    public var path: String?
    /// `data:` URL, used when history embeds the image instead of referencing a file.
    public var dataURL: String?

    public init(id: String = UUID().uuidString, kind: Kind, name: String, path: String? = nil, dataURL: String? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.path = path
        self.dataURL = dataURL
    }
}

public struct AssistantMessage: Codable, Sendable, Hashable {
    /// Markdown.
    public var text: String
    public var isStreaming: Bool

    public init(text: String, isStreaming: Bool = false) {
        self.text = text
        self.isStreaming = isStreaming
    }
}

public struct Reasoning: Codable, Sendable, Hashable {
    /// Markdown. May be empty when the client hides the reasoning but reports that it happened.
    public var text: String
    public var isStreaming: Bool

    public init(text: String, isStreaming: Bool = false) {
        self.text = text
        self.isStreaming = isStreaming
    }
}

public struct ToolCall: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case command, edit, read, search, web, mcp
        /// Work handed to a sub-agent.
        case agent
        case other
    }

    public enum Status: String, Codable, Sendable {
        case running, awaitingApproval, completed, failed, declined, cancelled

        public var isFinished: Bool { self != .running && self != .awaitingApproval }
    }

    public var kind: Kind
    /// The client's own tool name, e.g. "Bash" or "run_command".
    public var name: String
    /// One line: the command, the file path, the query.
    public var title: String
    /// Optional explanation supplied by the model.
    public var detail: String?
    /// Full input as text (multi-line command or pretty JSON). `nil` when `title` says it all.
    public var input: String?
    /// Output as plain text, already clipped with `String.clippedForDisplay()`.
    public var output: String?
    public var exitCode: Int?
    public var fileChanges: [FileChange]
    public var status: Status
    public var durationMs: Int?
    /// The agents this call started or addressed. Providers emit the item again when one of them
    /// changes its status, even after the call itself has finished.
    public var subagents: [Subagent]

    public init(
        kind: Kind,
        name: String,
        title: String,
        detail: String? = nil,
        input: String? = nil,
        output: String? = nil,
        exitCode: Int? = nil,
        fileChanges: [FileChange] = [],
        status: Status = .running,
        durationMs: Int? = nil,
        subagents: [Subagent] = []
    ) {
        self.kind = kind
        self.name = name
        self.title = title
        self.detail = detail
        self.input = input
        self.output = output
        self.exitCode = exitCode
        self.fileChanges = fileChanges
        self.status = status
        self.durationMs = durationMs
        self.subagents = subagents
    }
}

public struct FileChange: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case add, update, delete }

    public var path: String
    public var kind: Kind
    /// Unified diff hunks without `---`/`+++` file headers. Every line starts with
    /// `@@`, a space, `+`, `-` or `\`.
    public var diff: String
    public var additions: Int
    public var deletions: Int

    public init(path: String, kind: Kind, diff: String, additions: Int, deletions: Int) {
        self.path = path
        self.kind = kind
        self.diff = diff
        self.additions = additions
        self.deletions = deletions
    }

    /// Wraps an existing unified diff, dropping file headers and counting changed lines.
    public init(path: String, kind: Kind, unifiedDiff: String) {
        var lines: [Substring] = []
        var additions = 0
        var deletions = 0
        var insideHunk = false
        for line in unifiedDiff.textLines {
            if line.hasPrefix("@@") {
                insideHunk = true
            } else if !insideHunk {
                continue
            } else if line.hasPrefix("+") {
                additions += 1
            } else if line.hasPrefix("-") {
                deletions += 1
            }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        self.init(
            path: path, kind: kind, diff: lines.joined(separator: "\n"), additions: additions, deletions: deletions
        )
    }
}

/// The agent's to-do list. Providers reuse one item ID per turn so updates replace the list in place.
public struct Plan: Codable, Sendable, Hashable {
    public struct Step: Codable, Sendable, Hashable {
        public enum Status: String, Codable, Sendable { case pending, inProgress, completed }
        public var title: String
        public var status: Status

        public init(title: String, status: Status) {
            self.title = title
            self.status = status
        }
    }

    public var steps: [Step]

    public init(steps: [Step]) { self.steps = steps }

    public var completedCount: Int { steps.count { $0.status == .completed } }
    public var isCompleted: Bool { completedCount == steps.count }
    /// What is being worked on, or else comes next.
    public var currentStep: Step? {
        steps.first { $0.status == .inProgress } ?? steps.first { $0.status == .pending }
    }
}

public struct Notice: Codable, Sendable, Hashable {
    public enum Level: String, Codable, Sendable { case info, warning, error }

    public var level: Level
    public var text: String

    public init(level: Level, text: String) {
        self.level = level
        self.text = text
    }
}

public struct TurnSummary: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable { case completed, interrupted, failed }

    public var status: Status
    public var durationMs: Int?

    public init(status: Status, durationMs: Int? = nil) {
        self.status = status
        self.durationMs = durationMs
    }
}

// MARK: - Codable

extension TranscriptItem: Codable {
    private enum CodingKeys: String, CodingKey { case id, timestamp, type, data }
    private enum Kind: String, Codable { case user, assistant, reasoning, tool, plan, notice, turnEnd }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp)
        content = switch try container.decode(Kind.self, forKey: .type) {
        case .user: .user(try container.decode(UserMessage.self, forKey: .data))
        case .assistant: .assistant(try container.decode(AssistantMessage.self, forKey: .data))
        case .reasoning: .reasoning(try container.decode(Reasoning.self, forKey: .data))
        case .tool: .tool(try container.decode(ToolCall.self, forKey: .data))
        case .plan: .plan(try container.decode(Plan.self, forKey: .data))
        case .notice: .notice(try container.decode(Notice.self, forKey: .data))
        case .turnEnd: .turnEnd(try container.decode(TurnSummary.self, forKey: .data))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(timestamp, forKey: .timestamp)
        func write(_ kind: Kind, _ data: some Encodable) throws {
            try container.encode(kind, forKey: .type)
            try container.encode(data, forKey: .data)
        }
        switch content {
        case .user(let value): try write(.user, value)
        case .assistant(let value): try write(.assistant, value)
        case .reasoning(let value): try write(.reasoning, value)
        case .tool(let value): try write(.tool, value)
        case .plan(let value): try write(.plan, value)
        case .notice(let value): try write(.notice, value)
        case .turnEnd(let value): try write(.turnEnd, value)
        }
    }

    /// Shared coders: dates are integral-millisecond Unix timestamps.
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}
