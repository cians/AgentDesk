import AgentCore
import Foundation

/// Reads the `result` message that ends a turn.
enum TurnOutcome {
    static func result(from message: JSON, wasInterrupted: Bool) -> TurnResult {
        let subtype = message["subtype"].string
        let duration = message["duration_ms"].int
        let didFail = message["is_error"].bool == true || subtype != "success"
        if !didFail { return TurnResult(status: .completed, durationMs: duration) }
        if wasInterrupted { return TurnResult(status: .interrupted, durationMs: duration) }
        return TurnResult(status: .failed, error: error(from: message), durationMs: duration)
    }

    private static func error(from message: JSON) -> AgentError {
        let errors = (message["errors"].array ?? []).compactMap(\.string)
            // Internal diagnostics that mean nothing to the user.
            .filter { !$0.hasPrefix("[ede_diagnostic]") }
        let text = message["result"].string.flatMap { $0.isEmpty ? nil : $0 } ?? errors.joined(separator: "\n")
        let lowercased = text.lowercased()
        let status = message["api_error_status"].int

        if status == 429 || lowercased.contains("hit your limit") || lowercased.contains("usage limit") {
            return .usageLimit(text.isEmpty ? "Claude 用量已达上限。" : text)
        }
        if status == 401 || lowercased.contains("/login") || lowercased.contains("authentication_error") {
            return .notSignedIn(.claude)
        }
        if !text.isEmpty { return .requestFailed(text) }
        return switch message["subtype"].string {
        case "error_max_turns": .requestFailed("已达到单轮步数上限。")
        case "error_max_budget_usd": .requestFailed("已达到费用上限。")
        default: .requestFailed("Claude Code 执行出错。")
        }
    }
}
