import AgentCore
import Foundation
import ProcessKit

/// Runs third-party LLM APIs with a built-in agent loop. AgentDesk is the harness here, so this
/// provider also owns the session history.
public final class APIProvider: AgentProvider {
    public let id = ProviderID.api

    /// - Parameter directory: Holds `endpoints.json` and `sessions/`. Created on demand.
    public init(directory: URL, credentials: any CredentialStore = KeychainCredentialStore()) {}

    // MARK: Endpoints

    public func endpoints() async -> [APIEndpoint] { [] }

    /// Adds or updates an endpoint. `apiKey == nil` keeps the stored key.
    public func save(_ endpoint: APIEndpoint, apiKey: String?) async throws {}

    public func deleteEndpoint(id: String) async throws {}

    public func hasKey(for endpointID: String) async -> Bool { false }

    /// Asks the service for its model list.
    /// - Parameter apiKey: `nil` uses the stored key of `endpoint.id`.
    public func fetchModels(for endpoint: APIEndpoint, apiKey: String?) async throws -> [APIEndpoint.Model] { [] }

    /// Sends a minimal request with `modelID` and throws a user-presentable error if it fails.
    public func testConnection(_ endpoint: APIEndpoint, modelID: String, apiKey: String?) async throws {}

    public func deleteSession(id: String) async throws {}

    // MARK: AgentProvider

    public func status() async -> ProviderStatus { ProviderStatus(state: .ready) }
    public func models(refresh: Bool) async throws -> [ModelInfo] { [] }
    public func sessions() async throws -> [SessionSummary] { [] }
    public func history(of session: SessionSummary) async throws -> SessionHistory { SessionHistory(items: []) }
    public func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        throw AgentError.requestFailed("尚未实现")
    }
    public func usageLimits() async throws -> UsageLimits? { nil }
    public func shutdown() async {}
}
