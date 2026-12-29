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

    /// Uses a store of its own.
    @Test func messageDuringATurnJoinsIt() async throws {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: "agentdesk-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var launcher = AgyLauncher.installed(executablePath: nil)
        let connect = launcher.connect
        launcher.connect = { try await connect($0 + ["--gemini-dir", root.path(percentEncoded: false)]) }
        let provider = AntigravityProvider(launcher: launcher, geminiDirectory: root)
        let settings = TurnSettings(modelID: "gemini-4-carbon", effort: "low", permissionMode: .ask)
        let session = try await provider.startSession(SessionConfiguration(
            directory: root.path(percentEncoded: false), settings: settings
        ))
        let events = EventCollector(session.events)
        try await session.send(
            UserInput(text: "Run exactly `sleep 5` in the shell. Then reply with one short sentence."), settings: settings
        )
        let asked = await events.first(timeout: .seconds(40)) {
            if case .approvalRequested = $0 { true } else { false }
        }
        guard case .approvalRequested(let request) = asked, case .command("sleep 5", _) = request.subject else {
            await provider.shutdown()
            Issue.record("expected to be asked about the command, not \(String(describing: asked))")
            return
        }
        await session.respond(to: request.id, with: .allow)
        try await session.steer(UserInput(text: "End your reply with the word PINEAPPLE."), id: "s")
        #expect(await events.turnResult(timeout: .seconds(60))?.status == .completed)
        #expect(await events.events.contains(.steered(id: "s")))
        #expect(await events.answers.joined().contains("PINEAPPLE"))
        #expect(await events.turnResult(2, timeout: .seconds(2)) == nil)
        await provider.shutdown()
    }

    /// Two programs take turns in one conversation, both keeping their process. Uses a store of its own.
    @Test func conversationPassesBetweenPrograms() async throws {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: "agentdesk-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var launcher = AgyLauncher.installed(executablePath: nil)
        let connect = launcher.connect
        launcher.connect = { try await connect($0 + ["--gemini-dir", root.path(percentEncoded: false)]) }
        let (here, elsewhere) = (
            AntigravityProvider(launcher: launcher, geminiDirectory: root),
            AntigravityProvider(launcher: launcher, geminiDirectory: root)
        )
        let settings = TurnSettings(modelID: "gemini-4-carbon", effort: "low")

        func say(_ text: String, with provider: AntigravityProvider, in id: String?) async throws -> (String, SessionKey) {
            let session = try await provider.startSession(SessionConfiguration(
                directory: root.path(percentEncoded: false), resuming: id, settings: settings
            ))
            let events = EventCollector(session.events)
            try await session.send(UserInput(text: text), settings: settings)
            #expect(try #require(await events.turnResult(timeout: .seconds(60))).status == .completed)
            let answer = await events.answers.joined()
            await session.close()
            return (answer, session.key)
        }

        let (_, key) = try await say("Remember APPLE. Reply only: ok", with: here, in: nil)
        let summary = SessionSummary(key: key, title: "live", directory: root.path(percentEncoded: false), updatedAt: .now)
        _ = try await here.history(of: summary)
        let before = try #require(await here.lastChange(of: summary))
        _ = try await say("Remember BANANA too. Reply only: ok", with: elsewhere, in: key.id)
        #expect(try #require(await here.lastChange(of: summary)) > before)
        let prompts = try await here.history(of: summary).items.compactMap {
            if case .user(let message) = $0.content { message.text } else { nil }
        }
        #expect(prompts.count == 2)
        let (answer, _) = try await say("List all words to remember, nothing else.", with: here, in: key.id)
        #expect(answer.contains("APPLE") && answer.contains("BANANA"))
        await here.shutdown()
        await elsewhere.shutdown()
    }
}
