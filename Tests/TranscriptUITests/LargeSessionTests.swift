import AgentCore
import Foundation
import Testing
@testable import TranscriptUI

extension WebViewSuites {
    @MainActor @Suite struct LargeSessionTests {
        /// `turns` turns of ten items each.
        private static func session(turns: Int) -> [TranscriptItem] {
            (0..<turns).flatMap { turn -> [TranscriptItem] in
                [Make.user("u\(turn)", "第 \(turn) 个问题")]
                    + (0..<7).map { Make.tool("t\(turn)-\($0)", .command, "echo \($0)", output: "\($0)") }
                    + [
                        Make.assistant("a\(turn)", "第 \(turn) 个回答\n\n- 一\n- 二\n\n```swift\nlet x = \(turn)\n```"),
                        Make.turnEnd("e\(turn)", ms: 3_000),
                    ]
            }
        }

        @Test func fiveThousandItemsShowQuickly() async throws {
            let items = Self.session(turns: 500)
            #expect(items.count == 5_000)
            let harness = Harness()
            try await harness.settle()

            let started = ContinuousClock.now
            try await harness.show(items)
            let elapsed = ContinuousClock.now - started
            print("5 000 items on screen after \(elapsed)")
            #expect(elapsed < .seconds(1))
            #expect(try await harness.count(".turn") == 40)
            #expect(try await harness.js("return innerHeight + scrollY >= document.documentElement.scrollHeight - 1") as Bool)
            #expect(try await harness.texts(".turn:last-child .bubble-text") == ["第 499 个问题"])
        }

        @Test func scrollingUpPrependsWithoutMovingTheView() async throws {
            let harness = Harness()
            try await harness.show(Self.session(turns: 100))
            #expect(try await harness.count(".turn") == 40)

            try await harness.run("scrollTo(0, 300)")
            try await harness.nextFrame()
            let before: Double = try await harness.js("""
                window.reference = document.querySelectorAll('.turn')[3]
                scrollTo(0, 200)
                return window.reference.getBoundingClientRect().top
                """)
            try await harness.wait("older turns") { try await harness.count(".turn") > 40 }
            let after: Double = try await harness.js("return window.reference.getBoundingClientRect().top")
            #expect(abs(after - before) < 2)

            try await harness.wait("the whole session", timeout: .seconds(20)) {
                try await harness.run("scrollTo(0, 0)")
                try await harness.nextFrame()
                return try await harness.count(".turn") == 100
            }
            #expect(try await harness.texts(".turn:first-child .bubble-text") == ["第 0 个问题"])
        }

        @Test func followsTheBottomUntilTheReaderScrollsUp() async throws {
            let harness = Harness()
            let lines = (1...200).map { "第 \($0) 行" }.joined(separator: "\n\n")
            try await harness.show([Make.assistant("a", lines, streaming: true)], runningSince: Date())
            let distance = "return document.documentElement.scrollHeight - scrollY - innerHeight"
            #expect(try await harness.js(distance, as: Double.self) < 2)
            #expect(try await harness.count("#jump[hidden]") == 1)

            harness.controller.append("\n\n更多\n\n更多\n\n更多", to: "a")
            try await harness.settle()
            #expect(try await harness.js(distance, as: Double.self) < 2)

            try await harness.run("scrollBy(0, -500)")
            try await harness.wait("the jump button") { try await harness.count("#jump:not([hidden])") == 1 }
            let position: Double = try await harness.js("return scrollY")
            harness.controller.append("\n\n又\n\n又\n\n又", to: "a")
            try await harness.settle()
            #expect(try await harness.js("return scrollY", as: Double.self) == position)

            try await harness.click("#jump")
            #expect(try await harness.js(distance, as: Double.self) < 2)

            try await harness.run("scrollBy(0, -500)")
            try await harness.nextFrame()
            harness.controller.scrollToBottom()
            try await harness.settle()
            #expect(try await harness.js(distance, as: Double.self) < 2)
        }
    }
}
