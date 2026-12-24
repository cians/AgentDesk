import AgentCore
import Foundation

/// The size of a conversation's first model request, which is nearly all instructions and tool
/// definitions. Read from an undocumented log, so every failure just means "unknown".
struct ContextBaseline: Sendable, Equatable {
    var firstRequestTokens: Int
    var firstPrompt: String?

    static func read(from url: URL) -> ContextBaseline? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }

        var prompt: String?
        var pending = Data()
        var consumed = 0
        // Only the head matters; a log without a request this far in is not worth reading.
        while consumed < 4_000_000, let chunk = try? file.read(upToCount: 65_536), !chunk.isEmpty {
            consumed += chunk.count
            pending.append(chunk)
            while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let record = try? JSON(parsing: pending[pending.startIndex..<newline])
                pending = Data(pending[pending.index(after: newline)...])
                guard let record else { continue }
                switch record["type"].string {
                case "USER_INPUT":
                    prompt = prompt ?? record["content"].string?.removingPromptWrappers
                case "PLANNER_RESPONSE":
                    guard let input = record["input_tokens"].int else { return nil }
                    return ContextBaseline(
                        firstRequestTokens: input + (record["cache_read_tokens"].int ?? 0), firstPrompt: prompt
                    )
                default:
                    break
                }
            }
        }
        return nil
    }
}

extension ContextUsage {
    /// From a `usage_update`; `nil` before the first model request.
    static func antigravity(_ update: JSON, baseline: ContextBaseline?) -> ContextUsage? {
        guard let used = update["used"].int, used > 0, let size = update["size"].int else { return nil }
        return .estimating(
            usedTokens: used, windowTokens: size,
            firstRequestTokens: baseline?.firstRequestTokens, firstPrompt: baseline?.firstPrompt
        )
    }
}
