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

        fileprivate func moved(to projectPath: String) -> Row {
            var row = self
            row.projectPath = projectPath
            return row
        }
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
    ///   - openProjects: How many of the most recent projects are unfolded unless the user decided.
    public static func build(
        sessions: [SessionSummary],
        state: LibraryState,
        resolver: ProjectResolver,
        query: String = "",
        selected: SessionKey? = nil,
        openProjects: Int = 4
    ) -> SidebarContent {
        let overlays = ProjectOverlays(state.projects)
        var content = SidebarContent()
        // Every project that exists, keyed by path, with its unpinned rows.
        var rowsByProject: [String: [Row]] = [:]
        for overlay in overlays.all where overlay.value.isAdded && !overlay.value.isHidden {
            rowsByProject[overlay.path] = []
        }

        // Few directories serve many sessions, so each is matched with its overlay only once.
        var matched: [String: (path: String, value: LibraryState.ProjectOverlay)] = [:]
        for session in newestByKey(sessions) {
            let overlay = state[session: session.key]
            if overlay.isArchived { continue }
            if session.isAutomated, !state.showsAutomatedSessions, !overlay.isPinned, session.key != selected {
                continue
            }

            var projectPath: String?
            if let resolved = resolver.projectPath(for: session.directory) {
                let project = matched[resolved] ?? overlays.find(resolved)
                matched[resolved] = project
                if project.value.isHidden { continue }
                projectPath = project.path
            }

            let row = Row(
                session: session,
                title: overlay.title ?? session.title,
                isPinned: overlay.isPinned,
                isUnread: session.key != selected
                    && overlay.lastViewedAt.map { session.updatedAt > $0 } == true,
                projectPath: projectPath
            )
            if let projectPath {
                // A pinned row still makes its project known, for naming and searching.
                rowsByProject[projectPath, default: []].append(contentsOf: row.isPinned ? [] : [row])
            }
            if row.isPinned {
                content.pinned.append(row)
            } else if projectPath == nil {
                content.unfiled.append(row)
            }
        }

        let owners = enclosingProjects(
            of: Array(rowsByProject.keys),
            isRepository: resolver.isRepository,
            isIndependent: { overlays.find($0).value.isAdded }
        )
        for (path, owner) in owners {
            let moved = (rowsByProject.removeValue(forKey: path) ?? []).map { $0.moved(to: owner) }
            rowsByProject[owner, default: []] += moved
        }
        content.pinned = content.pinned.map { row in
            row.projectPath.flatMap { owners[$0] }.map(row.moved) ?? row
        }

        let names = displayNames(for: Array(rowsByProject.keys))
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        func matches(_ row: Row) -> Bool {
            terms.allSatisfy { term in
                contains(row.title, term) || row.projectPath.flatMap { names[$0] }.map { contains($0, term) } == true
            }
        }
        func arranged(_ rows: [Row]) -> [Row] {
            (terms.isEmpty ? rows : rows.filter(matches)).sorted(by: isNewer)
        }

        content.pinned = arranged(content.pinned)
        content.unfiled = arranged(content.unfiled)
        content.projects = rowsByProject.compactMap { path, rows in
            let overlay = overlays.find(path).value
            let shown = arranged(rows)
            if shown.isEmpty, !overlay.isAdded || !terms.isEmpty { return nil }
            return Project(
                path: path,
                name: names[path] ?? path,
                isCollapsed: terms.isEmpty && overlay.isCollapsed == true,
                rows: shown
            )
        }
        .sorted(by: precedes)
        if terms.isEmpty {
            for index in content.projects.indices.dropFirst(openProjects) {
                let project = content.projects[index]
                guard overlays.find(project.path).value.isCollapsed == nil,
                      !project.rows.contains(where: { $0.id == selected })
                else { continue }
                content.projects[index].isCollapsed = true
            }
        }
        return content
    }

    /// Without Git, every sub-directory an agent was started in would become a project of its own.
    /// Such directories belong to the project around them, unless the user added them.
    ///
    /// Directories that hold repositories, like `~/Projects`, are places where projects live and
    /// not projects around them, even if somebody once started an agent there.
    private static func enclosingProjects(
        of paths: [String], isRepository: (String) -> Bool, isIndependent: (String) -> Bool
    ) -> [String: String] {
        let sorted = paths.compactMap { path in DirectoryPath(path).map { (path, $0) } }
            .sorted { $0.1.folded.count < $1.1.folded.count }
        var pathsByKey: [[String]: String] = [:]
        for (path, directory) in sorted { pathsByKey[directory.folded] = path }

        func enclosing(_ directory: DirectoryPath) -> String? {
            var components = directory.folded
            while components.count > 1 {
                components.removeLast()
                if let path = pathsByKey[components] { return path }
            }
            return nil
        }

        var parents: [String: String] = [:]
        var children: [String: Set<String>] = [:]
        var containers: Set<String> = []
        for (path, directory) in sorted {
            guard let parent = enclosing(directory) else { continue }
            parents[path] = parent
            let depth = DirectoryPath(parent)?.folded.count ?? 0
            children[parent, default: []].insert(directory.folded[depth])
            if isRepository(path) { containers.insert(parent) }
        }
        for (parent, names) in children where names.count > 5 { containers.insert(parent) }

        var owners: [String: String] = [:]
        for (path, _) in sorted {
            guard let parent = parents[path], !containers.contains(parent), !isIndependent(path),
                  !isRepository(path)
            else { continue }
            owners[path] = owners[parent] ?? parent
        }
        return owners
    }

    private static func newestByKey(_ sessions: [SessionSummary]) -> [SessionSummary] {
        var unique: [SessionSummary] = []
        unique.reserveCapacity(sessions.count)
        var positions: [SessionKey: Int] = Dictionary(minimumCapacity: sessions.count)
        for session in sessions {
            if let position = positions[session.key] {
                if session.updatedAt > unique[position].updatedAt { unique[position] = session }
            } else {
                positions[session.key] = unique.count
                unique.append(session)
            }
        }
        return unique
    }

    /// The last path component, extended by parents for projects whose names would be equal.
    private static func displayNames(for paths: [String]) -> [String: String] {
        let components = paths.map { $0.split(separator: "/") }
        var depths = Array(repeating: 1, count: paths.count)
        func name(_ index: Int) -> String {
            components[index].suffix(depths[index]).joined(separator: "/")
        }

        var extended = true
        while extended {
            extended = false
            let collisions = Dictionary(grouping: paths.indices) { name($0).lowercased() }.values
            for group in collisions where group.count > 1 {
                for index in group where depths[index] < components[index].count {
                    depths[index] += 1
                    extended = true
                }
            }
        }
        return Dictionary(uniqueKeysWithValues: paths.indices.map { (paths[$0], name($0)) })
    }

    private static func contains(_ text: String, _ term: String) -> Bool {
        text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
    }

    private static func isNewer(_ lhs: Row, than rhs: Row) -> Bool {
        let (a, b) = (lhs.session, rhs.session)
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return (a.key.provider.rawValue, a.key.id) < (b.key.provider.rawValue, b.key.id)
    }

    private static func precedes(_ lhs: Project, _ rhs: Project) -> Bool {
        let (a, b) = (lhs.rows.first?.session.updatedAt, rhs.rows.first?.session.updatedAt)
        if a != b {
            guard let a else { return false }
            guard let b else { return true }
            return a > b
        }
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.path < rhs.path : order == .orderedAscending
    }
}

/// Project overlays looked up the way the file system compares paths.
private struct ProjectOverlays {
    typealias Entry = (path: String, value: LibraryState.ProjectOverlay)

    private var entries: [String: Entry] = [:]

    var all: some Collection<Entry> { entries.values }

    init(_ projects: [String: LibraryState.ProjectOverlay]) {
        // Two spellings of one project can both be stored. The one the user added most recently
        // is the visible one; otherwise any stable choice will do.
        let preferred = projects.sorted { lhs, rhs in
            let (a, b) = (lhs.value.isAdded && !lhs.value.isHidden, rhs.value.isAdded && !rhs.value.isHidden)
            return a == b ? lhs.key < rhs.key : a
        }
        for (path, value) in preferred {
            let key = Self.key(path)
            if entries[key] == nil { entries[key] = (path, value) }
        }
    }

    /// The stored spelling wins, so that changes the UI makes to `Project.path` hit the same entry.
    func find(_ path: String) -> Entry {
        entries[Self.key(path)] ?? (path, LibraryState.ProjectOverlay())
    }

    private static func key(_ path: String) -> String {
        DirectoryPath(path)?.folded.joined(separator: "/") ?? path
    }
}
