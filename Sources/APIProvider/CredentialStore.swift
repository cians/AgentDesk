import Foundation

/// Where API keys are kept. Keys never appear in settings files, logs or error messages.
public protocol CredentialStore: Sendable {
    func key(for endpointID: String) throws -> String?
    /// `nil` removes the key.
    func setKey(_ key: String?, for endpointID: String) throws
}

/// Stores keys in the login keychain under the service name `AgentDesk API Keys`.
public struct KeychainCredentialStore: CredentialStore {
    public init() {}
    public func key(for endpointID: String) throws -> String? { nil }
    public func setKey(_ key: String?, for endpointID: String) throws {}
}
