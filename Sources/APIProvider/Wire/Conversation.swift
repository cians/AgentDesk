import AgentCore
import Foundation

/// The conversation as it is stored and replayed. It is independent of any wire format, so the
/// next request may go to a different model, service or protocol.
enum ConversationMessage: Codable, Sendable, Equatable {
    case user(UserTurn)
    case assistant(AssistantTurn)
    case toolResult(ToolResult)
}

struct UserTurn: Codable, Sendable, Equatable {
    var text: String
    var images: [InlineImage] = []
}

struct InlineImage: Codable, Sendable, Equatable {
    var mediaType: String
    var base64: String

    var dataURL: String { "data:\(mediaType);base64,\(base64)" }
}

struct AssistantTurn: Codable, Sendable, Equatable {
    var text: String
    var toolCalls: [ToolRequest] = []
    var replay: ReplayData?
}

/// What only the producing model can read back: signatures, encrypted or raw reasoning.
struct ReplayData: Codable, Sendable, Equatable {
    /// Who can read it, as defined by the wire format that produced it.
    var binding: String
    var json: String

    init(binding: String, value: JSON) {
        self.binding = binding
        json = value.text
    }

    var value: JSON { (try? JSON(parsing: json)) ?? .null }
}

struct ToolRequest: Codable, Sendable, Equatable {
    var id: String
    var name: String
    /// JSON text exactly as the model wrote it.
    var arguments: String

    /// The arguments as an object, or `nil` when the model wrote something else.
    var input: JSON? {
        if arguments.allSatisfy(\.isWhitespace) { return [:] }
        guard let value = try? JSON(parsing: arguments), value.object != nil else { return nil }
        return value
    }

    /// Services reject history whose arguments are not valid JSON.
    var replayableArguments: String { input == nil || arguments.isEmpty ? "{}" : arguments }
}

struct ToolResult: Codable, Sendable, Equatable {
    var callID: String
    var name: String
    var content: String
    var isError: Bool = false

    static func interrupted(_ call: ToolRequest) -> ToolResult {
        ToolResult(
            callID: call.id, name: call.name,
            content: "The user interrupted the turn before this tool finished.", isError: true
        )
    }
}

extension [ConversationMessage] {
    /// Every tool call needs a result directly after its message, or services reject the history.
    /// A crash or a forced quit can leave one without.
    func completingToolCalls() -> [ConversationMessage] {
        var output: [ConversationMessage] = []
        var open: [ToolRequest] = []
        func closeOpenCalls() {
            output += open.map { .toolResult(.interrupted($0)) }
            open = []
        }
        for message in self {
            switch message {
            case .toolResult(let result):
                open.removeAll { $0.id == result.callID }
            case .user:
                closeOpenCalls()
            case .assistant(let turn):
                closeOpenCalls()
                open = turn.toolCalls
            }
            output.append(message)
        }
        closeOpenCalls()
        return output
    }

    /// The same history as plain text, for a model that cannot take tool messages.
    func describingToolCallsAsText() -> [ConversationMessage] {
        map { message in
            switch message {
            case .user:
                return message
            case .assistant(var turn):
                guard !turn.toolCalls.isEmpty else { return message }
                let calls = turn.toolCalls.map { "[Called \($0.name) with \($0.arguments)]" }
                turn.text = ([turn.text] + calls).filter { !$0.isEmpty }.joined(separator: "\n")
                turn.toolCalls = []
                turn.replay = nil
                return .assistant(turn)
            case .toolResult(let result):
                return .user(UserTurn(text: "[Result of \(result.name)]\n\(result.content)"))
            }
        }
    }

    func removingReplayData() -> [ConversationMessage] {
        map { message in
            guard case .assistant(var turn) = message else { return message }
            turn.replay = nil
            return .assistant(turn)
        }
    }

    var hasReplayData: Bool {
        contains { if case .assistant(let turn) = $0 { turn.replay != nil } else { false } }
    }
}
