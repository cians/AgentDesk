import Foundation

/// Errors shown to the user. Messages are Chinese and actionable.
public enum AgentError: LocalizedError, Sendable, Hashable {
    case notInstalled(ProviderID)
    case notSignedIn(ProviderID)
    /// Quota exhausted. The client's own message usually says when it resets.
    case usageLimit(String)
    case processExited(ProviderID, detail: String?)
    case directoryMissing(String)
    /// The client or API answered with an error.
    case requestFailed(String)
    /// The client sent something this version of AgentDesk does not understand.
    case protocolViolation(ProviderID, detail: String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let provider):
            "没有找到 \(provider.displayName)，请先安装它，或在设置中指定可执行文件路径。"
        case .notSignedIn(let provider):
            "\(provider.displayName) 尚未登录，请先在终端完成登录。"
        case .usageLimit(let message):
            message
        case .processExited(let provider, let detail):
            detail.map { "\(provider.displayName) 进程已退出：\($0)" } ?? "\(provider.displayName) 进程已退出。"
        case .directoryMissing(let path):
            "目录不存在：\(path)"
        case .requestFailed(let message):
            message
        case .protocolViolation(let provider, let detail):
            "\(provider.displayName) 返回了无法识别的内容：\(detail)"
        }
    }

    /// Wraps any error, keeping `AgentError` values intact.
    public init(_ error: any Error) {
        self = error as? AgentError ?? .requestFailed(error.localizedDescription)
    }
}
