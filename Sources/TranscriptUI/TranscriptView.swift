import AgentCore
import AppKit
import SwiftUI

public enum TranscriptAction: Sendable, Hashable {
    case openURL(URL)
    /// A file reference was clicked. `path` is absolute.
    case openFile(path: String, line: Int?)
    /// A sub-agent of a tool call was clicked.
    case openSubagent(id: String)
}

/// Feeds the web transcript. One controller per window; the web view is reused across sessions.
@MainActor
public final class TranscriptController {
    public var onAction: ((TranscriptAction) -> Void)?

    public init() {}

    /// Replaces the whole transcript and scrolls to the end.
    /// - Parameters:
    ///   - workingDirectory: Resolves relative file references and shortens displayed paths.
    ///   - runningSince: Start of the running turn; `nil` when idle.
    public func show(
        _ items: [TranscriptItem], sessionID: String, workingDirectory: String?, runningSince: Date? = nil
    ) {}

    /// Inserts the item, or replaces the one with the same ID.
    public func upsert(_ item: TranscriptItem) {}

    /// Appends streamed text to an `assistant`, `reasoning` or `tool` item.
    public func append(_ delta: String, to itemID: String) {}

    /// Shows or hides the "working" indicator at the end of the transcript.
    public func setRunning(since start: Date?) {}

    public func clear() {}

    public func scrollToBottom() {}

    /// Renders the visible part of the transcript. Used by automated UI checks.
    public func snapshot() async -> NSImage? { nil }
}

public struct TranscriptView: View {
    private let controller: TranscriptController

    public init(controller: TranscriptController) {
        self.controller = controller
    }

    public var body: some View { Color.clear }
}
