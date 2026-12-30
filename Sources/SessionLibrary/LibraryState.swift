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

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            title = values.lenient(String.self, .title)
            isPinned = values.lenient(Bool.self, .isPinned) ?? false
            isArchived = values.lenient(Bool.self, .isArchived) ?? false
            settings = values.lenient(TurnSettings.self, .settings)
            lastViewedAt = values.lenient(Date.self, .lastViewedAt)
        }
    }

    public struct ProjectOverlay: Codable, Sendable, Hashable {
        /// Added explicitly, so it stays visible without any session.
        public var isAdded = false
        public var isHidden = false
        /// `nil` until the user folds or unfolds the project; then only recent projects are open.
        public var isCollapsed: Bool?

        public init() {}

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            isAdded = values.lenient(Bool.self, .isAdded) ?? false
            isHidden = values.lenient(Bool.self, .isHidden) ?? false
            isCollapsed = values.lenient(Bool.self, .isCollapsed)
        }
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
    /// One list of all sessions by their latest activity instead of a list per project.
    public var sortsSidebarByActivity = false
    /// The only client whose sessions the sidebar lists; `nil` lists all.
    public var sidebarProvider: ProviderID?
    public var appearance = Appearance()
    /// How new sessions, and those never used here before, start out.
    public var defaultPermissionMode = PermissionMode.auto
    /// Whether agents get tools to read, start, answer and watch other sessions.
    public var allowsSessionTools = true
    public var sessionToolLimits = SessionToolLimits()

    public init() {}

    /// Values this version cannot read cost only the entry or field holding them. A table of the
    /// wrong shape throws instead, so that the store keeps the file rather than saving over it.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sessions = try values.entries(SessionOverlay.self, .sessions).filter { $0.value != SessionOverlay() }
        projects = try values.entries(ProjectOverlay.self, .projects).filter { $0.value != ProjectOverlay() }
        lastSettings = values.lenient(TurnSettings.self, .lastSettings)
        lastProvider = values.lenient(ProviderID.self, .lastProvider)
        executablePaths = try values.entries(String.self, .executablePaths)
        showsAutomatedSessions = values.lenient(Bool.self, .showsAutomatedSessions) ?? false
        sortsSidebarByActivity = values.lenient(Bool.self, .sortsSidebarByActivity) ?? false
        sidebarProvider = values.lenient(ProviderID.self, .sidebarProvider)
        appearance = values.lenient(Appearance.self, .appearance) ?? Appearance()
        defaultPermissionMode = values.lenient(PermissionMode.self, .defaultPermissionMode) ?? .auto
        allowsSessionTools = values.lenient(Bool.self, .allowsSessionTools) ?? true
        sessionToolLimits = values.lenient(SessionToolLimits.self, .sessionToolLimits) ?? SessionToolLimits()
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(sessions.filter { $0.value != SessionOverlay() }, forKey: .sessions)
        try values.encode(projects.filter { $0.value != ProjectOverlay() }, forKey: .projects)
        try values.encodeIfPresent(lastSettings, forKey: .lastSettings)
        try values.encodeIfPresent(lastProvider, forKey: .lastProvider)
        try values.encode(executablePaths, forKey: .executablePaths)
        try values.encode(showsAutomatedSessions, forKey: .showsAutomatedSessions)
        try values.encode(sortsSidebarByActivity, forKey: .sortsSidebarByActivity)
        try values.encodeIfPresent(sidebarProvider, forKey: .sidebarProvider)
        try values.encode(appearance, forKey: .appearance)
        try values.encode(defaultPermissionMode, forKey: .defaultPermissionMode)
        try values.encode(allowsSessionTools, forKey: .allowsSessionTools)
        try values.encode(sessionToolLimits, forKey: .sessionToolLimits)
    }

    private enum CodingKeys: String, CodingKey {
        case sessions, projects, lastSettings, lastProvider, executablePaths, showsAutomatedSessions
        case appearance, defaultPermissionMode, sortsSidebarByActivity, sidebarProvider, allowsSessionTools
        case sessionToolLimits
    }

    public subscript(session key: SessionKey) -> SessionOverlay {
        get { sessions[key.description] ?? SessionOverlay() }
        set { sessions[key.description] = newValue == SessionOverlay() ? nil : newValue }
    }

    public subscript(project path: String) -> ProjectOverlay {
        get { projects[path] ?? ProjectOverlay() }
        set { projects[path] = newValue == ProjectOverlay() ? nil : newValue }
    }
}

/// Decodes to `nil` instead of failing, so that one bad table entry does not fail the table.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: any Decoder) throws {
        value = try? Value(from: decoder)
    }
}

private extension KeyedDecodingContainer {
    func lenient<Value: Decodable>(_ type: Value.Type, _ key: Key) -> Value? {
        try? decodeIfPresent(type, forKey: key)
    }

    func entries<Value: Decodable>(_ type: Value.Type, _ key: Key) throws -> [String: Value] {
        try decodeIfPresent([String: Lenient<Value>].self, forKey: key)?.compactMapValues(\.value) ?? [:]
    }
}
