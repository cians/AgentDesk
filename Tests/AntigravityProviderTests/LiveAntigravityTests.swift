import AgentCore
import Foundation
import TestSupport
import Testing

@testable import AntigravityProvider

/// Runs against the installed `agy` and the user's account. The turn consumes quota and leaves a
/// conversation behind.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENTDESK_LIVE"] != nil), .serialized)
struct LiveAntigravityTests {
    private let provider = AntigravityProvider()

    @Test func modelsSessionsAndUsage() async throws {
        let status = await provider.status()
        #expect(status.state == .ready)

        let models = try await provider.models(refresh: true)
        #expect(models.contains { $0.id == "gemini-4-carbon" && $0.efforts.contains("low") })

        let start = ContinuousClock.now
        let sessions = try await provider.sessions()
        print("sessions: \(sessions.count) (\(sessions.filter(\.isAutomated).count) automated)"
            + " in \(ContinuousClock.now - start)")
        #expect(sessions.filter(\.isAutomated).count <= ConversationIndex.automatedLimit)

        let limits = try #require(try await provider.usageLimits())
        #expect(!limits.groups.isEmpty)
    }

    @Test func oneTinyTurn() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "agentdesk-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = TurnSettings(modelID: "gemini-4-carbon", effort: "low")

        let session = try await provider.startSession(SessionConfiguration(
            directory: directory.path(percentEncoded: false), settings: settings
        ))
        print("live conversation: \(session.key.id)")
        let events = EventCollector(session.events)
        try await session.send(UserInput(text: "Reply with the single word: ready. No tools."), settings: settings)
        let result = try #require(await events.turnResult(timeout: .seconds(120)))
        #expect(result.status == .completed)
        #expect(await events.answers.joined().lowercased().contains("ready"))
        #expect(await session.contextUsage()?.isBreakdownEstimated == true)
        await session.close()

        let summary = SessionSummary(
            key: session.key, title: "live", directory: directory.path(percentEncoded: false), updatedAt: .now
        )
        let history = try await provider.history(of: summary)
        #expect(history.items.contains { if case .assistant = $0.content { true } else { false } })
        #expect(history.contextUsage != nil)

        // `agy` reports the context size of a resumed session only with its next model request.
        let resumed = try await provider.startSession(SessionConfiguration(
            directory: directory.path(percentEncoded: false), resuming: session.key.id, settings: settings
        ))
        #expect(resumed.key == session.key)
        await resumed.close()
        await provider.shutdown()
    }
}
