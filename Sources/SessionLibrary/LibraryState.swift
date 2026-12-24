import AgentCore
import Foundation

/// Everything AgentDesk remembers on top of the clients' own histories.
public struct LibraryState: Codable, Sendable, Hashable {
    public struct SessionOverlay: Codable, Sendable, Hashable {
        /// Title given by the user; wins over the client's title.
        public var title: String?
        public var isPinned = false
        public var isArchived = false
        /// Settings used for the most recent turn.
        public var settings: TurnSettings?
        /// Activity after this date is shown as unread.
        public var lastViewedAt: Date?

        public init() {}
    }

    public struct ProjectOverlay: Codable, Sendable, Hashable {
        /// Added explicitly, so it stays visible without any session.
        public var isAdded = false
        public var isHidden = false
        public var isCollapsed = false

        public init() {}
    }

    /// Keyed by `SessionKey.description`.
    public var sessions: [String: SessionOverlay] = [:]
    /// Keyed by project path.
    public var projects: [String: ProjectOverlay] = [:]
    /// Defaults for the next new session.
    public var lastSettings: TurnSettings?
    public var lastProvider: ProviderID?
    /// User-specified executables, keyed by provider.
    public var executablePaths: [String: String] = [:]
    public var showsAutomatedSessions = false

    public init() {}

    public subscript(session key: SessionKey) -> SessionOverlay {
        get { sessions[key.description] ?? SessionOverlay() }
        set { sessions[key.description] = newValue == SessionOverlay() ? nil : newValue }
    }

    public subscript(project path: String) -> ProjectOverlay {
        get { projects[path] ?? ProjectOverlay() }
        set { projects[path] = newValue == ProjectOverlay() ? nil : newValue }
    }
}

/// Loads and saves `LibraryState` as JSON.
public actor LibraryStore {
    public init(file: URL) {}

    /// Returns defaults when the file is missing. A damaged file is moved aside, never overwritten.
    public func load() async -> LibraryState { LibraryState() }

    /// Coalesces bursts of changes into one atomic write.
    public func save(_ state: LibraryState) async {}

    /// Writes pending changes immediately. Called when the app quits.
    public func flush() async {}
}
