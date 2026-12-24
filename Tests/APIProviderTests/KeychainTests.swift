import Foundation
import Testing
@testable import APIProvider

struct KeychainTests {
    @Test func storesReplacesAndRemovesAKey() throws {
        let store = KeychainCredentialStore()
        let account = "agentdesk-test-\(UUID().uuidString)"
        defer { try? store.setKey(nil, for: account) }
        #expect(try store.key(for: account) == nil)
        try store.setKey("first", for: account)
        #expect(try store.key(for: account) == "first")
        try store.setKey("second", for: account)
        #expect(try store.key(for: account) == "second")
        try store.setKey(nil, for: account)
        #expect(try store.key(for: account) == nil)
        try store.setKey(nil, for: account)
    }
}
