import AgentCore
import AppKit
import Testing
import WebKit
@testable import TranscriptUI

/// Parent of every suite that drives a web view. They share the main actor and measure time, so
/// they run one after the other.
@Suite(.serialized)
@MainActor
enum WebViewSuites {}

/// The real web view in a window that is never on screen.
@MainActor
final class Harness {
    let controller = TranscriptController()
    let window: NSWindow
    private(set) var actions: [TranscriptAction] = []

    var webView: TranscriptWebView { controller.webView }

    init(width: CGFloat = 800, height: CGFloat = 600) {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        webView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        webView.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(webView)
        window.orderFrontRegardless()
        controller.pasteboard = NSPasteboard(name: NSPasteboard.Name("agentdesk-tests-\(UUID().uuidString)"))
        controller.onAction = { [weak self] in self?.actions.append($0) }
    }

    deinit {
        MainActor.assumeIsolated {
            controller.pasteboard.releaseGlobally()
            window.close()
        }
    }

    func show(
        _ items: [TranscriptItem], session: String = "session", directory: String? = "/work/app",
        runningSince: Date? = nil
    ) async throws {
        controller.show(items, sessionID: session, workingDirectory: directory, runningSince: runningSince)
        try await settle()
    }

    func settle() async throws {
        try #require(await controller.settle(), "the page did not load")
    }

    /// Runs a function body in the page and returns its result.
    @discardableResult
    func js<T>(_ body: String, _ arguments: [String: Any] = [:], as type: T.Type = T.self) async throws -> T {
        let result = try await webView.callAsyncJavaScript(body, arguments: arguments, contentWorld: .page)
        return try #require(result as? T, "unexpected result for: \(body)")
    }

    func run(_ body: String) async throws {
        _ = try await webView.callAsyncJavaScript(body, contentWorld: .page)
    }

    /// Lets the page react to something that only reaches it through events, such as scrolling.
    func nextFrame() async throws {
        try await run("await new Promise(r => { requestAnimationFrame(() => r()); setTimeout(r, 100) })")
    }

    func count(_ selector: String) async throws -> Int {
        try await js("return document.querySelectorAll(selector).length", ["selector": selector])
    }

    /// The visible text of every match, in document order.
    func texts(_ selector: String) async throws -> [String] {
        try await js(
            "return [...document.querySelectorAll(selector)].map(e => e.innerText.trim())", ["selector": selector]
        )
    }

    func click(_ selector: String, index: Int = 0) async throws {
        let clicked: Bool = try await js(
            "const e = document.querySelectorAll(selector)[index]; e?.click(); return Boolean(e)",
            ["selector": selector, "index": index]
        )
        try #require(clicked, "nothing to click: \(selector)")
    }

    /// Polls until `condition` holds, for things that happen on the page's own schedule.
    func wait(
        _ what: String, timeout: Duration = .seconds(5), until condition: () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while try await !condition() {
            try #require(ContinuousClock.now < deadline, "timed out waiting for \(what)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

// MARK: - Items

enum Make {
    static func item(_ id: String, _ content: TranscriptItem.Content, at date: Date? = nil) -> TranscriptItem {
        TranscriptItem(id: id, timestamp: date, content: content)
    }

    static func user(_ id: String, _ text: String, attachments: [AgentCore.Attachment] = []) -> TranscriptItem {
        item(id, .user(UserMessage(text: text, attachments: attachments)))
    }

    static func assistant(_ id: String, _ text: String, streaming: Bool = false) -> TranscriptItem {
        item(id, .assistant(AssistantMessage(text: text, isStreaming: streaming)))
    }

    static func reasoning(_ id: String, _ text: String, streaming: Bool = false) -> TranscriptItem {
        item(id, .reasoning(Reasoning(text: text, isStreaming: streaming)))
    }

    static func tool(
        _ id: String, _ kind: ToolCall.Kind = .command, _ title: String = "swift build",
        status: ToolCall.Status = .completed, output: String? = nil, changes: [FileChange] = [],
        duration: Int? = nil
    ) -> TranscriptItem {
        item(id, .tool(ToolCall(
            kind: kind, name: "tool", title: title, output: output, exitCode: nil, fileChanges: changes,
            status: status, durationMs: duration
        )))
    }

    static func turnEnd(_ id: String, _ status: TurnSummary.Status = .completed, ms: Int? = nil) -> TranscriptItem {
        item(id, .turnEnd(TurnSummary(status: status, durationMs: ms)))
    }
}
