import AgentCore
import AppKit
import Testing
import WebKit
@testable import TranscriptUI

extension WebViewSuites {
    @MainActor @Suite struct SubagentTests {
        private static func agent(
            _ id: String, _ title: String, role: String? = nil, _ status: ToolCall.Status = .running
        ) -> Subagent {
            Subagent(id: id, title: title, role: role, status: status)
        }

        private static func call(
            _ id: String, _ agents: [Subagent], title: String = "派出子 Agent", output: String? = nil
        ) -> TranscriptItem {
            Make.item(id, .tool(ToolCall(
                kind: .agent, name: "Task", title: title, output: output, status: .completed, subagents: agents
            )))
        }

        @Test func agentRowsStayOutOfGroupsAndShowTheirState() async throws {
            let harness = Harness()
            let states: [ToolCall.Status] = [.running, .completed, .failed, .declined, .cancelled]
            try await harness.show([
                Make.tool("c1"), Make.tool("c2"),
                Self.call("s", states.enumerated().map { Self.agent("g\($0.offset)", "任务 \($0.offset)", role: "Explore", $0.element) }),
                Make.tool("c3"), Make.tool("c4"),
                Make.assistant("m", "然后"),
                Self.call("empty", [], title: "旧式子 Agent"),
            ], runningSince: Date())

            #expect(try await harness.count(".summary") == 2)
            #expect(try await harness.count(".group .agent-row") == 0)
            #expect(try await harness.count(".turn > .agent .agent-row") == 5)
            #expect(try await harness.texts(".agent-row .title").first == "任务 0")
            #expect(try await harness.texts(".agent-row .role").first == "Explore")
            let icons: [String] = try await harness.js(
                "return [...document.querySelectorAll('.agent-state svg')].map(e => e.classList[1])"
            )
            #expect(icons == ["icon-spinner", "icon-check", "icon-cross", "icon-dash", "icon-dash"])
            // A call without agents looks as it always did.
            #expect(try await harness.texts(".tool .verb") == ["子 Agent"])
        }

        @Test func aClickOpensThePanelAndTheOutputHasItsOwnControl() async throws {
            let harness = Harness()
            try await harness.show(
                [Self.call("s", [Self.agent("one", "查资料"), Self.agent("two", "写测试")], output: "已派出")],
                runningSince: Date()
            )
            #expect(try await harness.count(".agent-output") == 1)
            try await harness.click(".agent-output")
            #expect(try await harness.texts(".agent .code-block.output code") == ["已派出"])
            #expect(harness.actions.isEmpty)

            try await harness.click(".agent-row", index: 1)
            try await harness.wait("the action") { !harness.actions.isEmpty }
            #expect(harness.actions == [.openSubagent(id: "two")])
        }

