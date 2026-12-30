import Foundation

/// The client that executes a session. A session belongs to exactly one provider for its whole life.
public enum ProviderID: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case claude
    case codex
    case antigravity
    /// User-added third-party LLM APIs, driven by AgentDesk's built-in agent loop.
    case api

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .api: "第三方 API"
        }
    }
}

/// Who trained a model. Independent of the provider: Antigravity also serves Claude models.
public enum ModelFamily: String, Codable, Sendable, Hashable, CaseIterable {
    case claude
    case gpt
    case gemini
    case other

    public static func infer(from modelID: String) -> ModelFamily {
        let id = modelID.lowercased()
        if ["claude", "opus", "sonnet", "haiku", "fable"].contains(where: id.contains) { return .claude }
        if id.contains("gemini") { return .gemini }
        if id.contains("gpt") || id.contains("codex") || id.wholeMatch(of: /o\d.*/) != nil { return .gpt }
        return .other
    }
}

public struct ModelInfo: Identifiable, Codable, Sendable, Hashable {
    /// Opaque value handed back to the provider in `TurnSettings.modelID`. Unique within the provider.
    public var id: String
    public var provider: ProviderID
    public var displayName: String
    public var detail: String?
    public var family: ModelFamily
    /// Sub-heading inside the provider's section, e.g. the name of a third-party endpoint.
    public var group: String?
    /// Supported reasoning efforts from lowest to highest. Empty when effort is not adjustable.
    public var efforts: [ReasoningEffort]
    public var defaultEffort: ReasoningEffort?
    public var isDefault: Bool
    /// Older models, tucked behind "更多模型" in the picker.
    public var isLegacy: Bool
    public var supportsImages: Bool
    public var contextWindow: Int?

    public init(
        id: String,
        provider: ProviderID,
        displayName: String,
        detail: String? = nil,
        family: ModelFamily? = nil,
        group: String? = nil,
        efforts: [ReasoningEffort] = [],
        defaultEffort: ReasoningEffort? = nil,
        isDefault: Bool = false,
        isLegacy: Bool = false,
        supportsImages: Bool = true,
        contextWindow: Int? = nil
    ) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.detail = detail
        self.family = family ?? .infer(from: id)
        self.group = group
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.isDefault = isDefault
        self.isLegacy = isLegacy
        self.supportsImages = supportsImages
        self.contextWindow = contextWindow
    }
}

/// Open-ended because each client adds its own levels over time.
public struct ReasoningEffort: RawRepresentable, Codable, Sendable, Hashable, ExpressibleByStringLiteral {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var displayName: String {
        switch rawValue {
        case "none", "off": "关闭"
        case "minimal": "极低"
        case "low": "低"
        case "medium": "中"
        case "high": "高"
        case "xhigh": "超高"
        case "max": "最高"
        case "ultra": "Ultra"
        case "persistent": "持续"
        default: rawValue.capitalized
        }
    }
}

/// How much the agent may do without asking. Providers map these onto their native modes.
///
/// Ordered: a later mode allows everything an earlier one does.
public enum PermissionMode: String, Codable, Sendable, Hashable, CaseIterable, Identifiable, Comparable {
    /// Read-only; propose a plan first.
    case plan
    /// Ask before edits and commands.
    case ask
    /// Edits inside the working directory are automatic; other actions still ask.
    case acceptEdits
    /// The client's own reviewer decides; only risky actions ask.
    case auto
    /// Never ask.
    case fullAccess

    public var id: String { rawValue }

    public static func < (lhs: PermissionMode, rhs: PermissionMode) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    public var displayName: String {
        switch self {
        case .plan: "计划模式"
        case .ask: "请求批准"
        case .acceptEdits: "自动接受编辑"
        case .auto: "智能批准"
        case .fullAccess: "完全访问"
        }
    }

    public var detail: String {
        switch self {
        case .plan: "只读，先给出计划"
        case .ask: "编辑文件和运行命令前询问"
        case .acceptEdits: "自动编辑工作目录内的文件，命令仍会询问"
        case .auto: "由客户端自动审查，只在有风险时询问"
        case .fullAccess: "不再询问，可读写任意文件并联网"
        }
    }
}

/// Settings the user can change between turns.
public struct TurnSettings: Codable, Sendable, Hashable {
    /// `nil` lets the client use its own default.
    public var modelID: String?
    public var effort: ReasoningEffort?
    public var permissionMode: PermissionMode

    public init(modelID: String? = nil, effort: ReasoningEffort? = nil, permissionMode: PermissionMode = .ask) {
        self.modelID = modelID
        self.effort = effort
        self.permissionMode = permissionMode
    }
}

/// Identifies a session in its provider's own store.
public struct SessionKey: Codable, Sendable, Hashable, CustomStringConvertible {
    public var provider: ProviderID
    public var id: String

    public init(_ provider: ProviderID, _ id: String) {
        self.provider = provider
        self.id = id
    }

    public var description: String { "\(provider.rawValue):\(id)" }
}

/// One row of the sidebar, as reported by a provider.
public struct SessionSummary: Identifiable, Codable, Sendable, Hashable {
    public var key: SessionKey
    /// Never empty. Providers fall back to the first line of the first prompt.
    public var title: String
    /// The directory the session was started in, exactly as the client recorded it.
    public var directory: String?
    public var createdAt: Date?
    public var updatedAt: Date
    public var modelID: String?
    public var effort: ReasoningEffort?
    /// Which front end created the session, e.g. "claude-desktop", "Codex Desktop", "cli".
    public var origin: String?
    /// Headless runs (scripts, SDK jobs, temp-directory evaluations). Hidden by default.
    public var isAutomated: Bool
    /// The client keeps `directory` as a project of its own, so it is one even inside another project.
    public var isInOwnProject: Bool

    public var id: SessionKey { key }

    public init(
        key: SessionKey,
        title: String,
        directory: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date,
        modelID: String? = nil,
        effort: ReasoningEffort? = nil,
        origin: String? = nil,
        isAutomated: Bool = false,
        isInOwnProject: Bool = false
    ) {
        self.key = key
        self.title = title
        self.directory = directory
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.modelID = modelID
        self.effort = effort
        self.origin = origin
        self.isAutomated = isAutomated
        self.isInOwnProject = isInOwnProject
    }
}
