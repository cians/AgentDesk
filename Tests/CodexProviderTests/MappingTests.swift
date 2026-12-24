import AgentCore
import Foundation
import Testing

@testable import CodexProvider

/// A synthetic rollout file in the temporary directory.
struct Rollout {
    let path: String

    init(_ lines: [JSON]) throws {
        path = FileManager.default.temporaryDirectory.appending(path: "rollout-\(UUID().uuidString).jsonl").path
        try Data(lines.map { $0.text + "\n" }.joined().utf8).write(to: URL(filePath: path))
    }

    func delete() {
        try? FileManager.default.removeItem(atPath: path)
    }

    static func tokenCount(used: Int, input: Int? = nil, window: Int = 100_000) -> JSON {
        let usage: JSON = ["total_tokens": used, "input_tokens": input ?? used]
        let info: JSON = ["last_token_usage": usage, "model_context_window": window]
        return ["type": "event_msg", "payload": ["type": "token_count", "info": info] as JSON]
    }

    static func filler(_ size: Int) -> JSON {
        ["type": "response_item", "payload": ["text": String(repeating: "x", count: size)] as JSON]
    }
}

@Suite struct RolloutTests {
    @Test func findsTheFirstAndLastCountBeyondTheFirstChunk() throws {
        let empty: JSON = ["type": "event_msg", "payload": ["type": "token_count", "info": JSON.null] as JSON]
        // Quoting the marker inside a message must not fool the reader.
        let decoy: JSON = ["type": "response_item", "payload": ["type": "token_count"] as JSON]
        let rollout = try Rollout([
            Rollout.filler(5_000), empty, Rollout.tokenCount(used: 100, input: 90),
            Rollout.filler(5_000), Rollout.tokenCount(used: 200), Rollout.filler(5_000),
            Rollout.tokenCount(used: 300, window: 200_000), decoy, Rollout.filler(5_000),
        ])
        defer { rollout.delete() }

        let counts = try #require(RolloutReader.tokenCounts(atPath: rollout.path, chunk: 64))
        #expect(counts.first == .init(usedTokens: 100, inputTokens: 90, windowTokens: 100_000))
        #expect(counts.last == .init(usedTokens: 300, inputTokens: 300, windowTokens: 200_000))
        #expect(RolloutReader.tokenCounts(atPath: rollout.path, chunk: 64, limit: 256) == nil)
    }

    @Test func reportsNothingWithoutCounts() throws {
        let rollout = try Rollout([Rollout.filler(10)])
        defer { rollout.delete() }
        #expect(RolloutReader.tokenCounts(atPath: rollout.path) == nil)
        #expect(RolloutReader.tokenCounts(atPath: rollout.path + ".missing") == nil)
    }
}

@Suite struct MappingTests {
    private func tool(_ json: JSON) throws -> ToolCall {
        let item = try #require(CodexItemMapper.item(from: json, isStreaming: false))
        guard case .tool(let call) = item.content else { throw AgentError.requestFailed("not a tool") }
        return call
    }

