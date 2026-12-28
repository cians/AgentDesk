import AgentCore
import AppKit
import Foundation
import Testing
import WebKit
@testable import TranscriptUI

extension WebViewSuites {
    @MainActor @Suite struct InteractionTests {
        @Test func linksAndFileReferencesReportActions() async throws {
            let harness = Harness()
            try await harness.show([Make.assistant("a", """
                [网页](https://example.com/a?b=1) [邮件](mailto:someone@example.com)
                [相对](Sources/A%20B.swift:12) [绝对](/etc/hosts) [文件链接](file:///tmp/x.txt#L3)
                `~/notes.md` `./run.sh:7`
                """)])
            for index in 0..<7 {
                try await harness.click("[data-kind]", index: index)
            }
            try await harness.wait("seven actions") { harness.actions.count == 7 }
            let home = NSHomeDirectory()
            #expect(harness.actions == [
                .openURL(URL(string: "https://example.com/a?b=1")!),
                .openURL(URL(string: "mailto:someone@example.com")!),
                .openFile(path: "/work/app/Sources/A B.swift", line: 12),
                .openFile(path: "/etc/hosts", line: nil),
                .openFile(path: "/tmp/x.txt", line: 3),
                .openFile(path: "\(home)/notes.md", line: nil),
                .openFile(path: "/work/app/run.sh", line: 7),
            ])
        }

        @Test func copyButtonsUseThePasteboard() async throws {
            let harness = Harness()
            try await harness.show([Make.assistant("a", "**原文**\n\n```\n代码\n```")])
            try await harness.click(".assistant > .actions .copy")
            try await harness.wait("the message") {
                harness.controller.pasteboard.string(forType: .string) == "**原文**\n\n```\n代码\n```"
            }
            try await harness.click("[data-copy-code]")
            try await harness.wait("the code") { harness.controller.pasteboard.string(forType: .string) == "代码" }
        }

        @Test func localImagesLoadAndOpenInAnOverlay() async throws {
            let directory = try TemporaryDirectory()
            let image = try directory.png("一 张#图?.png")
            let text = try directory.file("secret.txt", Data("secret".utf8))
            let disguised = directory.url.appending(path: "link.png")
            try FileManager.default.createSymbolicLink(at: disguised, withDestinationURL: URL(filePath: text))

            let harness = Harness()
            try await harness.show([
                Make.user("u", "看", attachments: [.init(kind: .image, name: "图", path: image)]),
                Make.assistant("a", "![相对](<一 张#图?.png>)"),
                Make.user("u2", "坏", attachments: [
                    .init(kind: .image, name: "文本", path: text),
                    .init(kind: .image, name: "伪装", path: disguised.path(percentEncoded: false)),
                    .init(kind: .image, name: "不存在", path: "/nonexistent/a.png"),
                ]),
            ], directory: directory.path)
            try await harness.wait("images to load") {
                try await harness.js(
                    "return [...document.querySelectorAll('.thumb img, .md-image')].filter(i => i.naturalWidth > 0).length"
                ) == 2
            }
            // Whatever cannot be shown as an image falls back to a chip.
            try await harness.wait("fallback chips") { try await harness.count(".chip") == 3 }

            try await harness.click(".thumb")
            #expect(try await harness.count("#lightbox:not([hidden])") == 1)
            try await harness.run("document.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape'}))")
            #expect(try await harness.count("#lightbox[hidden]") == 1)
        }

        @Test func imagesTheAgentMentionsAppearBelowTheAnswer() async throws {
            let directory = try TemporaryDirectory()
            for name in ["chart.png", "a b.png", "made.png", "seen.png", "inline.png", "code.png"] { _ = try directory.png(name) }
            func tool(_ id: String, kind: ToolCall.Kind, name: String, title: String, output: String? = nil) -> TranscriptItem {
                Make.item(id, .tool(ToolCall(kind: kind, name: name, title: title, output: output, status: .completed)))
            }
            let harness = Harness()
            try await harness.show([
                Make.user("u", "画图"),
                tool("t1", kind: .other, name: "image_generation", title: "一只猫", output: "\(directory.path)/made.png"),
                tool("t2", kind: .read, name: "Read", title: "\(directory.path)/seen.png"),
                Make.assistant("a", """
                    见 `chart.png`、[说明](a%20b.png)、`missing.png`、`chart.png`，还有 https://example.com/remote.png。

                    ![内嵌](inline.png)

                    ```
                    `code.png`
                    ```
                    """),
                Make.turnEnd("e"),
            ], directory: directory.path)
            let names = "return [...document.querySelectorAll('.gallery .thumb')].map(e => e.title)"
            try await harness.wait("the missing one to go") {
                try await harness.js(names, as: [String].self) == ["made.png", "chart.png", "a b.png"]
            }

            // The enlarged view goes through every image of the page and leads to the side panel.
            try await harness.click(".gallery .thumb", index: 2)
            #expect(try await harness.texts(".lightbox-name") == ["a b.png"])
            try await harness.run("document.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowLeft'}))")
            #expect(try await harness.texts(".lightbox-name") == ["chart.png"])
            try await harness.click(".lightbox-name")
            try await harness.wait("the file") {
                harness.actions == [.openFile(path: "\(directory.path)/chart.png", line: nil)]
            }
            #expect(try await harness.count("#lightbox[hidden]") == 1)
        }

        @Test func selectAllSelectsTheTranscript() async throws {
            let harness = Harness()
            try await harness.show([Make.user("u", "问题"), Make.assistant("a", "答案")])
            harness.window.makeFirstResponder(harness.webView)
            harness.webView.selectAll(nil)
            try await harness.wait("a selection") {
                let selected: String = try await harness.js("return getSelection().toString()")
                return selected.contains("问题") && selected.contains("答案")
            }
        }

        @Test func theContextMenuKeepsOnlyUsefulEntries() {
            let menu = NSMenu()
            for identifier in ["WKMenuItemIdentifierReload", "WKMenuItemIdentifierCopy",
                               "WKMenuItemIdentifierGoBack", "WKMenuItemIdentifierLookUp"] {
                let item = NSMenuItem(title: identifier, action: nil, keyEquivalent: "")
                item.identifier = NSUserInterfaceItemIdentifier(identifier)
                menu.addItem(item)
            }
            menu.addItem(.separator())
            TranscriptWebView.prune(menu)
            #expect(menu.items.map(\.title) == ["WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp"])
        }

        @Test func snapshotCapturesTheVisibleArea() async throws {
            let harness = Harness(width: 500, height: 300)
            try await harness.show([Make.user("u", "截图")])
            let image = try #require(await harness.controller.snapshot())
            #expect(image.size == NSSize(width: 500, height: 300))
        }
    }
}

