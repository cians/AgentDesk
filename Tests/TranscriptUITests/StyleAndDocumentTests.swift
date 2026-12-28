import AppKit
import Testing
@testable import TranscriptUI

extension WebViewSuites {
    @MainActor
    struct StyleTests {
        @Test func styleScalesTextAndSurvivesQuotes() async throws {
            let harness = Harness()
            harness.controller.style = TranscriptStyle(textFont: "Songti\" SC", codeFont: "Menlo", textSize: 21, lineHeight: 2)
            try await harness.show([Make.assistant("a", "text `code`")])
            let result: [String] = try await harness.js("""
                const text = getComputedStyle(document.querySelector(".md"));
                const code = getComputedStyle(document.querySelector(".md code"));
                return [text.fontSize, text.lineHeight, code.fontSize, code.fontFamily.split(",")[0], text.fontFamily.split(",")[0]]
                """)
            #expect(result.prefix(3) == ["21px", "42px", "18.75px"])
            #expect(result[3].contains("Menlo"))
            #expect(result[4].contains("Songti SC"))
            // Back to the system's fonts.
            harness.controller.style = TranscriptStyle()
            try await harness.settle()
            let size: String = try await harness.js("return getComputedStyle(document.querySelector('.md')).fontSize")
            #expect(size == "14px")
        }
    }

    @MainActor
    struct DocumentTests {
        let controller = DocumentController()

        private func js<T>(_ body: String, as type: T.Type = T.self) async throws -> T {
            let result = try await controller.webView.callAsyncJavaScript(body, contentWorld: .page)
            return try #require(result as? T)
        }

        private func show(_ document: DocumentController.Document) async throws {
            controller.show(document)
            let deadline = ContinuousClock.now + .seconds(5)
            while !controller.isReady, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(controller.isReady)
        }

        @Test func markdownIsRenderedWithLinksRelativeToItself() async throws {
            var actions: [TranscriptAction] = []
            controller.onAction = { actions.append($0) }
            try await show(.init(path: "/work/docs/plan.md", text: "# Plan\n\n[code](../a.swift:3) <b>x</b>", isMarkdown: true))
            #expect(try await js("return document.querySelector('h1').textContent") == "Plan")
            #expect(try await js("return document.querySelectorAll('b').length") == 0)
            let _: Bool = try await js("document.querySelector('a').click(); return true")
            let deadline = ContinuousClock.now + .seconds(5)
            while actions.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(actions == [.openFile(path: "/work/a.swift", line: 3)])
        }

        @Test func sourceHasLineNumbersAndIsNeverMarkup() async throws {
            try await show(.init(path: "/a.swift", text: "let a = 1\n<img src=x>\n", isMarkdown: false, line: 2))
            #expect(try await js("return document.querySelector('.source-lines').textContent") == "1\n2")
            #expect(try await js("return document.querySelector('.source-text code').textContent") == "let a = 1\n<img src=x>")
            #expect(try await js("return document.querySelectorAll('#document img').length") == 0)
            #expect(try await js("return document.querySelectorAll('.source-mark').length") == 1)
            #expect(try await js("return document.querySelectorAll('.hljs-keyword').length") == 1)
        }
    }
}
