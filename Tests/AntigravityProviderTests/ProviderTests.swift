import AgentCore
import Foundation
import TestSupport
import Testing

@testable import AntigravityProvider

private let listing = """
    gemini-4-neon-high\tGemini Neon (High)
    gemini-4-neon-xhigh\tGemini Neon (XHigh)
    gemini-4-neon-low\tGemini Neon (Low)
    gemini-pro-orchestrator\tOrchestrator (Carbon)
    claude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)

    """

private let usageReport = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[
        {"window":"5h","remaining_fraction":0.78,"reset_time":"2026-12-24T11:40:21Z"},
        {"window":"weekly","remaining_fraction":0.36,"reset_time":"2026-12-30T03:12:28Z"}]},
      {"name":"Claude and GPT models","buckets":[{"window":"weekly","remaining_fraction":1}]}]}}}
    """

private func commands(_ models: CommandResult) -> @Sendable ([String]) async throws -> CommandResult {
    { arguments in
        switch arguments.first {
        case "--version": CommandResult(exitCode: 0, output: "1.6.4\n")
        case "models": models
        default: CommandResult(exitCode: 0, output: usageReport)
        }
    }
}

@Suite struct ProviderTests {
    @Test func modelsMergeEffortVariants() async throws {
        let gemini = try GeminiDirectory()
        let provider = FakeAgy(commands: commands(CommandResult(exitCode: 0, output: listing)))
            .provider(gemini)

        let models = try await provider.models(refresh: false)

        #expect(models.map(\.id) == ["gemini-4-neon", "gemini-pro-orchestrator", "claude-sonnet-5-5"])
        #expect(models.map(\.displayName) == ["Gemini Neon", "Orchestrator (Carbon)", "Claude Sonnet 5.5"])
        #expect(models.map(\.efforts) == [["low", "high", "xhigh"], [], ["medium"]])
        #expect(models.map(\.defaultEffort) == ["high", nil, "medium"])
        #expect(models.map(\.isDefault) == [true, false, false])
        #expect(models.map(\.family) == [.gemini, .gemini, .claude])
    }

    @Test func statusFollowsTheModelList() async throws {
        let gemini = try GeminiDirectory()
        let signedIn = FakeAgy(commands: commands(CommandResult(exitCode: 0, output: listing)))
        let ready = await signedIn.provider(gemini).status()
        #expect(ready.state == .ready)
        #expect(ready.version == "1.6.4")
        #expect(ready.executablePath == "/usr/local/bin/agy")
        // Creating a session would leave a conversation behind.
        #expect(signedIn.starts.isEmpty)

        let signedOut = FakeAgy(commands: commands(CommandResult(exitCode: 1, output: "")))
        #expect(await signedOut.provider(gemini).status().state == .notSignedIn)
        await #expect(throws: AgentError.notSignedIn(.antigravity)) {
            _ = try await signedOut.provider(gemini).models(refresh: true)
        }
    }

    @Test func usageListsWeeklyFirst() async throws {
        let gemini = try GeminiDirectory()
        let provider = FakeAgy(commands: commands(CommandResult(exitCode: 0, output: listing)))
            .provider(gemini)

        let limits = try #require(try await provider.usageLimits())

        #expect(limits.groups.map(\.title) == ["Gemini Models", "Claude and GPT models"])
        #expect(limits.groups[0].windows.map(\.title) == ["每周限额", "5 小时限额"])
        #expect(limits.groups[0].windows.map(\.remainingFraction) == [0.36, 0.78])
        #expect(limits.groups[0].windows[0].resetsAt == Date(timeIntervalSince1970: 1_798_600_348))
        #expect(limits.groups[1].windows.map(\.resetsAt) == [nil])
    }
}