@MainActor
@Suite struct PageMessageTests {
    @Test func acceptsWellFormedMessages() {
        #expect(PageMessage(body: ["type": "ready"]) == .ready)
        #expect(PageMessage(body: ["type": "openFile", "path": "a", "line": 3]) == .openFile(path: "a", line: 3))
        #expect(PageMessage(body: ["type": "openFile", "path": "a", "line": NSNull()]) == .openFile(path: "a", line: nil))
        #expect(PageMessage(body: ["type": "copy", "text": "x"]) == .copy("x"))
        #expect(PageMessage(body: ["type": "openSubagent", "id": "a"]) == .openSubagent(id: "a"))
    }

    @Test(arguments: [
        "javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", "x-apple.systempreferences:", "https://",
        "relative/path",
    ])
    func rejectsOtherSchemes(url: String) {
        #expect(PageMessage(body: ["type": "openURL", "url": url]) == nil)
    }

    @Test func rejectsMalformedMessages() {
        #expect(PageMessage(body: "ready") == nil)
        #expect(PageMessage(body: ["type": "launch"]) == nil)
        #expect(PageMessage(body: ["type": "openFile", "path": ""]) == nil)
        #expect(PageMessage(body: ["type": "openFile", "path": "a\0b"]) == nil)
        #expect(PageMessage(body: ["type": "openFile", "path": 3]) == nil)
        #expect(PageMessage(body: ["type": "openSubagent", "id": ""]) == nil)
    }

    @Test func resolvesPaths() {
        #expect(PageMessage.absolutePath("../b/./c", in: "/a/x") == "/a/b/c")
        #expect(PageMessage.absolutePath("/c", in: nil) == "/c")
        #expect(PageMessage.absolutePath("~/c", in: nil) == NSHomeDirectory() + "/c")
        #expect(PageMessage.absolutePath("c", in: nil) == nil)
    }
}
