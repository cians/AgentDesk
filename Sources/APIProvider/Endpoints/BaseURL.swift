import AgentCore
import Foundation

enum BaseURL {
    static let invalid = AgentError.requestFailed("Base URL 无效。请填写以 https:// 开头的地址，例如 https://api.example.com/v1。")

    /// Trims the address down to what request paths are appended to.
    static func normalize(_ raw: String) throws -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func dropTrailingSlashes() {
            while text.hasSuffix("/") { text.removeLast() }
        }
        dropTrailingSlashes()
        for suffix in ["/chat/completions", "/responses", "/messages"] where text.lowercased().hasSuffix(suffix) {
            text.removeLast(suffix.count)
            dropTrailingSlashes()
            break
        }

        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty
        else { throw invalid }
        // The address is stored in a plain file, so it must not carry a password.
        guard components.user == nil, components.password == nil else {
            throw AgentError.requestFailed("Base URL 不能包含用户名或密码，请把密钥填在密钥栏。")
        }
        guard components.query == nil, components.fragment == nil else {
            throw AgentError.requestFailed("Base URL 不能包含 ? 或 # 之后的部分。")
        }
        guard scheme == "https" || isLocal(host) else {
            throw AgentError.requestFailed("为了保护密钥，http:// 只能用于本机或局域网地址，请改用 https://。")
        }
        return text
    }

    /// Loopback, link-local and private addresses, plus names that only resolve locally.
    static func isLocal(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        if name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local") { return true }
        if name.contains(":") {
            var address = in6_addr()
            let bare = String(name.prefix { $0 != "%" })
            guard inet_pton(AF_INET6, bare, &address) == 1 else { return false }
            return withUnsafeBytes(of: address) { bytes in
                let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
                let isUniqueLocal = bytes[0] & 0xFE == 0xFC
                let isLinkLocal = bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80
                return isLoopback || isUniqueLocal || isLinkLocal
            }
        }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        // Leading zeros are read as octal by some resolvers.
        let octets = parts.compactMap { part in
            part.count > 1 && part.first == "0" ? nil : UInt8(part)
        }
        guard parts.count == 4, octets.count == 4 else { return false }
        return switch (octets[0], octets[1]) {
        case (127, _), (10, _), (192, 168), (169, 254), (172, 16...31): true
        default: false
        }
    }
}