        @Test func rowsWorkFromTheKeyboard() async throws {
            let harness = Harness()
            try await harness.show([Self.call("s", [Self.agent("one", "查资料")])], runningSince: Date())
            harness.window.makeFirstResponder(harness.webView)
            func press(_ characters: String, code: UInt16) throws {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    let event = try #require(NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: harness.window.windowNumber, context: nil, characters: characters,
                        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
                    ))
                    if type == .keyDown { harness.webView.keyDown(with: event) } else { harness.webView.keyUp(with: event) }
                }
            }

            try press("\t", code: 48)
            try await harness.wait("Tab to reach the row") {
                try await harness.js("return document.activeElement.dataset.agent === 'one'")
            }
            try press("\r", code: 36)
            try await harness.wait("Return") { harness.actions.count == 1 }
            // A change of status must not take the focus away.
            harness.controller.upsert(Self.call("s", [Self.agent("one", "查资料", .completed)]))
            try await harness.settle()
            try press(" ", code: 49)
            try await harness.wait("Space") { harness.actions.count == 2 }
            #expect(harness.actions == [.openSubagent(id: "one"), .openSubagent(id: "one")])
        }

        @Test func aCollapsedTurnListsEachAgentOnceWithItsLatestStatus() async throws {
            let harness = Harness()
            try await harness.show([
                Make.user("u", "做"),
                Self.call("start", [Self.agent("a", "查资料", role: "Explore"), Self.agent("b", "写测试")]),
                Self.call("wait", [Self.agent("a", "等待两个子 Agent", .completed), Self.agent("b", "等待两个子 Agent")], title: "wait"),
                Make.assistant("done", "好了"),
                Make.turnEnd("e"),
            ])
            #expect(try await harness.texts(".agents .files-head") == ["子 Agent · 2 个\n1 个运行中"])
            #expect(try await harness.texts(".agents .agent-row .title") == ["查资料", "写测试"])
            #expect(try await harness.texts(".agents .agent-row .role") == ["Explore"])
            #expect(try await harness.count(".agents .icon-check") == 1)

            // The background agent finishes after the turn did.
            harness.controller.upsert(
                Self.call("start", [Self.agent("a", "查资料", .completed), Self.agent("b", "写测试", .failed)])
            )
            try await harness.settle()
            #expect(try await harness.texts(".agents .files-head") == ["子 Agent · 2 个"])
            #expect(try await harness.count(".agents .icon-cross") == 1)

            // Expanded, the first call has the rows and the later one is an ordinary row.
            try await harness.click("[data-toggle='turn:u']")
            #expect(try await harness.count(".turn-items .agent-row") == 2)
            #expect(try await harness.texts(".turn-items .tool .title") == ["wait"])

            try await harness.click(".agents .agent-row")
            try await harness.wait("the action") { !harness.actions.isEmpty }
            #expect(harness.actions == [.openSubagent(id: "a")])
        }

        @Test func agentsStartedAfterTheAnswerAreListedOnce() async throws {
            let harness = Harness()
            try await harness.show([
                Make.user("u", "做"), Make.assistant("done", "后台继续检查"),
                Self.call("late", [Self.agent("a", "检查")]), Make.turnEnd("e"),
            ])
            #expect(try await harness.count(".agent-row") == 1)
            #expect(try await harness.count(".agents .agent-row") == 1)
        }

        @Test func twoTranscriptsSideBySideAreIndependent() async throws {
            let main = Harness(width: 720, height: 500)
            let panel = Harness(width: 420, height: 500)
            let long = (1...120).map { "第 \($0) 行" }.joined(separator: "\n\n")
            try await main.show([Make.assistant("a", long), Self.call("s", [Self.agent("x", "查资料")])], session: "main")
            try await panel.show([Make.assistant("a", long)], session: "subagent:x")

            try await main.run("scrollTo(0, 100)")
            try await main.nextFrame()
            panel.controller.upsert(Make.assistant("b", "只在面板"))
            try await panel.settle()
            try await main.settle()
            #expect(try await main.js("return scrollY", as: Double.self) == 100)
            #expect(try await panel.js("return innerHeight + scrollY >= document.documentElement.scrollHeight - 1") as Bool)
            #expect(try await main.count(".assistant") == 1)
            #expect(try await panel.count(".assistant") == 2)

            try await main.click(".agent-row")
            try await main.wait("the action") { !main.actions.isEmpty }
            #expect(panel.actions.isEmpty)
        }

        @Test(arguments: [320, 420])
        func narrowPanelsDoNotOverflow(width: Int) async throws {
            let harness = Harness(width: CGFloat(width), height: 900)
            let long = String(repeating: "很长的任务说明", count: 30)
            try await harness.show(
                [
                    Make.user("p", String(repeating: long, count: 20)),
                    Self.call("s", [Self.agent("a", long, role: "general-purpose-with-a-long-role")], output: "ok"),
                    Make.turnEnd("e"),
                    Make.user("u", "继续"),
                    Self.call("t", [Self.agent("b", long, role: "general-purpose-with-a-long-role")], output: "ok"),
                ],
                runningSince: Date()
            )
            #expect(try await harness.js("return document.documentElement.scrollWidth <= innerWidth") as Bool)
            let clipped: Int = try await harness.js("""
                return [...document.querySelectorAll('.agent-row, .agent-output')]
                    .filter(e => e.getBoundingClientRect().right > innerWidth - 8).length
                """)
            #expect(clipped == 0)
            #expect(try await harness.texts(".expand:not([hidden])") == ["展开"])
        }

        @Test func aPromptShownBeforeThePanelHasASizeIsStillClamped() async throws {
            let harness = Harness(width: 420, height: 600)
            let frame = harness.webView.frame
            harness.webView.frame = .zero
            try await harness.show([Make.user("p", String(repeating: "提示词。", count: 800)), Make.user("q", "短")])
            harness.webView.frame = frame
            try await harness.wait("the clamp") { try await harness.count(".expand:not([hidden])") == 1 }
        }
    }
}
