import AgentCore
import Foundation
import ProcessKit

extension AgentError {
    /// Translates a JSON-RPC failure of `agy acp`.
    static func antigravity(_ error: RPCError, exitDetail: String? = nil) -> AgentError {
        // ProcessKit's own errors share their codes with ACP's, so compare whole values first.
        if error == .connectionClosed { return .processExited(.antigravity, detail: exitDetail) }
        if error == .timedOut { return .requestFailed("Antigravity 响应超时。") }

        let text = "\(error.message) \(error.data.displayText)".lowercased()
        // "Capacity exhausted" means the service is busy, not that the user's quota is gone.
        let quota = ["quota", "resource_exhausted", "resource exhausted", "rate limit", "usage limit"]
        if !text.contains("capacity"), quota.contains(where: text.contains) || text.contains(/\b429\b/) {
            return .usageLimit("Antigravity 配额已用完：\(error.message)")
        }
        let authentication = ["authentication required", "unauthenticated", "not logged in", "not signed in"]
        if error.code == -32_000 || authentication.contains(where: text.contains) {
            return .notSignedIn(.antigravity)
        }
        if error.code == -32_002 { return .requestFailed("Antigravity 中找不到这个会话。") }
        return .requestFailed("Antigravity 返回错误：\(error.message)")
    }
}
