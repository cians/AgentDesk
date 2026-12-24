import AgentCore
import Foundation
import Testing
@testable import ClaudeProvider

struct HistoryTests {
    private func parse(_ records: [JSON]) -> SessionHistory {
        HistoryParser.parse(Data(records.map { $0.text + "\n" }.joined().utf8), windows: ContextWindows())
    }

    private func prompts(_ items: [TranscriptItem]) -> [String] {
        items.compactMap { if case .user(let message) = $0.content { message.text } else { nil } }
    }

    @Test func recordedSession() throws {
        let history = HistoryParser.parse(try fixture("history.jsonl"), windows: ContextWindows())
        let items = history.items

        #expect(prompts(items).count == 2)
        #expect(items.calls.map(\.status) == [.completed, .completed, .completed, .failed, .completed, .declined])
        #expect(items.calls[1].fileChanges.first?.additions == 1)
        #expect(items.calls[3].exitCode == 1)
        #expect(items.texts.last == "You prefer Red. The `rm notes.txt` command was denied, so the file is still there.")
        #expect(items.turnStatuses == [.completed, .completed])
        guard case .turnEnd(let summary) = items.last?.content else { Issue.record("turn not closed"); return }
        #expect(summary.durationMs == 3_353)
        // The recording carries no usage figures.
        #expect(history.contextUsage == nil)
        #expect(Set(items.map(\.id)).count == items.count)
    }

    @Test func skipsWhatTheUserDidNotType() {
        let items = parse([
            Record.prompt("1", "<system-reminder>\ncontext\n</system-reminder>\n修一下测试"),
            Record.reply("2", message: "m1", parent: "1"),
            Record.prompt("3", "<task-notification>done</task-notification>", parent: "2"),
            Record.prompt("4", "meta", parent: "3", extra: ["isMeta": true]),
            Record.prompt("5", "summary", parent: "4", extra: ["isCompactSummary": true]),
            Record.prompt("6", "side", parent: "5", extra: ["isSidechain": true]),
            Record.prompt("7", "<local-command-stdout>ok</local-command-stdout>", parent: "6"),
            Record.reply("8", message: "m2", parent: "7", text: "No response requested.", model: "<synthetic>"),
        ]).items

        #expect(prompts(items) == ["修一下测试"])
        #expect(items.texts == ["好的"])
        #expect(items.turnStatuses == [.completed])
    }

    @Test func showsCommandsAndPastedText() {
        let items = parse([
            Record.prompt("1", "<command-name>/review</command-name>\n<command-args>main</command-args>"),
            Record.prompt("2", "<pasted_content id=\"a\">\n日志内容\n</pasted_content id=\"a\">\n看看", parent: "1"),
        ]).items
        #expect(prompts(items) == ["/review main", "日志内容\n\n看看"])
    }

    @Test func rewindDropsTheAbandonedBranch() {
        let items = parse([
            Record.prompt("1", "开始"),
            Record.reply("2", message: "m1", parent: "1"),
            Record.prompt("3", "走错的方向", parent: "2"),
            Record.reply("4", message: "m2", parent: "3", text: "废弃"),
            Record.prompt("5", "再错", parent: "4"),
            Record.prompt("6", "正确的方向", parent: "2"),
            Record.reply("7", message: "m3", parent: "6", text: "保留"),
        ]).items
        #expect(prompts(items) == ["开始", "正确的方向"])
        #expect(items.texts == ["好的", "保留"])
        #expect(items.turnStatuses == [.completed, .completed])
    }

