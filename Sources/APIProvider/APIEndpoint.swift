import Foundation

/// A third-party LLM service added by the user. API keys live in a `CredentialStore`, never here.
public struct APIEndpoint: Identifiable, Codable, Sendable, Hashable {
    /// Wire protocol spoken by the service.
    public enum Format: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
        case openAIChat
        case openAIResponses
        case anthropicMessages

        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .openAIChat: "OpenAI Chat Completions"
            case .openAIResponses: "OpenAI Responses"
            case .anthropicMessages: "Anthropic Messages"
            }
        }
    }

    public struct Model: Identifiable, Codable, Sendable, Hashable {
        /// Model name sent to the service.
        public var id: String
        public var displayName: String
        public var contextWindow: Int
        public var supportsImages: Bool
        public var supportsTools: Bool
        /// Whether to offer reasoning-effort levels.
        public var supportsReasoningEffort: Bool

        public init(
            id: String,
            displayName: String? = nil,
            contextWindow: Int = 128_000,
            supportsImages: Bool = false,
            supportsTools: Bool = true,
            supportsReasoningEffort: Bool = false
        ) {
            self.id = id
            self.displayName = displayName ?? id
            self.contextWindow = contextWindow
            self.supportsImages = supportsImages
            self.supportsTools = supportsTools
            self.supportsReasoningEffort = supportsReasoningEffort
        }
    }

    public var id: String
    public var name: String
    /// Up to and including the version segment, e.g. `https://api.example.com/v1`.
    public var baseURL: String
    public var format: Format
    public var models: [Model]

    public init(
        id: String = UUID().uuidString, name: String, baseURL: String, format: Format, models: [Model] = []
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.format = format
        self.models = models
    }
}
