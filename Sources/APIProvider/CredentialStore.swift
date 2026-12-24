import AgentCore
import Foundation
import Security

/// Where API keys are kept. Keys never appear in settings files, logs or error messages.
public protocol CredentialStore: Sendable {
    func key(for endpointID: String) throws -> String?
    /// `nil` removes the key.
    func setKey(_ key: String?, for endpointID: String) throws
}

/// Stores keys in the login keychain under the service name `AgentDesk API Keys`.
///
/// Items are not synchronisable, so they stay on this Mac. The accessibility class is only enforced
/// by the data protection keychain, which needs an entitlement that unsigned builds lack.
public struct KeychainCredentialStore: CredentialStore {
    public init() {}

    public func key(for endpointID: String) throws -> String? {
        var query = query(for: endpointID)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return (result as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    public func setKey(_ key: String?, for endpointID: String) throws {
        let query = query(for: endpointID)
        guard let key else {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let attributes: [CFString: Any] = [
            kSecValueData: Data(key.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    private func query(for endpointID: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "AgentDesk API Keys",
            kSecAttrAccount: endpointID,
        ]
    }

    private func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "未知错误"
        throw AgentError.requestFailed("无法访问钥匙串（\(status)）：\(detail)")
    }
}
