import AgentCore
import Foundation
import TestSupport
import Testing
@testable import ClaudeProvider

/// Talks to the installed CLI and spends a little of the user's quota.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENTDESK_LIVE"] != nil), .serialized)
struct LiveClaudeTests {
    @Test func statusModelsAndQuota() async throws {
        let provider = ClaudeProvider()
        let status = await provider.status()
        #expect(status.state == .ready)
        #expect(status.accountLabel?.contains("@") != true)
        let models = try await provider.models(refresh: false)
        #expect(models.contains { $0.id.contains("haiku") })
        #expect(try await provider.usageLimits()?.groups.first?.windows.isEmpty == false)
    }

    @Test func oneTinyTurnAndItsHistory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "agentdesk-live-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let provider = ClaudeProvider()
        let haiku = try #require(try await provider.models(refresh: false).first { $0.id.contains("haiku") })
        let settings = TurnSettings(modelID: haiku.id, effort: "low", permissionMode: .ask)
        let session = try await provider.startSession(
            SessionConfiguration(directory: directory.path, settings: settings)
        )
        let events = EventCollector(session.events)
        try await session.send(UserInput(text: "Reply with the single word: ok"), settings: settings)
        let result = await events.turnResult(timeout: .seconds(90))
        #expect(result?.status == .completed)
        #expect(await events.transcript.texts.isEmpty == false)
        let usage = await session.contextUsage()
        #expect((usage?.usedTokens ?? 0) > 0)
        #expect(usage?.segments.isEmpty == false)
        let live = await events.transcript.replyIDs
        await provider.shutdown()

        let summary = try #require(try await provider.sessions().first { $0.key == session.key })
        #expect(summary.origin == "agentdesk")
        #expect(try await provider.history(of: summary).items.replyIDs == live)
    }
}
