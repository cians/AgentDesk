import AgentCore
import Foundation

/// The sidebar's data: sessions of all providers merged, titled, filtered and grouped.
public struct SidebarContent: Sendable, Hashable {
    public struct Row: Identifiable, Sendable, Hashable {
        public var session: SessionSummary
        /// User title if there is one, otherwise the client's.
        public var title: String
        public var isPinned: Bool
        public var isUnread: Bool
        /// Owning project, or `nil`.
        public var projectPath: String?

        public var id: SessionKey { session.key }
    }

    public struct Project: Identifiable, Sendable, Hashable {
        public var path: String
        /// Directory name, extended with parent components while names collide.
        public var name: String
        public var isCollapsed: Bool
        /// Newest first.
        public var rows: [Row]

        public var id: String { path }
    }

    /// Pinned sessions from anywhere, newest first. They are not repeated below.
    public var pinned: [Row] = []
    /// Sorted by most recent activity; projects without sessions come last, by name.
    public var projects: [Project] = []
    /// Sessions without a project directory, newest first.
    public var unfiled: [Row] = []

    public init() {}

    /// - Parameters:
    ///   - query: Case- and diacritic-insensitive title/project filter; empty shows everything.
    ///   - selected: Never filtered out as "automated", so the open session cannot vanish.
    public static func build(
        sessions: [SessionSummary],
        state: LibraryState,
        resolver: ProjectResolver,
        query: String = "",
        selected: SessionKey? = nil
    ) -> SidebarContent {
        SidebarContent()
    }
}
