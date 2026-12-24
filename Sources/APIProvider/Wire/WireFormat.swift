import AgentCore
import Foundation

struct ToolDefinition: Sendable {
    var name: String
    var description: String
    /// JSON Schema of the arguments.
    var parameters: JSON
}

/// Everything needed to ask a model for its next message, in any wire format.
struct GenerationRequest: Sendable {
    var endpointID: String
    var model: String
    var system: String
    var messages: [ConversationMessage]
    var tools: [ToolDefinition] = []
    var effort: ReasoningEffort?
    var supportsImages = true
    var compatibility = Compatibility()
}

/// Optional request features that services differ on. A rejected request is repeated with the
/// offending one changed.
struct Compatibility: Sendable, Equatable {
    enum Thinking: Sendable { case adaptive, budget, off }

    /// Chat Completions: ask for token usage in the stream.
    var sendsStreamOptions = true
    /// Responses: ask for a readable summary of the reasoning.
    var sendsReasoningSummary = true
    /// Messages: how a reasoning effort is expressed.
    var thinking = Thinking.adaptive
    /// Messages: the required output limit.
    var maxTokens = 32_000
}

/// Live output of a response that is still streaming.
enum StreamDelta: Sendable, Equatable {
    case text(String)
    case reasoning(String)
    /// Part of a tool call arrived; nothing to show yet, but the request can no longer be repeated.
    case toolInput
}

struct ModelResponse: Sendable {
    enum StopReason: Sendable, Equatable { case finished, length, refused }

    var text = ""
    var toolCalls: [ToolRequest] = []
    var replay: ReplayData?
    /// Size of the request, including cached parts.
    var inputTokens: Int?
    var outputTokens: Int?
    var stopReason = StopReason.finished
}

/// Accumulates the events of one streamed response.
protocol ResponseDecoder {
    mutating func decode(_ event: SSEEvent) throws -> [StreamDelta]
    /// `nil` when the stream ended before the service declared the response complete.
    func response() -> ModelResponse?
}

/// One HTTP protocol for talking to models.
protocol WireFormat: Sendable {
    /// Appended to the endpoint's base URL.
    var path: String { get }
    func headers(key: String?) -> [String: String]
    func body(for request: GenerationRequest) -> JSON
    func makeDecoder(for request: GenerationRequest) -> any ResponseDecoder
    /// A changed request worth sending after the service rejected this one, or `nil`.
    func adjusting(_ request: GenerationRequest, after error: ServiceError) -> GenerationRequest?
}

extension APIEndpoint.Format {
    var wire: any WireFormat {
        switch self {
        case .openAIChat: OpenAIChatFormat()
        case .openAIResponses: OpenAIResponsesFormat()
        case .anthropicMessages: AnthropicFormat()
        }
    }
}

extension WireFormat {
    static func bearer(_ key: String?) -> [String: String] {
        key.map { ["Authorization": "Bearer \($0)"] } ?? [:]
    }
}

extension ToolRequest {
    /// Some local servers omit call IDs, but results can only be matched through one.
    static func generatedID() -> String {
        "call_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24)
    }
}

extension UserTurn {
    /// The images to send, and the text with a note about any that had to be left out.
    func adapted(toImageSupport supportsImages: Bool) -> (text: String, images: [InlineImage]) {
        guard !supportsImages, !images.isEmpty else { return (text, images) }
        let note = "[\(images.count) image(s) omitted: this model does not accept images]"
        return (text.isEmpty ? note : "\(text)\n\n\(note)", [])
    }
}
