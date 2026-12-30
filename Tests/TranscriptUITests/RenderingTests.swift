import AgentCore
import Foundation
import Testing
@testable import TranscriptUI

extension WebViewSuites {
    @MainActor @Suite struct RenderingTests {
        @Test func everyItemTypeIsShown() async throws {
            let harness = Harness()
            try await harness.show([
                Make.user("u", "第一行\n第二行 **不是 Markdown**", attachments: [
                    .init(kind: .file, name: "日志.txt", path: "/work/app/log.txt"),
                    .init(kind: .image, name: "图.png", dataURL: "data:image/png;base64,iVBORw0KGgo="),
                ]),
                Make.reasoning("r", "想一想"),
                Make.reasoning("empty", ""),
                Make.assistant("a", "回答"),
                Make.tool("t", .command, "swift build"),
                Make.item("p", .plan(Plan(steps: [
                    .init(title: "一", status: .completed), .init(title: "二", status: .inProgress),
                    .init(title: "三", status: .pending),
                ]))),
                Make.item("i", .notice(Notice(level: .info, text: "提示"))),
                Make.item("w", .notice(Notice(level: .warning, text: "警告"))),
                Make.item("x", .notice(Notice(level: .error, text: "错误"))),
            ])
            #expect(try await harness.texts(".bubble-text") == ["第一行\n第二行 **不是 Markdown**"])
            #expect(try await harness.count(".chip") + harness.count(".thumb") == 2)
            #expect(try await harness.texts(".reasoning .row") == ["思考过程"])
            #expect(try await harness.texts(".assistant .md") == ["回答"])
            #expect(try await harness.texts(".tool .row .verb") == ["已运行"])
            #expect(try await harness.texts(".plan-title") == ["计划 · 1/3"])
            #expect(try await harness.count(".plan li.inProgress") == 1)
            #expect(try await harness.texts(".notice") == ["提示", "警告", "错误"])
            #expect(try await harness.count(".notice.warning") == 1)
        }

        @Test func messagesOfOtherSessionsAreLabelled() async throws {
            let harness = Harness()
            try await harness.show([
                Make.user("a", "[AgentDesk · 由会话「<b>甲</b>」代发]\n\n继续\n\n第二段"),
                Make.user("b", "看 [AgentDesk · 这里]\n\n正文"),
            ])
            #expect(try await harness.texts(".origin") == ["由会话「<b>甲</b>」代发"])
            #expect(try await harness.texts(".bubble-text") == ["继续\n\n第二段", "看 [AgentDesk · 这里]\n\n正文"])
        }

        @Test func toolRowsDescribeKindAndState() async throws {
            let harness = Harness()
            let added = FileChange.comparing(path: "/work/app/New.swift", old: nil, new: "a\nb\n")
            let calls: [(ToolCall.Kind, ToolCall.Status, String)] = [
                (.command, .running, "正在运行"), (.command, .declined, "运行"), (.read, .completed, "已读取"),
                (.search, .running, "正在搜索"), (.web, .completed, "已访问网页"), (.mcp, .failed, "已调用"),
                (.agent, .completed, "子 Agent"), (.edit, .awaitingApproval, "编辑"),
            ]
            var items = calls.enumerated().map { index, call in
                Make.tool("t\(index)", call.0, "目标", status: call.1)
            }
            items.append(Make.tool("new", .edit, added.path, changes: [added], duration: 65_000))
            // Separated so that they are not folded into one summary row.
            let separated = items.enumerated().flatMap { [Make.assistant("a\($0.offset)", "·"), $0.element] }
            try await harness.show(separated, runningSince: Date())

            #expect(try await harness.texts(".tool .verb") == calls.map(\.2) + ["已创建"])
            #expect(try await harness.texts(".tool .mark") == ["已拒绝", "失败", "等待批准"])
            #expect(try await harness.texts(".tool .path-tail") == ["New.swift"])
            #expect(try await harness.texts(".tool .stats") == ["+2\n−0"])
            #expect(try await harness.texts(".tool .duration") == ["1 分 5 秒"])
        }

        @Test func markdownFeatures() async throws {
            let harness = Harness()
            try await harness.show([Make.assistant("a", """
                # 标题

                - 外层
                  - 内层
                - [x] 完成
                - [ ] 未完成

                | 左 | 右 |
                | :-- | --: |
                | 1 | 2 |

                > 引用

                ```swift
                let answer = 42
                ```

                行内 `code`、`Sources/App.swift:12`、`package.json` 和 `console.log`。
                """)])
            #expect(try await harness.texts(".md h1") == ["标题"])
            #expect(try await harness.count(".md ul ul li") == 1)
            #expect(try await harness.count(".md li.task") == 2)
            #expect(try await harness.count(".checkbox.checked") == 1)
            #expect(try await harness.count(".table-wrap td.align-right") == 1)
            #expect(try await harness.texts(".md blockquote") == ["引用"])
            #expect(try await harness.texts(".code-head span") == ["swift"])
            #expect(try await harness.count(".code-block .hljs-keyword") == 1)
            #expect(try await harness.texts("code.file-ref") == ["Sources/App.swift:12", "package.json"])
        }

