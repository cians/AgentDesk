import AgentCore
import Foundation
import Testing
@testable import TranscriptUI

extension WebViewSuites {
    @MainActor @Suite struct TurnTests {
        private static let edit = FileChange.comparing(path: "/work/app/Sources/A.swift", old: "a", new: "b\nc")

        private static let work: [TranscriptItem] = [
            Make.user("u", "修一下"),
            Make.reasoning("r", "看看"),
            Make.tool("c1", .command, "ls"),
            Make.tool("c2", .command, "cat A"),
            Make.assistant("mid", "找到了"),
            Make.tool("e1", .edit, edit.path, changes: [edit]),
            Make.tool("e2", .edit, edit.path, changes: [edit]),
            Make.tool("c3", .command, "swift test", status: .failed),
        ]

        @Test func runningTurnShowsItsWorkWithTheNewestGroupOpen() async throws {
            let harness = Harness()
            try await harness.show(Self.work, runningSince: Date())
            #expect(try await harness.texts(".summary .title") == ["已运行 2 条命令", "已编辑 1 个文件，运行 1 条命令"])
            #expect(try await harness.texts(".summary .mark") == ["1 项失败"])
            #expect(try await harness.count("[data-key='group:e1'] .tool") == 3)
            #expect(try await harness.count("[data-key='group:r'] .tool") == 0)
            #expect(try await harness.count("[data-toggle='group:r'][aria-expanded=false]") == 1)
            #expect(try await harness.count("[data-toggle='group:e1'][aria-expanded=true]") == 1)
            #expect(try await harness.count(".turn-head, .files") == 0)
        }

        @Test func finishedTurnCollapsesAroundItsFinalMessage() async throws {
            let harness = Harness()
            try await harness.show(Self.work, runningSince: Date())
            harness.controller.upsert(Make.assistant("final", "好了"))
            harness.controller.upsert(Make.turnEnd("end", ms: 84_000))
            harness.controller.setRunning(since: nil)
            try await harness.settle()

            #expect(try await harness.texts(".turn-head") == ["已处理 1 分 24 秒"])
            #expect(try await harness.texts(".assistant .md") == ["好了"])
            #expect(try await harness.count(".tool, .group, .reasoning") == 0)
            #expect(try await harness.texts(".files-head") == ["已更改 1 个文件\n+4\n−2"])
            #expect(try await harness.texts(".file-toggle .path-tail") == ["/A.swift"])

            try await harness.click("[data-toggle='turn:u']")
            #expect(try await harness.texts(".assistant .md") == ["找到了", "好了"])
            #expect(try await harness.count(".turn-items .summary") == 2)

            try await harness.click("[data-toggle^='file:u:']")
            #expect(try await harness.count(".files .diff-row.add") == 4)
        }

        @Test(arguments: [
            (TurnSummary.Status.completed, nil, "已处理"), (.interrupted, 12_000, "已中断 · 12 秒"),
            (.failed, nil, "失败"),
        ] as [(TurnSummary.Status, Int?, String)])
        func turnHeaderNamesTheOutcome(status: TurnSummary.Status, duration: Int?, label: String) async throws {
            let harness = Harness()
            try await harness.show([Make.user("u", "做"), Make.tool("t"), Make.turnEnd("e", status, ms: duration)])
            #expect(try await harness.texts(".turn-head") == [label])
        }

        @Test func errorsStayVisibleWhenTheTurnCollapses() async throws {
            let harness = Harness()
            try await harness.show([
                Make.user("u", "做"), Make.tool("t"),
                Make.item("n", .notice(Notice(level: .error, text: "出错了"))),
                Make.turnEnd("e", .failed),
            ])
            #expect(try await harness.texts(".notice.error") == ["出错了"])
            #expect(try await harness.count(".tool") == 0)
        }

        @Test func userChoicesSurviveUpdates() async throws {
            let harness = Harness()
            try await harness.show(Self.work, runningSince: Date())
            try await harness.click("[data-toggle='group:e1']")
            try await harness.click("[data-toggle='group:r']")
            harness.controller.upsert(Make.tool("c4", .command, "pwd"))
            harness.controller.upsert(Make.tool("c2", .command, "cat B"))
            try await harness.settle()
            #expect(try await harness.count("[data-toggle='group:e1'][aria-expanded=false]") == 1)
            #expect(try await harness.count("[data-toggle='group:r'][aria-expanded=true]") == 1)
            #expect(try await harness.texts(".group .tool .title").contains("cat B"))

            // Reloading the same session keeps them; another session starts fresh.
            try await harness.show(Self.work, runningSince: Date())
            #expect(try await harness.count("[data-toggle='group:r'][aria-expanded=true]") == 1)
            try await harness.show(Self.work, session: "other", runningSince: Date())
            #expect(try await harness.count("[data-toggle='group:r'][aria-expanded=false]") == 1)
        }

        @Test func workingIndicatorHidesWhileTheAnswerStreams() async throws {
            let harness = Harness()
            try await harness.show([Make.user("u", "做")], runningSince: Date().addingTimeInterval(-42))
            #expect(try await harness.texts("#working:not([hidden])") == ["正在处理\n42 秒"])

            harness.controller.upsert(Make.assistant("a", "答", streaming: true))
            try await harness.settle()
            #expect(try await harness.count("#working[hidden]") == 1)

            harness.controller.upsert(Make.assistant("a", "答案"))
            try await harness.settle()
            #expect(try await harness.count("#working:not([hidden])") == 1)

            harness.controller.setRunning(since: nil)
            try await harness.settle()
            #expect(try await harness.count("#working[hidden]") == 1)
        }
    }
}
