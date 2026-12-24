import AgentCore
import Foundation
import Network
import Synchronization
import Testing
@testable import TranscriptUI

/// A loopback server that only counts who knocks.
private final class Listener: Sendable {
    let url: String
    private let server: NWListener
    private let counter: Counter

    var connections: Int { counter.value.withLock { $0 } }

    private final class Counter: Sendable {
        let value = Mutex(0)
    }

    private init(server: NWListener, counter: Counter, port: UInt16) {
        self.server = server
        self.counter = counter
        url = "http://127.0.0.1:\(port)"
    }

    static func start() async throws -> Listener {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let server = try NWListener(using: parameters)
        let counter = Counter()
        server.newConnectionHandler = { connection in
            counter.value.withLock { $0 += 1 }
            connection.cancel()
        }
        let states = AsyncStream<NWListener.State> { continuation in
            server.stateUpdateHandler = { continuation.yield($0) }
        }
        server.start(queue: .global())
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        return Listener(server: server, counter: counter, port: server.port?.rawValue ?? 0)
    }

    deinit { server.cancel() }
}

extension WebViewSuites {
    @MainActor @Suite struct SecurityTests {
        private static func hostile(_ base: String) -> [TranscriptItem] {
            let markup = """
                <script>window.pwned = 'script'</script>
                <img src=x onerror="window.pwned = 'onerror'">
                <iframe src="\(base)/frame"></iframe><link rel=stylesheet href="\(base)/css">
                <base href="\(base)/"><meta http-equiv=refresh content="0;url=\(base)/refresh">
                """
            let markdown = markup + """


                [js](javascript:window.pwned='link') [data](data:text/html,<script>1</script>) [vb](vbscript:x)
                [encoded](&#106;avascript:alert(1)) [proto](//127.0.0.1/x) [auto](<\(base)/clicked>)
                ![remote](\(base)/image.png) ![proto](//127.0.0.1/image.png)
                ![quote](x.png" onerror="window.pwned='attr')

                ```"><img src=x onerror=window.pwned=1>
                code
                ```

                | <b onclick=x>a</b> |
                | --- |
                | `<svg onload=window.pwned=2>` |
                """
            let change = FileChange(path: markup, kind: .update, diff: "@@ -1 +1 @@ \(markup)\n-\(markup)\n+x", additions: 1, deletions: 1)
            return [
                Make.user("u", markup, attachments: [
                    .init(kind: .image, name: markup, dataURL: "\(base)/attachment.png"),
                    .init(kind: .image, name: markup, path: "\(base)/path.png"),
                    .init(kind: .file, name: markup, path: markup),
                ]),
                Make.reasoning("r", markdown),
                Make.item("t", .tool(ToolCall(
                    kind: .command, name: markup, title: markup, detail: markup, input: markup, output: markup,
                    status: .completed
                ))),
                Make.tool("t2", .edit, markup, changes: [change]),
                Make.assistant("a", markdown),
                Make.item("p", .plan(Plan(steps: [.init(title: markup, status: .pending)]))),
                Make.item("n", .notice(Notice(level: .error, text: markup))),
            ]
        }

        /// Opens everything that can be opened, so that all content is in the page.
        private static func expandAll(_ harness: Harness) async throws {
            for _ in 0..<4 {
                try await harness.run(
                    "document.querySelectorAll('[data-toggle][aria-expanded=false]').forEach(e => e.click())"
                )
            }
        }

        @Test func hostileContentStaysText() async throws {
            let listener = try await Listener.start()
            let harness = Harness()
            try await harness.show(Self.hostile(listener.url), runningSince: Date())
            try await Self.expandAll(harness)
            harness.controller.setRunning(since: nil)
            harness.controller.upsert(Make.turnEnd("e"))
            try await harness.settle()
            try await Self.expandAll(harness)
            try await Task.sleep(for: .milliseconds(500))

            #expect(try await harness.js("return typeof window.pwned") == "undefined")
            // Only the page's own scripts exist, and nothing from the content became an element.
            #expect(try await harness.count("#transcript :is(script, iframe, link, base, meta, object, embed, form, b, style)") == 0)
            #expect(try await harness.count("#transcript a[href]") == 0)
            let handlers: Int = try await harness.js("""
                return [...document.querySelectorAll('*')]
                    .filter(e => [...e.attributes].some(a => a.name.startsWith('on'))).length
                """)
            #expect(handlers == 0)
            let sources: [String] = try await harness.js(
                "return [...document.querySelectorAll('#transcript img')].map(i => i.getAttribute('src'))"
            )
            #expect(sources.allSatisfy { $0.hasPrefix("agentdesk-transcript://file/") || $0.hasPrefix("data:image/") })
            #expect(try await harness.texts(".assistant .md").first?.contains("<script>") == true)
            #expect(listener.connections == 0)
            #expect(harness.actions.isEmpty)
        }

        @Test func theContentSecurityPolicyBlocksWhatTheRendererWouldNotProduce() async throws {
            let listener = try await Listener.start()
            // Proves the listener notices a request at all.
            _ = try? await URLSession.shared.data(from: URL(string: listener.url)!)
            try await Task.sleep(for: .milliseconds(100))
            let baseline = listener.connections
            #expect(baseline > 0)

            let harness = Harness()
            try await harness.show([Make.user("u", "x")])
            try await harness.run("""
                const base = '\(listener.url)'
                const add = (tag, attributes) => {
                    const element = document.createElement(tag)
                    for (const [name, value] of Object.entries(attributes)) element.setAttribute(name, value)
                    document.body.append(element)
                    return element
                }
                add('img', {src: base + '/i'})
                add('script', {src: base + '/s'})
                add('script', {}).textContent = "window.pwned = 'inline'"
                add('link', {rel: 'stylesheet', href: base + '/c'})
                add('iframe', {src: base + '/f'})
                add('video', {src: base + '/v'})
                add('button', {onclick: "window.pwned = 'handler'"}).click()
                fetch(base + '/fetch').catch(() => {})
                try { new WebSocket(base.replace('http', 'ws')) } catch {}
                try { eval("window.pwned = 'eval'") } catch {}
                """)
            try await Task.sleep(for: .milliseconds(500))
            #expect(listener.connections == baseline)
            #expect(try await harness.js("return typeof window.pwned") == "undefined")
        }

        @Test func thePageCannotBeNavigatedAway() async throws {
            let listener = try await Listener.start()
            let harness = Harness()
            try await harness.show([Make.user("u", "还在")])
            try await harness.run("window.marker = 1; location.href = '\(listener.url)/href'")
            try await harness.run("location.href = 'agentdesk-transcript://app/core.js'")
            try await harness.run("location.reload()")
            #expect(try await harness.js("return window.open('\(listener.url)/popup') === null") as Bool)
            try await Task.sleep(for: .milliseconds(500))

            #expect(listener.connections == 0)
            #expect(try await harness.js("return window.marker") == 1)
            #expect(try await harness.texts(".bubble-text") == ["还在"])
        }
    }
}
