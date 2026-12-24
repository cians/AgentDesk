import AgentCore
import Foundation
import ProcessKit

/// Drives Antigravity through `agy acp` (Agent Client Protocol over stdio).
public final class AntigravityProvider: AgentProvider {
    public let id = ProviderID.antigravity

    /// - Parameter executablePath: Overrides the `agy` found in the login shell's `PATH`.
    public init(executablePath: String? = nil) {}

    public func status() async -> ProviderStatus { ProviderStatus(state: .unavailable("尚未实现")) }
    public func models(refresh: Bool) async throws -> [ModelInfo] { [] }
    public func sessions() async throws -> [SessionSummary] { [] }
    public func history(of session: SessionSummary) async throws -> SessionHistory { SessionHistory(items: []) }
    public func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        throw AgentError.requestFailed("尚未实现")
    }
    public func usageLimits() async throws -> UsageLimits? { nil }
    public func shutdown() async {}
}
