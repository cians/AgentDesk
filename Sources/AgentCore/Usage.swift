import Foundation

/// History of a session as stored by its client.
public struct SessionHistory: Sendable, Hashable {
    /// Oldest first.
    public var items: [TranscriptItem]
    /// Context usage after the last turn, when the client recorded it.
    public var contextUsage: ContextUsage?

    public init(items: [TranscriptItem], contextUsage: ContextUsage? = nil) {
        self.items = items
        self.contextUsage = contextUsage
    }
}

/// How full the model's context window is.
public struct ContextUsage: Sendable, Hashable, Codable {
    public struct Segment: Sendable, Hashable, Codable {
        public enum Kind: String, Sendable, Codable, CaseIterable {
            /// System prompt, tool definitions, memory files, skills.
            case instructions
            case conversation
        }

        public var kind: Kind
        /// Specific name when the client reports a finer split, e.g. "系统提示" or "技能".
        public var name: String
        public var tokens: Int

        public init(kind: Kind, name: String, tokens: Int) {
            self.kind = kind
            self.name = name
            self.tokens = tokens
        }
    }

    public var usedTokens: Int
    public var windowTokens: Int
    /// Breakdown of `usedTokens`. Empty when the client only reports a total.
    public var segments: [Segment]
    /// The split was derived by AgentDesk rather than reported by the client.
    public var isBreakdownEstimated: Bool

    public init(usedTokens: Int, windowTokens: Int, segments: [Segment] = [], isBreakdownEstimated: Bool = false) {
        self.usedTokens = usedTokens
        self.windowTokens = windowTokens
        self.segments = segments
        self.isBreakdownEstimated = isBreakdownEstimated
    }

    /// Splits `usedTokens` given the size of the first request of the session, which consists of
    /// the instructions, the tool definitions and the first prompt.
    public static func estimating(
        usedTokens: Int, windowTokens: Int, firstRequestTokens: Int?, firstPrompt: String?
    ) -> ContextUsage {
        guard let firstRequestTokens, firstRequestTokens > 0 else {
            return ContextUsage(usedTokens: usedTokens, windowTokens: windowTokens)
        }
        let promptTokens = (firstPrompt ?? "").estimatedTokenCount
        let instructions = min(max(0, firstRequestTokens - promptTokens), usedTokens)
        return ContextUsage(
            usedTokens: usedTokens,
            windowTokens: windowTokens,
            segments: [
                Segment(kind: .instructions, name: "指令与工具", tokens: instructions),
                Segment(kind: .conversation, name: "对话", tokens: usedTokens - instructions),
            ],
            isBreakdownEstimated: true
        )
    }

    public var usedFraction: Double {
        windowTokens > 0 ? min(1, Double(usedTokens) / Double(windowTokens)) : 0
    }

    public var freeTokens: Int { max(0, windowTokens - usedTokens) }

    public func tokens(of kind: Segment.Kind) -> Int {
        segments.lazy.filter { $0.kind == kind }.map(\.tokens).reduce(0, +)
    }
}

/// Remaining subscription quota of a client.
public struct UsageLimits: Sendable, Hashable, Codable {
    public struct Window: Sendable, Hashable, Codable {
        /// "每周限额", "5 小时限额", …
        public var title: String
        /// 0...1
        public var remainingFraction: Double
        public var resetsAt: Date?

        public init(title: String, remainingFraction: Double, resetsAt: Date? = nil) {
            self.title = title
            self.remainingFraction = min(1, max(0, remainingFraction))
            self.resetsAt = resetsAt
        }

        /// Title for a rolling window of the given length.
        public static func title(minutes: Int) -> String {
            switch minutes {
            case 10_080: "每周限额"
            case let minutes where minutes % 1_440 == 0: "\(minutes / 1_440) 天限额"
            case let minutes where minutes % 60 == 0: "\(minutes / 60) 小时限额"
            default: "\(minutes) 分钟限额"
            }
        }
    }

    public struct Group: Sendable, Hashable, Codable {
        /// Which models share the quota. `nil` when it covers the whole account.
        public var title: String?
        /// Longest window first.
        public var windows: [Window]

        public init(title: String? = nil, windows: [Window]) {
            self.title = title
            self.windows = windows
        }
    }

    public var groups: [Group]
    public var updatedAt: Date

    public init(groups: [Group], updatedAt: Date = .now) {
        self.groups = groups
        self.updatedAt = updatedAt
    }
}

extension String {
    /// Rough token count: about four ASCII characters or one CJK character per token.
    public var estimatedTokenCount: Int {
        var ascii = 0
        var other = 0
        for scalar in unicodeScalars {
            if scalar.isASCII { ascii += 1 } else { other += 1 }
        }
        return ascii / 4 + other
    }
}
