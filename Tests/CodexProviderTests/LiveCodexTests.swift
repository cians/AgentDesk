import AgentCore
import Foundation
import Testing

@testable import CodexProvider

/// Talks to the installed Codex. Read-only requests only: nothing here starts a thread or a turn.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENTDESK_LIVE"] != nil), .serialized)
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

    /// Robustness and timing over every stored thread. Prints counts and error kinds only.
    @Test func readsEveryHistory() async throws {
        let provider = CodexProvider()
        let sessions = try await provider.sessions()
        let clock = ContinuousClock()
        var durations: [Duration] = []
        var failures: [String: Int] = [:]
        var items = 0
        var empty = 0
        var withUsage = 0
        var duplicated = 0
        for session in sessions {
            let start = clock.now
            do {
                let history = try await provider.history(of: session)
                items += history.items.count
                if history.items.isEmpty { empty += 1 }
                if history.contextUsage != nil { withUsage += 1 }
                if Set(history.items.map(\.id)).count != history.items.count { duplicated += 1 }
            } catch {
                // The case name alone: messages may quote paths or content.
                let kind = String(describing: AgentError(error)).prefix { $0 != "(" }
                failures[String(kind), default: 0] += 1
            }
            durations.append(clock.now - start)
        }
        durations.sort()
        print("histories: \(sessions.count), items: \(items), empty: \(empty), with context usage: \(withUsage)")
        print("duplicate item IDs in: \(duplicated), failures: \(failures)")
        if !durations.isEmpty {
            let total = durations.reduce(.zero, +)
            print("history total: \(total), median: \(durations[durations.count / 2]), max: \(durations.last!)")
        }
        #expect(failures.isEmpty)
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