    @Test(arguments: [
        ("/bin/zsh -lc ls", "ls"),
        ("/bin/zsh -lc 'cat a.txt | head'", "cat a.txt | head"),
        (#"/bin/zsh -lc "echo \"hi\" \$HOME \d""#, #"echo "hi" $HOME \d"#),
        (#"/bin/bash -lc 'it'\''s'"#, "it's"),
        ("zsh -c 'a\nb'", "a\nb"),
        ("/bin/zsh -lc a b", "a b"),
        ("git status", "git status"),
    ])
    func unwrapsShellCommands(command: String, expected: String) {
        #expect(CodexItemMapper.unwrappedCommand(command) == expected)
    }

    @Test func mapsCommandsByWhatTheyDo() throws {
        let read = try tool([
            "type": "commandExecution", "id": "1", "command": "/bin/zsh -lc 'cat a && ls'", "status": "failed",
            "aggregatedOutput": "boom", "exitCode": 1, "durationMs": 5,
            "commandActions": [
                ["type": "read", "command": "cat a"] as JSON, ["type": "listFiles", "command": "ls"] as JSON,
            ],
        ])
        #expect(read.kind == .read)
        #expect(read.title == "cat a && ls")
        #expect(read.status == .failed)
        #expect(read.output == "boom")
        #expect(read.exitCode == 1)

        let search = try tool([
            "type": "commandExecution", "id": "2", "command": "rg x",
            "commandActions": [["type": "search", "command": "rg x"] as JSON],
        ])
        #expect(search.kind == .search)
        #expect(search.input == nil)
        #expect(try tool(["type": "commandExecution", "id": "3"]).kind == .command)
    }

    @Test func mapsFileChanges() throws {
        let call = try tool(["type": "fileChange", "id": "1", "status": "declined", "changes": [
            ["path": "/a", "kind": ["type": "add"] as JSON, "diff": "one\ntwo\n"] as JSON,
            ["path": "/b", "kind": ["type": "delete"] as JSON, "diff": "gone\n"] as JSON,
            [
                "path": "/c", "kind": ["type": "update", "move_path": "/d"] as JSON,
                "diff": "@@ -1 +1 @@\n-x\n+y\n",
            ] as JSON,
        ]])
        #expect(call.title == "3 个文件")
        #expect(call.status == .declined)
        #expect(call.fileChanges.map(\.kind) == [.add, .delete, .update])
        #expect(call.fileChanges.map(\.path) == ["/a", "/b", "/d"])
        #expect(call.fileChanges.map(\.additions) == [2, 0, 1])
        #expect(call.fileChanges.map(\.deletions) == [0, 1, 1])
    }

    @Test func mapsEveryOtherItemType() throws {
        let mcp = try tool([
            "type": "mcpToolCall", "id": "1", "server": "docs", "tool": "find", "status": "completed",
            "arguments": ["q": "x"] as JSON,
            "result": ["content": [["type": "text", "text": "found"] as JSON]] as JSON,
        ])
        #expect((mcp.kind, mcp.title, mcp.output) == (.mcp, "docs · find", "found"))
        let failed = try tool([
            "type": "mcpToolCall", "id": "1", "server": "docs", "tool": "find", "status": "failed",
            "error": ["message": "offline"] as JSON,
        ])
        #expect((failed.status, failed.output) == (.failed, "offline"))

        let web = try tool(["type": "webSearch", "id": "2", "query": "", "action": ["query": "swift"] as JSON])
        #expect((web.kind, web.title, web.status) == (.web, "swift", .completed))
        #expect(try tool(["type": "imageView", "id": "3", "path": "/i.png"]).kind == .read)

        let image = try tool([
            "type": "imageGeneration", "id": "4", "status": "completed", "result": "aGVsbG8=",
            "savedPath": "/out.png", "failure": JSON.null,
        ])
        #expect((image.kind, image.output) == (.other, "/out.png"))

        let collab = try tool([
            "type": "collabAgentToolCall", "id": "5", "tool": "spawnAgent", "status": "interrupted",
            "prompt": "Check the tests",
        ])
        #expect((collab.kind, collab.title, collab.status) == (.agent, "Check the tests", .cancelled))
        let activity = try tool(["type": "subAgentActivity", "id": "6", "kind": "completed", "agentPath": "a/b"])
        #expect((activity.kind, activity.title) == (.agent, "a/b"))

        let dynamic = try tool([
            "type": "dynamicToolCall", "id": "7", "namespace": "app", "tool": "open", "status": "completed",
            "success": false, "contentItems": [["type": "inputText", "text": "no"] as JSON],
        ])
        #expect((dynamic.kind, dynamic.title, dynamic.status) == (.other, "app · open", .failed))
        let function = try tool(["type": "functionCallOutput", "id": "8", "name": "exec", "output": "done"])
        #expect((function.kind, function.output) == (.other, "done"))

        let compaction = CodexItemMapper.item(from: ["type": "contextCompaction", "id": "9"], isStreaming: false)
        #expect(compaction?.content == .notice(Notice(level: .info, text: "上下文已压缩")))
        let plan = CodexItemMapper.item(from: ["type": "plan", "id": "10", "text": "1. Go"], isStreaming: false)
        #expect(plan?.content == .assistant(AssistantMessage(text: "1. Go")))
        let reasoning = CodexItemMapper.item(
            from: ["type": "reasoning", "id": "11", "summary": [String](), "content": ["a", "b"]],
            isStreaming: false
        )
        #expect(reasoning?.content == .reasoning(Reasoning(text: "a\n\nb")))
    }

    @Test func skipsWhatItDoesNotKnow() {
        for json: JSON in [
            ["type": "hookPrompt", "id": "1"], ["type": "somethingNew", "id": "2"], ["type": "agentMessage"],
            ["type": "reasoning", "id": "3"], ["type": "userMessage", "id": "4"], [:], .null,
        ] {
            #expect(CodexItemMapper.item(from: json, isStreaming: false) == nil)
        }
    }

    @Test(arguments: [
        ("fix <b>this</b>", "fix <b>this</b>"),
        ("<system-reminder>\na\n</system-reminder>\n<task-notification>b</task-notification>\n\nGo on", "Go on"),
        ("# Context from my IDE setup:\n\n## Open tabs:\n- a\n\n## My request for Codex:\nRename it", "Rename it"),
        ("<in-app-browser-context source=\"x\">\ntab\n</in-app-browser-context>\n\n## My request:\nClick", "Click"),
        ("<pasted_content>log</pasted_content> why?", "<pasted_content>log</pasted_content> why?"),
        ("# Notes\n## My request\nkeep me", "# Notes\n## My request\nkeep me"),
        ("<environment_context>\n</environment_context>", nil),
    ] as [(String, String?)])
    func keepsOnlyWhatTheUserTyped(text: String, typed: String?) {
        #expect(CodexItemMapper.typedText(text) == typed)
    }

    @Test func keepsFilesMentionedByTheFrontEnd() throws {
        let text = "# Files mentioned by the user:\n\n## a.pdf: /tmp/a.pdf\n\n## b.png: /tmp/b.png\n\n"
            + "## My request for Codex:\nSummarise"
        let item = try #require(CodexItemMapper.userMessage(from: [
            "type": "userMessage", "id": "u", "content": [["type": "text", "text": text] as JSON],
        ]))
        guard case .user(let message) = item.content else {
            Issue.record("expected a user message")
            return
        }
        #expect(message.text == "Summarise")
        #expect(message.attachments.map(\.path) == ["/tmp/a.pdf"])
        #expect(message.attachments.map(\.kind) == [.file])
    }

    @Test func mapsHistory() throws {
        let user: JSON = ["type": "userMessage", "id": "u1", "content": [
            ["type": "text", "text": "<environment_context>\n  <cwd>/tmp</cwd>\n</environment_context>"] as JSON,
            ["type": "text", "text": "fix <b>this</b>"] as JSON,
            ["type": "localImage", "path": "/tmp/shot.png"] as JSON,
            ["type": "image", "url": "data:image/png;base64,AA=="] as JSON,
        ]]
        let turns: [JSON] = [
            [
                "id": "t1", "status": "completed", "durationMs": 1200, "startedAt": 100, "completedAt": 101,
                "items": [user, ["type": "agentMessage", "id": "a1", "text": "done"] as JSON],
            ],
            [
                "id": "t2", "status": "failed", "error": ["message": "quota", "codexErrorInfo": "other"] as JSON,
                "items": [["type": "commandExecution", "id": "c1", "status": "inProgress"] as JSON],
            ],
            ["id": "t3", "status": "inProgress", "items": [["type": "agentMessage", "id": "a2", "text": "…"] as JSON]],
        ]
        let items = CodexItemMapper.history(turns: turns)
        #expect(items.map(\.id) == ["u1", "a1", "end:t1", "c1", "error:t2", "end:t2", "a2"])
        #expect(items[0].content == .user(UserMessage(text: "fix <b>this</b>", attachments: [
            Attachment(id: "u1:2", kind: .image, name: "shot.png", path: "/tmp/shot.png"),
            Attachment(id: "u1:3", kind: .image, name: "图片", dataURL: "data:image/png;base64,AA=="),
        ])))
        #expect(items[0].timestamp == Date(timeIntervalSince1970: 100))
        #expect(items.turnEnds == [
            TurnSummary(status: .completed, durationMs: 1200), TurnSummary(status: .failed),
        ])
        #expect(items.tools.map(\.status) == [.failed])
        #expect(items.notices == [Notice(level: .error, text: "quota")])
    }

    @Test func readsHistoryWithItsContextUsage() async throws {
        let rollout = try Rollout([Rollout.tokenCount(used: 900, input: 800), Rollout.tokenCount(used: 2_000)])
        defer { rollout.delete() }
        let thread: JSON = ["id": "x", "path": rollout.path, "turns": [[
            "id": "t", "status": "completed",
            "items": [["type": "userMessage", "id": "u", "content": [["type": "text", "text": "abcdefgh"] as JSON]] as JSON],
        ] as JSON]]
        let fake = FakeCodex(["thread/read": { _ in ["thread": thread] }])
        let provider = fake.provider()

        let summary = SessionSummary(key: SessionKey(.codex, "x"), title: "x", updatedAt: .now)
        let history = try await provider.history(of: summary)
        #expect(history.items.count == 2)
        #expect(history.contextUsage?.usedTokens == 2_000)
        #expect(history.contextUsage?.tokens(of: .instructions) == 798)
        #expect(fake.sent("thread/read") == [["threadId": "x", "includeTurns": true]])
        await provider.shutdown()
    }

    @Test func listsSessionsAcrossPages() async throws {
        let fake = FakeCodex(["thread/list": { params in
            if params["cursor"].isNull {
                return ["nextCursor": "2", "data": [
                    ["id": "a", "name": "Named", "cwd": "/w", "updatedAt": 10, "originator": "Codex Desktop"] as JSON,
                    ["id": "sub", "parentThreadId": "a", "updatedAt": 11] as JSON,
                    ["id": "tmp", "ephemeral": true, "updatedAt": 12] as JSON,
                ]]
            }
            return ["nextCursor": JSON.null, "data": [
                ["id": "b", "preview": "\n  Fix it \nnow", "updatedAt": 5, "recencyAt": 20] as JSON,
                ["id": "c", "name": JSON.null, "preview": "", "updatedAt": 1] as JSON,
            ]]
        }])
        let provider = fake.provider()
        let sessions = try await provider.sessions()

        #expect(sessions.map(\.key.id) == ["b", "a", "c"])
        #expect(sessions.map(\.title) == ["Fix it", "Named", "未命名会话"])
        #expect(sessions[1].origin == "Codex Desktop")
        #expect(sessions[1].directory == "/w")
        let params = fake.sent("thread/list")
        #expect(params.map { $0["cursor"].string } == [nil, "2"])
        #expect(params.first?["modelProviders"] == [String]().json)
        #expect(params.first?["limit"].int == 100)
        await provider.shutdown()
    }

    @Test func readsUsageLimits() throws {
        let main: JSON = [
            "limitId": "codex",
            "primary": ["usedPercent": 25, "windowDurationMins": 300, "resetsAt": 100] as JSON,
            "secondary": ["usedPercent": 80, "windowDurationMins": 10_080] as JSON,
        ]
        let other: JSON = [
            "limitId": "x", "limitName": "Spark", "primary": ["usedPercent": 0, "windowDurationMins": 1_440] as JSON,
        ]
        let single = try #require(CodexCatalog.usageLimits([
            "rateLimits": main, "rateLimitsByLimitId": ["codex": main] as JSON,
        ]))
        #expect(single.groups.map(\.title) == [nil])
        #expect(single.groups[0].windows.map(\.title) == ["每周限额", "5 小时限额"])
        #expect(single.groups[0].windows.map { Int(($0.remainingFraction * 100).rounded()) } == [20, 75])
        #expect(single.groups[0].windows[1].resetsAt == Date(timeIntervalSince1970: 100))

        let two = try #require(CodexCatalog.usageLimits([
            "rateLimits": main, "rateLimitsByLimitId": ["x": other, "codex": main] as JSON,
        ]))
        #expect(two.groups.map(\.title) == [nil, "Spark"])
        #expect(two.groups[1].windows.map(\.title) == ["1 天限额"])
        #expect(CodexCatalog.usageLimits(["rateLimits": [:] as JSON]) == nil)
    }
}
