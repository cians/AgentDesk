import AgentCore
import AppKit
import WebKit

/// Feeds the web transcript. One controller per window; the web view is reused across sessions.
///
/// The controller holds the authoritative copy of what is shown, so the page can be (re)built from
/// it at any time: before it has finished loading, and after its web process died.
@MainActor
public final class TranscriptController: PageOwner {
    public var onAction: ((TranscriptAction) -> Void)?

    public var style = TranscriptStyle() {
        didSet { if style != oldValue, isReady { sendStyle() } }
    }

    let webView: TranscriptWebView
    /// Where "copy" puts text; tests substitute their own.
    var pasteboard = NSPasteboard.general
    private(set) var isReady = false

    /// The shortest time between two updates sent to the page: at most 30 per second.
    private static let frame = Duration.milliseconds(34)

    private var buffer = TranscriptBuffer()
    private var sessionID: String?
    private var workingDirectory: String?
    private var runningSince: Date?
    /// Changes with every `show`, so the page can drop updates meant for an earlier transcript.
    private var generation = 0

    private var pending = PendingChanges()
    private var flushTask: Task<Void, Never>?
    private var lastFlush = ContinuousClock.now - .seconds(1)
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []
    private var loadFailed = false
    private let bridge = PageBridge(page: ResourceScheme.indexURL)
    private let webRoot: URL?

    public convenience init() {
        self.init(webRoot: ResourceLocator.webRoot)
    }

    init(webRoot: URL?) {
        self.webRoot = webRoot
        webView = TranscriptWebView.make(webRoot: webRoot, bridge: bridge)
        bridge.controller = self
        load()
    }

    /// Replaces the whole transcript and scrolls to the end.
    /// - Parameters:
    ///   - workingDirectory: Resolves relative file references and shortens displayed paths.
    ///   - runningSince: Start of the running turn; `nil` when idle.
    public func show(
        _ items: [TranscriptItem], sessionID: String, workingDirectory: String?, runningSince: Date? = nil
    ) {
        reset(items, sessionID: sessionID, workingDirectory: workingDirectory, runningSince: runningSince)
    }

    /// What is shown, or about to be.
    var items: [TranscriptItem] { buffer.items }

    /// Inserts the item, or replaces the one with the same ID.
    public func upsert(_ item: TranscriptItem) {
        buffer.upsert(item)
        pending.replace(item.id)
        scheduleFlush()
    }

    /// Appends streamed text to an `assistant`, `reasoning` or `tool` item.
    public func append(_ delta: String, to itemID: String) {
        switch buffer[itemID]?.content {
        case .assistant, .reasoning, .tool:
            buffer.append(delta, to: itemID)
            pending.append(delta, to: itemID)
            scheduleFlush()
        default:
            // Unknown items belong to a transcript that is no longer shown.
            break
        }
    }

    /// Shows or hides the "working" indicator at the end of the transcript.
    public func setRunning(since start: Date?) {
        guard start != runningSince else { return }
        runningSince = start
        pending.runningChanged = true
        scheduleFlush()
    }

    public func clear() {
        reset([], sessionID: nil, workingDirectory: nil, runningSince: nil)
    }

    public func scrollToBottom() {
        flush()
        if isReady { run("window.transcript.scrollToBottom()") }
    }

    /// Renders the visible part of the transcript. Used by automated UI checks.
    public func snapshot() async -> NSImage? {
        guard await settle(), !webView.bounds.isEmpty else { return nil }
        return try? await webView.takeSnapshot(configuration: nil)
    }

    /// Waits until everything received so far is on screen. `false` when the page cannot be loaded.
    @discardableResult
    func settle() async -> Bool {
        if !isReady, !loadFailed {
            await withCheckedContinuation { readyWaiters.append($0) }
        }
        guard isReady else { return false }
        flush()
        _ = try? await webView.callAsyncJavaScript("await window.transcript.settle()", contentWorld: .page)
        return true
    }

    // MARK: - Page lifecycle

    private func load() {
        guard webRoot != nil else {
            pageFailed()
            return
        }
        loadFailed = false
        webView.load(URLRequest(url: ResourceScheme.indexURL))
    }

    func pageBecameReady() {
        isReady = true
        sendStyle()
        sendSnapshot()
        resumeWaiters()
    }

    func pageFailed() {
        loadFailed = true
        resumeWaiters()
    }

    /// The web process died and took the page with it.
    func pageTerminated() {
        isReady = false
        load()
    }

    private func resumeWaiters() {
        let waiters = readyWaiters
        readyWaiters = []
        waiters.forEach { $0.resume() }
    }

    func receive(_ message: PageMessage) {
        switch message {
        case .ready:
            pageBecameReady()
        case .openURL(let url):
            onAction?(.openURL(url))
        case .openFile(let path, let line):
            guard let resolved = PageMessage.absolutePath(path, in: workingDirectory) else { return }
            onAction?(.openFile(path: resolved, line: line))
        case .openSubagent(let id):
            onAction?(.openSubagent(id: id))
        case .copy(let text):
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }

    // MARK: - Sending

    private func reset(_ items: [TranscriptItem], sessionID: String?, workingDirectory: String?, runningSince: Date?) {
        generation += 1
        buffer = TranscriptBuffer(items)
        self.sessionID = sessionID
        self.workingDirectory = workingDirectory
        self.runningSince = runningSince
        sendSnapshot()
    }

    private func sendStyle() {
        send("window.transcript.setStyle(payload)", style)
    }

    private func sendSnapshot() {
        flushTask?.cancel()
        flushTask = nil
        pending = PendingChanges()
        guard isReady else { return }
        send("window.transcript.show(payload)", PageSnapshot(
            generation: generation, sessionID: sessionID, workingDirectory: workingDirectory,
            home: NSHomeDirectory(), runningSince: runningSince, items: buffer.items
        ))
    }

    /// Coalesces changes so that streaming does not flood the page.
    private func scheduleFlush() {
        guard isReady, flushTask == nil else { return }
        let wait = Self.frame - (ContinuousClock.now - lastFlush)
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: max(.zero, wait))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard isReady, !pending.isEmpty else { return }
        lastFlush = .now
        let update = PageUpdate(
            generation: generation,
            operations: pending.operations(in: buffer),
            running: pending.runningChanged ? PageUpdate.Running(since: runningSince) : nil
        )
        pending = PendingChanges()
        send("window.transcript.update(payload)", update)
    }

    /// Values travel as arguments, never as part of the script.
    private func send(_ script: String, _ payload: some Encodable) {
        guard let data = try? TranscriptItem.makeEncoder().encode(payload) else { return }
        run(script, arguments: ["payload": String(decoding: data, as: UTF8.self)])
    }

    /// Calls are delivered to the page in the order they are made.
    private func run(_ script: String, arguments: [String: Any] = [:]) {
        webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page, completionHandler: nil)
    }
}
