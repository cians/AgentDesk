import AppKit
import SwiftUI
import WebKit

public enum TranscriptAction: Sendable, Hashable {
    case openURL(URL)
    /// A file reference was clicked. `path` is absolute.
    case openFile(path: String, line: Int?)
    /// A sub-agent of a tool call was clicked.
    case openSubagent(id: String)
}

public struct TranscriptView: View {
    private let controller: TranscriptController

    public init(controller: TranscriptController) {
        self.controller = controller
    }

    public var body: some View {
        WebViewHost(webView: controller.webView)
    }
}

/// A text file shown by a `DocumentController`.
public struct DocumentTextView: View {
    private let controller: DocumentController

    public init(controller: DocumentController) {
        self.controller = controller
    }

    public var body: some View {
        WebViewHost(webView: controller.webView)
    }
}

/// Lends the controller's single web view to whichever container SwiftUI currently shows.
private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        attach(to: container)
    }

    private func attach(to container: NSView) {
        guard webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}
