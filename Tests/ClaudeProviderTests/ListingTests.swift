import AgentCore
import Foundation
import Testing
@testable import ClaudeProvider

struct ListingTests {
    private func title(_ text: String, kind: String = "ai-title", key: String = "aiTitle") -> JSON {
        ["type": kind, key: text]
    }

    @Test func fieldsAndTitles() async throws {
        let harness = try Harness()
        try harness.store([
            Record.prompt("1", "第一个问题\n细节"),
            Record.reply("2", message: "m", second: 7),
            title("AI 起的名字"),
            title("我起的名字", kind: "custom-title", key: "customTitle"),
            title("后来的 AI 名字"),
        ], session: "custom")
        try harness.store([Record.prompt("1", "问题"), title("旧"), title("新")], session: "ai")
        try harness.store([
            Record.prompt("1", "  只有提示  \n第二行"),
            ["type": "relocated", "relocatedCwd": "/Users/me/moved"],
        ], session: "plain")

        let sessions = try await harness.provider.sessions()
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.key.id, $0) })
        #expect(byID["custom"]?.title == "我起的名字")
        #expect(byID["ai"]?.title == "新")
        #expect(byID["plain"]?.title == "只有提示")
        #expect(byID["plain"]?.directory == "/Users/me/moved")
        let custom = try #require(byID["custom"])
        #expect(custom.directory == "/Users/me/demo")
        #expect(custom.modelID == "claude-haiku-5-5")
        #expect(custom.effort == "low")
        #expect(custom.origin == "cli")
        #expect(!custom.isAutomated)
        #expect(custom.updatedAt.timeIntervalSince(custom.createdAt!) == 7)
        #expect(sessions.first?.key.id == "custom")
        // The titles written after the reply do not count.
        #expect(await harness.provider.lastChange(of: custom) == custom.updatedAt)
    }

    @Test func filtersAndFlags() async throws {
        let harness = try Harness()
        try harness.store([Record.prompt("1", "脚本任务", extra: ["entrypoint": "sdk-cli"])], session: "job")
        try harness.store([
            Record.prompt("1", "原来的问法"), Record.prompt("2", "改过的问法"),
        ], session: "rewound")
        try harness.store([Record.prompt("1", "<command-name>/clear</command-name>")], session: "cleared")
        try harness.store([
            Record.prompt("1", "<command-name>/review</command-name>"), Record.reply("2", message: "m"),
        ], session: "reviewed")
        try harness.store([Record.prompt("1", "<task-notification>x</task-notification>")], session: "untyped")
        try harness.store([Record.prompt("1", "子代理")], session: "agent-123")
        try harness.store([Record.prompt("1", "子目录")], session: "nested", project: "-Users-me-demo/sub")

        let sessions = try await harness.provider.sessions()
        #expect(Set(sessions.map(\.key.id)) == ["job", "rewound", "reviewed"])
        #expect(sessions.first { $0.key.id == "job" }?.isAutomated == true)
        #expect(sessions.first { $0.key.id == "rewound" }?.title == "改过的问法")
        #expect(sessions.first { $0.key.id == "reviewed" }?.title == "/review")
    }

    @Test func readsBeyondTheFirstChunk() async throws {
        let harness = try Harness()
        let filler: JSON = ["type": "attachment", "text": String(repeating: "x", count: 300_000)]
        try harness.store([
            filler, Record.prompt("1", "藏得很深"), Record.reply("2", message: "m"), filler,
        ], session: "large")

        let session = try #require(try await harness.provider.sessions().first)
        #expect(session.title == "藏得很深")
        #expect(session.modelID == "claude-haiku-5-5")
    }

    @Test func rereadsOnlyChangedFiles() async throws {
        let harness = try Harness()
        try harness.store([Record.prompt("1", "一")], session: "a")
        let url = try harness.store([Record.prompt("1", "二")], session: "b")
        let store = SessionStore(projectsDirectory: harness.directory)

        #expect(await store.sessions().count == 2)
        #expect(await store.sessions().count == 2)
        #expect(await store.scanCount == 2)

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((title("改名").text + "\n").utf8))
        try handle.close()
        #expect(await store.sessions().contains { $0.title == "改名" })
        #expect(await store.scanCount == 3)

        try FileManager.default.removeItem(at: url)
        #expect(await store.sessions().map(\.key.id) == ["a"])
    }

    @Test func loadsHistoryOfAListedSession() async throws {
        let harness = try Harness()
        try harness.store([Record.prompt("1", "你好"), Record.reply("2", message: "m")], session: "s")
        let session = try #require(try await harness.provider.sessions().first)
        #expect(try await harness.provider.history(of: session).items.texts == ["好的"])
    }
}