    @Test func interruptionCompactionAndUnansweredCalls() {
        let call: JSON = ["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "sleep 9"] as JSON]
        let boundary: JSON = [
            "type": "system", "subtype": "compact_boundary", "uuid": "c", "timestamp": "2026-12-24T10:00:09.000Z",
        ]
        let items = parse([
            Record.prompt("1", "跑一下"),
            Record.reply("2", message: "m1", parent: "1", block: call, second: 3),
            Record.prompt("3", "[Request interrupted by user]", parent: "2", second: 4),
            boundary,
        ]).items

        #expect(items.calls.map(\.status) == [.cancelled])
        #expect(items.turnStatuses == [.interrupted])
        #expect(prompts(items) == ["跑一下"])
        #expect(items.contains { $0.content == .notice(Notice(level: .info, text: "上下文已压缩")) })
    }

    @Test func imagesPlansAndContextUsage() {
        let image: JSON = [
            "type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "AAAA"] as JSON,
        ]
        let message: JSON = ["role": "user", "content": [["type": "text", "text": "看图"] as JSON, image]]
        func todo(_ id: String, _ status: String) -> JSON {
            let step: JSON = ["content": "第一步", "status": status]
            return ["type": "tool_use", "id": id, "name": "TodoWrite", "input": ["todos": [step]] as JSON]
        }
        let usage: JSON = [
            "input_tokens": 10, "cache_read_input_tokens": 20_000,
            "cache_creation_input_tokens": 990, "output_tokens": 100,
        ]
        let later: JSON = [
            "input_tokens": 5, "cache_read_input_tokens": 30_000,
            "cache_creation_input_tokens": 995, "output_tokens": 200,
        ]
        let history = parse([
            Record.prompt("1", "看图").setting("message", to: message),
            Record.reply("2", message: "m1", block: todo("t1", "pending"), usage: usage),
            Record.result("3", call: "t1", "ok"),
            Record.reply("4", message: "m2", block: todo("t2", "completed"), usage: later),
        ])

        guard case .user(let prompt) = history.items.first?.content else { Issue.record("no prompt"); return }
        #expect(prompt.attachments.map(\.dataURL) == ["data:image/png;base64,AAAA"])
        #expect(history.items.calls.isEmpty)
        let plans = history.items.filter { if case .plan = $0.content { true } else { false } }
        #expect(plans.map(\.id) == ["t1"])
        #expect(plans.first?.content == .plan(Plan(steps: [.init(title: "第一步", status: .completed)])))

        let context = history.contextUsage
        #expect(context?.usedTokens == 31_200)
        #expect(context?.windowTokens == 1_000_000)
        #expect(context?.tokens(of: .instructions) == 20_998)
        #expect(context?.isBreakdownEstimated == true)
    }

    @Test func windowSizes() {
        let windows = ContextWindows()
        #expect(windows.size(for: "claude-opus-5-6") == 1_000_000)
        #expect(windows.size(for: "claude-sonnet-5") == 1_000_000)
        #expect(windows.size(for: "claude-haiku-4-5-20251001") == 200_000)
        #expect(windows.size(for: "claude-sonnet-4-5") == 200_000)
        windows.record(512_000, for: "claude-opus-5-6")
        #expect(windows.size(for: "claude-opus-5-6") == 512_000)
    }

    @Test func toolResultImagesBecomeText() {
        let content: JSON = [["type": "text", "text": "截图"] as JSON, ["type": "image"] as JSON]
        let record: JSON = [
            "message": ["content": [["type": "tool_result", "tool_use_id": "t", "content": content] as JSON]] as JSON,
        ]
        #expect(ToolResult.all(in: record).map(\.text) == ["截图\n[图片]"])
    }

    @Test func toolMapping() {
        let mcp = ToolMapping.call(id: "c", name: "mcp__docs__search", input: ["q": "a"])
        #expect(mcp.kind == .mcp)
        #expect(mcp.title == "docs · search")
        let agent = ToolMapping.call(id: "c", name: "Agent", input: ["description": "查资料", "prompt": "长提示"])
        #expect((agent.kind, agent.title) == (.agent, "查资料"))
        let read = ToolMapping.call(id: "c", name: "Read", input: ["file_path": "/a"])
        #expect((read.kind, read.title, read.input) == (.read, "/a", nil))
        #expect(ToolMapping.call(id: "c", name: "Grep", input: ["pattern": "x", "path": "/a"]).kind == .search)
        #expect(ToolMapping.call(id: "c", name: "WebFetch", input: ["url": "https://example.com"]).kind == .web)
        let items: JSON = [["content": "a", "status": "in_progress"] as JSON]
        #expect(ToolMapping.plan(from: ["items": items])?.steps.map(\.status) == [.inProgress])
        #expect(ToolMapping.plan(from: ["items": [["content": "a", "status": "open"] as JSON] as JSON]) == nil)
    }
}
