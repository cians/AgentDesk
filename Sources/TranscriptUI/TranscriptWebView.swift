import AppKit
import WebKit

/// The web view, locked down: nothing persists, nothing navigates, nothing leaves the machine.
final class TranscriptWebView: WKWebView {
    static let messageHandlerName = "agentdesk"

    /// The context menu entries that make sense in a transcript; reload, back and the like go.
    private static let menuIdentifiers: Set<String> = [
        "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierLookUp", "WKMenuItemIdentifierTranslate",
    ]

    static func make(webRoot: URL?, bridge: PageBridge) -> TranscriptWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.tabFocusesLinks = true
        configuration.setURLSchemeHandler(ResourceScheme(webRoot: webRoot), forURLScheme: ResourceScheme.name)
        configuration.userContentController.add(bridge, name: messageHandlerName)

        let webView = TranscriptWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = bridge
        webView.uiDelegate = bridge
        webView.allowsLinkPreview = false
        // Lets the native window colour show through. WKWebView has no public property for this on macOS.
        webView.setValue(false, forKey: "drawsBackground")
        // Dropped files belong to the views around the transcript.
        webView.unregisterDraggedTypes()
        #if DEBUG
        webView.isInspectable = true
        #endif
        return webView
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        Self.prune(menu)
    }

    static func prune(_ menu: NSMenu) {
        for item in menu.items where !menuIdentifiers.contains(item.identifier?.rawValue ?? "") {
            menu.removeItem(item)
        }
    }
}

/// What a page tells the object that feeds it.
@MainActor
protocol PageOwner: AnyObject {
    var isReady: Bool { get }
    func receive(_ message: PageMessage)
    func pageFailed()
    func pageTerminated()
}

/// Receives the page's messages and navigation requests. Separate from the controller because
/// WebKit retains message handlers.
final class PageBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    weak var controller: (any PageOwner)?
    private let page: URL

    init(page: URL) { self.page = page }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == ResourceScheme.name,
              let decoded = PageMessage(body: message.body)
        else { return }
        controller?.receive(decoded)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        // The only navigation ever allowed is the app loading its own page.
        let isOwnPage = action.request.url == page
            && action.targetFrame?.isMainFrame == true
            && action.navigationType == .other
        decisionHandler(isOwnPage ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        // Once the page is up, failures are only the policy above refusing to leave it.
        if controller?.isReady == false { controller?.pageFailed() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        controller?.pageTerminated()
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }
}
