import AgentCore
import Foundation
import Testing

@testable import CodexProvider

/// Talks to the installed Codex. Read-only requests only: nothing here starts a thread or a turn.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENTDESK_LIVE"] != nil))
struct LiveCodexTests {
    @Test func readsModelsSessionsHistoryAndLimits() async throws {
        let provider = CodexProvider()
        let status = await provider.status()
        #expect(status.state == .ready)
        print("version: \(status.version ?? "?")")

        let models = try await provider.models(refresh: true)
        #expect(!models.isEmpty)
        print("models: \(models.count), legacy: \(models.filter(\.isLegacy).count)")

        let sessions = try await measure("thread/list") { try await provider.sessions() }
        print("sessions: \(sessions.count)")
        if let session = sessions.first {
            let history = try await measure("thread/read (newest)") { try await provider.history(of: session) }
            #expect(!history.items.isEmpty)
        }

        let limits = try await provider.usageLimits()
        print("limit groups: \(limits?.groups.count ?? 0)")
        await provider.shutdown()
    }

    private func measure<T>(_ label: String, _ body: () async throws -> T) async rethrows -> T {
        let clock = ContinuousClock()
        let start = clock.now
        let value = try await body()
        print("\(label): \(clock.now - start)")
        return value
    }
}
