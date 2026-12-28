import AppKit
import WebKit

/// Shows text files in a web page of their own: Markdown rendered, anything else as source.
@MainActor
public final class DocumentController: PageOwner {
    public struct Document: Encodable, Sendable, Equatable {
        /// Absolute path; relative links are resolved against its directory.
        public var path: String
        public var text: String
        public var isMarkdown: Bool
        /// Line to mark and scroll to, counted from one.
        public var line: Int?

        public init(path: String, text: String, isMarkdown: Bool, line: Int? = nil) {
            self.path = path
            self.text = text
            self.isMarkdown = isMarkdown
            self.line = line
        }
    }

    public var onAction: ((TranscriptAction) -> Void)?
    public var style = TranscriptStyle() {
        didSet { if style != oldValue, isReady { send("window.documentPage.setStyle(payload)", style) } }
    }

    let webView: TranscriptWebView
    var pasteboard = NSPasteboard.general
    private(set) var isReady = false
    private var document: Document?
    private let bridge = PageBridge(page: ResourceScheme.documentURL)

    public init() {
        webView = TranscriptWebView.make(webRoot: ResourceLocator.webRoot, bridge: bridge)
        bridge.controller = self
        load()
    }

    public func show(_ document: Document) {
        guard document != self.document else { return }
        self.document = document
        if isReady { send() }
    }

    private func load() { webView.load(URLRequest(url: ResourceScheme.documentURL)) }

    private struct Payload: Encodable {
        var path: String
        var directory: String
        var home: String
        var text: String
        var isMarkdown: Bool
        var language: String
        var line: Int?
    }

    private func send() {
        guard let document else { return }
        let url = URL(filePath: document.path)
        let name = url.lastPathComponent.lowercased()
        send("window.documentPage.show(payload)", Payload(
            path: document.path, directory: url.deletingLastPathComponent().path(percentEncoded: false),
            home: NSHomeDirectory(), text: document.text, isMarkdown: document.isMarkdown,
            // Highlight.js knows languages by their usual extensions, and these files by name.
            language: url.pathExtension.isEmpty ? name : url.pathExtension.lowercased(), line: document.line
        ))
    }

    /// Values travel as arguments, never as part of the script.
    private func send(_ script: String, _ payload: some Encodable) {
        guard let data = try? JSONEncoder().encode(payload) else { return }
        webView.callAsyncJavaScript(
            script, arguments: ["payload": String(decoding: data, as: UTF8.self)], in: nil, in: .page,
            completionHandler: nil
        )
    }

    // MARK: PageOwner

    func receive(_ message: PageMessage) {
        switch message {
        case .ready:
            isReady = true
            send("window.documentPage.setStyle(payload)", style)
            send()
        case .openURL(let url):
            onAction?(.openURL(url))
        case .openFile(let path, let line):
            let directory = document.map { URL(filePath: $0.path).deletingLastPathComponent().path(percentEncoded: false) }
            guard let resolved = PageMessage.absolutePath(path, in: directory) else { return }
            onAction?(.openFile(path: resolved, line: line))
        case .copy(let text):
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        case .openSubagent:
            break
        }
    }

    func pageFailed() {}

    func pageTerminated() {
        isReady = false
        load()
    }
}
