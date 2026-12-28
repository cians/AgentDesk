import PDFKit
import QuickLookUI
import SwiftUI
import TranscriptUI
import WebKit

/// Right-hand side panel with a file the conversation refers to.
struct DocumentPanelView: View {
    @Environment(AppModel.self) private var app
    @Bindable var panel: DocumentPanel
    /// Set when the panel covers the sub-agents'.
    let onBack: (() -> Void)?
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.background)
        .task(id: panel.request) { await panel.watch() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let onBack {
                Button("返回", systemImage: "chevron.left", action: onBack)
                    .labelStyle(.iconOnly).buttonStyle(.quietIcon).help("返回子 Agent")
            }
            title
            Spacer(minLength: 0)
            if panel.kind == .markdown || panel.kind == .html {
                Button("源代码", systemImage: "chevron.left.forwardslash.chevron.right") { panel.showsSource.toggle() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(QuietButtonStyle(
                        padding: EdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 5), isActive: panel.showsSource
                    ))
                    .help(panel.showsSource ? "显示排版后的样子" : "显示源代码")
            }
            if let document = panel.current {
                Menu("更多", systemImage: "ellipsis") {
                    Button("用默认应用打开") { LinkOpener.openFile(at: document.path) }
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([document.url]) }
                    Divider()
                    Button("拷贝路径") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(document.path, forType: .string)
                    }
                }
                .labelStyle(.iconOnly).menuStyle(.button).menuIndicator(.hidden).buttonStyle(.quietIcon).fixedSize()
            }
            Button("关闭侧栏", systemImage: "xmark", action: onClose)
                .labelStyle(.iconOnly).buttonStyle(.quietIcon).help("关闭侧栏")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    @ViewBuilder private var title: some View {
        if panel.documents.count > 1 {
            Menu {
                ForEach(panel.documents) { document in
                    Button { panel.open(document.path, line: document.line) } label: {
                        Text(document.name)
                        Text(document.path.abbreviatingHome)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    name
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                }
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.quiet)
        } else {
            name.padding(.leading, 4)
        }
    }

    private var name: some View {
        Text(panel.current?.name ?? "").font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            .help(panel.current?.path.abbreviatingHome ?? "")
    }

    @ViewBuilder private var content: some View {
        switch panel.content {
        case .loading:
            ProgressView().controlSize(.small)
        case .text(let text, let isMarkdown):
            if let document = panel.current {
                DocumentTextView(controller: app.documentController)
                    .onChange(of: [AnyHashable(panel.request), AnyHashable(panel.version), AnyHashable(document.line)], initial: true) {
                        app.documentController.show(DocumentController.Document(
                            path: document.path, text: text, isMarkdown: isMarkdown, line: document.line
                        ))
                    }
            }
        case .html:
            if let document = panel.current { StaticPage(file: document.url, version: panel.version) }
        case .pdf:
            if let document = panel.current { PDFPages(file: document.url, version: panel.version) }
        case .preview:
            if let document = panel.current { QuickLookView(file: document.url, version: panel.version) }
        case .unavailable(let reason, let canOpen):
            ContentUnavailableView {
                Label(reason, systemImage: "doc")
            } description: {
                Text(panel.current?.path.abbreviatingHome ?? "")
            } actions: {
                if canOpen, let document = panel.current {
                    Button("用默认应用打开") { LinkOpener.openFile(at: document.path) }
                }
            }
        }
    }
}

private struct PDFPages: NSViewRepresentable {
    let file: URL
    let version: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.backgroundColor = .clear
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        let shown = [AnyHashable(file), AnyHashable(version)]
        guard context.coordinator.shown != shown else { return }
        let page = context.coordinator.shown.first == shown.first
            ? view.currentPage.flatMap { view.document?.index(for: $0) } : nil
        context.coordinator.shown = shown
        view.document = PDFDocument(url: file)
        if let page, let page = view.document?.page(at: page) { view.go(to: page) }
    }

    final class Coordinator: NSObject, PDFViewDelegate {
        var shown: [AnyHashable] = []

        func pdfViewWillClick(onLink sender: PDFView, with url: URL) { LinkOpener.open(url) }
    }
}

private struct QuickLookView: NSViewRepresentable {
    let file: URL
    let version: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.autostarts = false
        view.shouldCloseWithWindow = false
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? QLPreviewView else { return }
        if context.coordinator.file != file {
            view.previewItem = file as NSURL
        } else if context.coordinator.version != version {
            view.refreshPreviewItem()
        }
        (context.coordinator.file, context.coordinator.version) = (file, version)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        (view as? QLPreviewView)?.close()
    }

    final class Coordinator {
        var file: URL?
        var version = 0
    }
}

/// An HTML file without its scripts. Models write these pages, so nothing in them may run here, and
/// links open in the browser.
private struct StaticPage: NSViewRepresentable {
    let file: URL
    let version: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        guard context.coordinator.shown != [AnyHashable(file), AnyHashable(version)] else { return }
        context.coordinator.shown = [AnyHashable(file), AnyHashable(version)]
        view.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var shown: [AnyHashable] = []

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard action.navigationType == .linkActivated, let url = action.request.url else {
                // Anything else is the file itself, or a page that tries to lead away from it.
                decisionHandler(action.request.url?.isFileURL == true ? .allow : .cancel)
                return
            }
            let isAnchor = url.isFileURL && url.fragment() != nil && url.path() == webView.url?.path()
            decisionHandler(isAnchor ? .allow : .cancel)
            if !isAnchor { LinkOpener.open(url) }
        }
    }
}
