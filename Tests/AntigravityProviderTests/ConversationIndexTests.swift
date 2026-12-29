import AgentCore
import Foundation
import Testing

@testable import AntigravityProvider

@Suite struct ConversationIndexTests {
    @Test(arguments: [false, true])
    func listsTopLevelConversations(older: Bool) async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli, older: older)
        try gemini.addSummary(
            "titled", to: .cli, title: "Fix the parser", modified: "2026-12-24 03:59:14.077929+00:00",
            workspace: #"["file:///Users/me/my%20project/","file:///Users/me/other"]"#
        )
        try gemini.addSummary(
            "previewed", to: .cli, preview: "<USER_REQUEST>\nSecond line wins\nmore</USER_REQUEST>",
            modified: "2026-12-23 00:00:00+00:00", workspace: ""
        )
        try gemini.addSummary(
            "untitled", to: .cli, preview: "", modified: "0001-01-01 00:00:00+00:00", workspace: "[]"
        )
        try gemini.addSummary("empty", to: .cli, steps: 0)
        try gemini.addSummary("killed", to: .cli, killed: 1)
        try gemini.addSummary("child", to: .cli, parent: "titled")
        if !older {
            try gemini.addSummary("nested", to: .cli, extra: ("non_top_level", "1"))
        }

        let sessions = try await ConversationIndex(gemini: gemini.url).sessions()

        #expect(sessions.map(\.key.id) == ["titled", "previewed", "untitled"])
        #expect(sessions.map(\.title) == ["Fix the parser", "Second line wins", "未命名会话"])
        #expect(sessions.map(\.directory) == ["/Users/me/my project", nil, nil])
        #expect(sessions.map(\.origin) == ["agy", "agy", "agy"])
        #expect(!sessions.contains { $0.isAutomated })
        #expect(abs(sessions[0].updatedAt.timeIntervalSince1970 - 1_798_084_754.078) < 0.01)
        #expect(sessions[2].updatedAt == .distantPast)
    }

    @Test func recognisesProjectsOfTheClient() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .desktop)
        for (id, project) in [
            ("own", "11111111-2222-4333-8444-555555555555"), ("cli", "default-cli-project"),
            ("outside", "outside-of-project"), ("none", ""),
        ] {
            try gemini.addSummary(id, to: .desktop, extra: ("project_id", "'\(project)'"))
        }
        let sessions = try await ConversationIndex(gemini: gemini.url).sessions()
        #expect(sessions.count == 4)
        #expect(sessions.filter(\.isInOwnProject).map(\.key.id) == ["own"])
    }

    @Test func mergesBothStores() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli, older: true)
        try gemini.createSummaries(store: .desktop)
        try gemini.addSummary("shared", to: .cli, title: "stale", modified: "2026-12-01 00:00:00+00:00")
        try gemini.addSummary(
            "shared", to: .desktop, title: "current", modified: "2026-12-02 00:00:00+00:00", owner: "antigravity-cli"
        )
        try gemini.addSummary("desktop", to: .desktop, modified: "2026-12-03 00:00:00+00:00")
        // Only the other database knows that this one belongs to a sub-agent.
        try gemini.addSummary("child", to: .cli)
        try gemini.addSummary("child", to: .desktop, owner: "antigravity-cli", parent: "shared")
        // No recorded owner: the conversation file decides.
        try gemini.addSummary("filed", to: .cli, modified: "2026-11-01 00:00:00+00:00", owner: "")
        try gemini.write("", to: AntigravityStore.desktop.conversationFile("filed", in: gemini.url))
        let index = ConversationIndex(gemini: gemini.url)

        let sessions = try await index.sessions()

        #expect(sessions.map(\.key.id) == ["desktop", "shared", "filed"])
        #expect(sessions.map(\.title) == ["hello", "current", "hello"])
        #expect(sessions.map(\.origin) == ["Antigravity", "agy", "Antigravity"])
        #expect(index.store(of: "desktop") == .desktop)
        #expect(index.store(of: "shared") == .cli)
        #expect(index.store(of: "filed") == .desktop)
        #expect(index.store(of: "unknown") == .cli)
    }

    @Test func keepsOnlyTheNewestAutomatedRuns() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        let locations = ["/private/var/folders/xy/T/run", "/var/folders/xy/T/run", "/tmp/run", "/private/tmp"]
        for number in 0..<(ConversationIndex.automatedLimit + 30) {
            try gemini.addSummary(
                "run-\(number)", to: .cli,
                modified: String(format: "2026-12-20 %02d:%02d:00+00:00", number / 60, number % 60),
                workspace: #"["file://\#(locations[number % locations.count])"]"#
            )
        }
        try gemini.addSummary("manual", to: .cli, modified: "2020-01-01 00:00:00+00:00")

        let sessions = try await ConversationIndex(gemini: gemini.url).sessions()

        #expect(sessions.count == ConversationIndex.automatedLimit + 1)
        #expect(sessions.filter(\.isAutomated).count == ConversationIndex.automatedLimit)
        #expect(sessions.first?.key.id == "run-229")
        #expect(sessions.last?.key.id == "manual")
    }

    @Test func readsADatabaseItsClientHasClosed() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .desktop)
        try gemini.addSummary("a", to: .desktop)
        let database = AntigravityStore.desktop.summariesDatabase(in: gemini.url).path(percentEncoded: false)
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: database + suffix) {
            try FileManager.default.removeItem(atPath: database + suffix)
        }

        let sessions = try await ConversationIndex(gemini: gemini.url).sessions()

        #expect(sessions.map(\.key.id) == ["a"])
        #expect(!FileManager.default.fileExists(atPath: database + "-wal"))
    }

    @Test func toleratesMissingFilesAndColumns() async throws {
        let gemini = try GeminiDirectory()
        let none = try await ConversationIndex(gemini: gemini.url).sessions()
        #expect(none.isEmpty)

        try gemini.execute(
            "CREATE TABLE conversation_summaries (conversation_id TEXT); INSERT INTO conversation_summaries VALUES ('a')",
            store: .desktop
        )
        let sessions = try await ConversationIndex(gemini: gemini.url).sessions()
        #expect(sessions.map(\.title) == ["未命名会话"])
        #expect(sessions.map(\.origin) == ["Antigravity"])
    }

    @Test func reportsAnUnreadableDatabase() async throws {
        let gemini = try GeminiDirectory()
        try gemini.write("not a database, not even close", to: AntigravityStore.cli.summariesDatabase(in: gemini.url))
        await #expect(throws: (any Error).self) {
            _ = try await ConversationIndex(gemini: gemini.url).sessions()
        }
    }
}