        @Test func streamingDoesNotFlickerAndKeepsFinishedBlocks() async throws {
            let harness = Harness()
            try await harness.show(
                [Make.assistant("a", "开头\n\n```swift\nlet a = 1", streaming: true)], runningSince: Date()
            )
            // An unclosed fence is already a code block, but is not highlighted yet.
            #expect(try await harness.count(".code-block") == 1)
            #expect(try await harness.count(".code-block .hljs-keyword") == 0)
            try await harness.run("window.kept = document.querySelector('.md-block')")

            harness.controller.append("\n```\n\n| 名称 | 值 |\n|--", to: "a")
            try await harness.settle()
            #expect(try await harness.count(".code-block .hljs-keyword") == 1)
            // The table waits for its delimiter row instead of showing as a paragraph first.
            #expect(try await harness.count("table") == 0)
            #expect(try await harness.texts(".assistant .md").first?.contains("名称") == false)
            try await harness.run("window.code = document.querySelector('.code-block')")

            harness.controller.append("-|---|\n| x | 1 |\n", to: "a")
            try await harness.settle()
            #expect(try await harness.count("table td") == 2)
            #expect(try await harness.js("return window.kept === document.querySelector('.md-block')") as Bool)
            #expect(try await harness.js("return window.code === document.querySelector('.code-block')") as Bool)
        }

        @Test func toolDetailsOpenOnClickAndSurviveStreaming() async throws {
            let harness = Harness()
            try await harness.show([
                Make.tool("t", .command, "make test", status: .running, output: "\u{1B}[32mok\u{1B}[0m\n")
            ], runningSince: Date())
            #expect(try await harness.count(".detail") == 0)

            try await harness.click("[data-toggle='tool:t']")
            #expect(try await harness.texts(".code-block.command code") == ["make test"])
            #expect(try await harness.texts(".code-block.output code") == ["ok"])
            try await harness.run("window.output = document.querySelector('.code-block.output pre')")

            harness.controller.append("done\n", to: "t")
            try await harness.settle()
            #expect(try await harness.texts(".code-block.output code") == ["ok\ndone"])
            #expect(try await harness.js("return window.output === document.querySelector('.code-block.output pre')") as Bool)

            harness.controller.upsert(Make.item("t", .tool(ToolCall(
                kind: .command, name: "Bash", title: "make test", output: "失败", exitCode: 2, status: .failed
            ))))
            try await harness.settle()
            #expect(try await harness.texts(".exit-code") == ["退出码 2"])
            #expect(try await harness.texts(".tool .mark") == ["失败"])
        }

        @Test func longDiffsAreRenderedInTwoSteps() async throws {
            let harness = Harness()
            let change = FileChange.comparing(
                path: "/work/app/Big.swift", old: nil, new: (1...450).map { "line \($0)" }.joined(separator: "\n")
            )
            try await harness.show([Make.tool("t", .edit, change.path, changes: [change])], runningSince: Date())
            try await harness.click("[data-toggle='tool:t']")
            #expect(try await harness.count(".diff-row.add") == 400)
            #expect(try await harness.texts(".diff .more") == ["显示其余 50 行"])
            #expect(try await harness.texts(".diff-head .path-tail") == ["Big.swift"])

            try await harness.click(".diff .more")
            #expect(try await harness.count(".diff-row.add") == 450)
            #expect(try await harness.count(".diff .more") == 0)
        }

        @Test func diffLinesCarryBothLineNumbers() async throws {
            let harness = Harness()
            let change = FileChange.comparing(path: "/work/app/a.txt", old: "a\nb\nc", new: "a\nB\nc", startLine: 10)
            try await harness.show([Make.tool("t", .edit, change.path, changes: [change])], runningSince: Date())
            try await harness.click("[data-toggle='tool:t']")
            let rows: [[String]] = try await harness.js("""
                return [...document.querySelectorAll('.diff-row')].map(row =>
                    [row.className.split(' ')[1], ...[...row.children].slice(0, 2).map(c => c.textContent)])
                """)
            #expect(rows == [
                ["hunk", "", ""], ["context", "10", "10"], ["del", "11", ""], ["add", "", "11"], ["context", "12", "12"],
            ])
        }

        @Test func longUserMessagesCollapse() async throws {
            let harness = Harness()
            try await harness.show([
                Make.user("short", "短"),
                Make.user("long", (1...30).map(String.init).joined(separator: "\n")),
            ])
            #expect(try await harness.count(".expand:not([hidden])") == 1)
            let collapsed: Double = try await harness.js("return document.querySelectorAll('.bubble-text')[1].offsetHeight")

            try await harness.click(".expand:not([hidden])")
            #expect(try await harness.texts(".expand:not([hidden])") == ["收起"])
            let expanded: Double = try await harness.js("return document.querySelectorAll('.bubble-text')[1].offsetHeight")
            #expect(expanded > collapsed * 2)
        }

        @Test func malformedItemsAreSkippedWithoutBreakingThePage() async throws {
            let harness = Harness()
            try await harness.show([Make.user("u", "在")])
            try await harness.run("""
                window.transcript.show(JSON.stringify({generation: 1, sessionID: 's', items: [
                    null, {id: 1}, {id: 'x', type: 'unheardOf', data: {}},
                    {id: 'y', type: 'tool', data: {kind: 'telepathy', status: 'odd'}},
                    {id: 'z', type: 'plan', data: {steps: 3}},
                    {id: 'ok', type: 'assistant', data: {text: '还在'}},
                ]}))
                """)
            #expect(try await harness.texts(".assistant .md") == ["还在"])
        }
    }
}
