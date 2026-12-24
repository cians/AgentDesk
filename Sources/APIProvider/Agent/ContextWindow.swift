import AgentCore
import Foundation

/// Estimates how full the model's context is, and makes room when it fills up.
enum ContextWindow {
    static let trimThreshold = 0.85
    static let keptShare = 0.3
    static let removedOutput = "[Earlier tool output was removed to save context.]"
    private static let tokensPerImage = 1_200

    /// Drops the content of tool results older than the most recent part of the conversation.
    /// `nil` when there is nothing left to drop.
    static func trimming(_ messages: [ConversationMessage]) -> [ConversationMessage]? {
        let sizes = messages.map(tokens)
        let kept = Int(Double(sizes.reduce(0, +)) * keptShare)
        var boundary = messages.count
        var recent = 0
        while boundary > 0, recent < kept {
            boundary -= 1
            recent += sizes[boundary]
        }
        // Results the model has not answered yet must stay, however large.
        if let lastReply = messages.lastIndex(where: { if case .assistant = $0 { true } else { false } }) {
            boundary = min(boundary, lastReply)
        }

        var output = messages
        var hasChanged = false
        for index in output.indices.prefix(boundary) {
            guard case .toolResult(var result) = output[index], result.content.utf8.count > removedOutput.utf8.count
            else { continue }
            result.content = removedOutput
            output[index] = .toolResult(result)
            hasChanged = true
        }
        guard hasChanged else { return nil }
        // Signed thinking is only valid after an unchanged history. Other replay data is not tied to it.
        return output.map { message in
            guard case .assistant(var turn) = message, turn.replay?.binding.hasPrefix("messages|") == true
            else { return message }
            turn.replay = nil
            return .assistant(turn)
        }
    }

    static func tokens(of message: ConversationMessage) -> Int {
        switch message {
        case .user(let turn):
            turn.text.estimatedTokenCount + turn.images.count * tokensPerImage
        case .assistant(let turn):
            turn.text.estimatedTokenCount
                + turn.toolCalls.reduce(0) { $0 + $1.name.estimatedTokenCount + $1.arguments.estimatedTokenCount }
        case .toolResult(let result):
            result.content.estimatedTokenCount
        }
    }

    /// Usage after `response`: the service's own count where it gives one, split by estimate.
    static func usage(
        request: GenerationRequest, response: ModelResponse, window: Int
    ) -> ContextUsage {
        let system = request.system.estimatedTokenCount
        let tools = request.tools.reduce(0) {
            $0 + "\($1.name) \($1.description) \($1.parameters.text)".estimatedTokenCount
        }
        let input = response.inputTokens.flatMap { $0 > 0 ? $0 : nil }
            ?? system + tools + request.messages.reduce(0) { $0 + tokens(of: $1) }
        let output = response.outputTokens.flatMap { $0 > 0 ? $0 : nil }
            ?? tokens(of: .assistant(AssistantTurn(text: response.text, toolCalls: response.toolCalls)))
        let used = input + output
        let systemShare = min(system, used)
        let toolShare = min(tools, used - systemShare)
        return ContextUsage(
            usedTokens: used,
            windowTokens: window,
            segments: [
                .init(kind: .instructions, name: "系统提示", tokens: systemShare),
                .init(kind: .instructions, name: "工具", tokens: toolShare),
                .init(kind: .conversation, name: "对话", tokens: used - systemShare - toolShare),
            ],
            isBreakdownEstimated: true
        )
    }
}
