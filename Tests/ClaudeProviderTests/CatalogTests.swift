import AgentCore
import Foundation
import Testing
@testable import ClaudeProvider

struct CatalogTests {
    private func recordedInitialization() throws -> JSON {
        let line = try #require(
            String(decoding: fixture("turn-approval-interrupt.log"), as: UTF8.self)
                .split(separator: "\n").first { $0.hasPrefix("<<") }
        )
        return try JSON(parsing: String(line.dropFirst(3)))["response"]["response"]
    }

    @Test func modelsComeFromOneShortLivedProcess() async throws {
        let harness = try Harness(initialization: recordedInitialization())
        let models = try await harness.provider.models(refresh: false)
        #expect(harness.arguments.contains("--no-session-persistence"))
        #expect(harness.transport.wasTerminated)

        #expect(models.filter(\.isDefault).map(\.id) == ["claude-opus-5-6"])
        #expect(!models.contains { $0.displayName.hasPrefix("Default") })
        #expect(Set(models.map(\.id)).count == models.count)
        let opus = try #require(models.first { $0.id == "claude-opus-5-6" })
        #expect(opus.displayName == "Opus 5.6")
        #expect(opus.efforts == ["low", "medium", "high", "xhigh", "max"])
        #expect(!opus.isLegacy)
        #expect(models.first { $0.id == "claude-opus-5-5" }?.isLegacy == true)
        #expect(models.first { $0.id == "claude-haiku-4-5-20251001" }?.efforts == [])

        let first = harness.transport
        #expect(try await harness.provider.models(refresh: false) == models)
        #expect(harness.transport === first)
        _ = try await harness.provider.models(refresh: true)
        #expect(harness.transport !== first)
    }

    @Test func usageLimitsLongestWindowFirst() async throws {
        let harness = try Harness { message, transport in
            guard message["request"]["subtype"].string == "get_usage" else { return false }
            let scope: JSON = ["model": ["display_name": "Opus"] as JSON]
            let limits: JSON = [
                ["kind": "session", "group": "session", "percent": 36, "resets_at": "2026-12-24T11:10:00+00:00"] as JSON,
                ["kind": "weekly_all", "group": "weekly", "percent": 23] as JSON,
                ["kind": "weekly_scoped", "group": "weekly", "percent": 140, "scope": scope] as JSON,
            ]
            transport.emit(Script.success(message, ["rate_limits": ["limits": limits] as JSON]))
            return true
        }
        let windows = try #require(try await harness.provider.usageLimits()?.groups.first?.windows)
        #expect(windows.map(\.title) == ["每周限额", "每周限额 · Opus", "5 小时限额"])
        #expect(windows.map(\.remainingFraction) == [0.77, 0, 0.64])
        #expect(windows.last?.resetsAt == Date(timeIntervalSince1970: 1_798_110_600))
    }

    @Test func accountKeepsOnlyThePlan() {
        let status = Data(#"{"loggedIn":true,"subscriptionType":"max","email":"me@example.com"}"#.utf8)
        #expect(Catalog.account(from: status)?.plan == "Max")
        #expect(Catalog.account(from: Data(#"{"loggedIn":false}"#.utf8))?.isSignedIn == false)
        #expect(Catalog.account(from: Data("oops".utf8)) == nil)
    }
}
