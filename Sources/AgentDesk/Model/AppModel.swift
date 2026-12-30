import AgentCore
import AppKit
import APIProvider
import Foundation
import Observation
import SessionLibrary
import TranscriptUI

/// Root of the app's state: providers, sidebar, navigation and open conversations.
@Observable
final class AppModel {
    enum Selection: Hashable {
        /// The new-session page. `project == nil` starts a session without a directory.
        case newSession(project: String?)
        case session(SessionKey)
    }

    let paths: AppPaths
    let catalog: ModelCatalog
    let transcriptController = TranscriptController()
    /// Shows the selected sub-agent in the side panel.
    let subagentTranscriptController = TranscriptController()
    /// Shows a text file in the side panel. Created when first needed, as it costs a process.
    @ObservationIgnored private(set) lazy var documentController = {
        let controller = DocumentController()
        controller.style = TranscriptStyle(library.appearance)
        controller.onAction = { [weak self] in self?.perform($0, isInPanel: true) }
        hasDocumentController = true
        return controller
    }()
    @ObservationIgnored private var hasDocumentController = false
    let apiProvider: APIProvider

    private(set) var providers: [any AgentProvider]
    private(set) var library: LibraryState
    private(set) var sidebar = SidebarContent()
    private(set) var isRefreshing = false
    private(set) var selection: Selection = .newSession(project: nil)
    /// Conversations opened during this launch, by session.
    private(set) var conversations: [SessionKey: Conversation] = [:]
    /// The visible conversation while its session is still being created.
    private(set) var startingConversation: Conversation?
    /// Every conversation without a session yet, including those the user has navigated away from.
    private var pendingConversations: [Conversation] = []
    var searchText = "" { didSet { rebuildSidebar() } }
    /// Model, effort and permission mode of the next new session.
    var newSessionSettings = TurnSettings()
    var newSessionProvider = ProviderID.claude
    var newSessionDraft = Draft()
    /// Counts explicit requests to start typing, e.g. ⌘N on the new-session page itself.
    private(set) var focusRequests = 0
    /// A problem that does not belong to a conversation.
    var alert: String?

    @ObservationIgnored private var sessions: [ProviderID: [SessionSummary]] = [:]
    /// Sessions created here that the client may not list yet.
    @ObservationIgnored private var ownSessions: [SessionKey: SessionSummary] = [:]
    /// What agents can do in other sessions than their own.
    @ObservationIgnored private(set) lazy var sessionTools = SessionTools(app: self)
    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let resolver: ProjectResolver
    @ObservationIgnored private let makeProviders: (LibraryState) -> [any AgentProvider]
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var isActive = true
    @ObservationIgnored private var sidebarTask: Task<Void, Never>?
    /// Replaced providers that still have work to finish.
    @ObservationIgnored private var retiredProviders: [any AgentProvider] = []

    /// - Parameter makeProviders: Creates the CLI-backed providers; called again when the user
    ///   changes an executable path.
    init(
        paths: AppPaths,
        library: LibraryState,
        store: LibraryStore,
        apiProvider: APIProvider,
        makeProviders: @escaping (LibraryState) -> [any AgentProvider]
    ) {
        self.paths = paths
        self.library = library
        self.store = store
        self.apiProvider = apiProvider
        self.makeProviders = makeProviders
        providers = makeProviders(library) + [apiProvider]
        resolver = ProjectResolver(workspacesRoot: paths.workspaces.path)
        let cache = LaunchCache.load(from: paths.snapshotCache)
        sessions = cache.sessions
        catalog = ModelCatalog(cachedModels: cache.models)
        newSessionSettings = library.lastSettings ?? TurnSettings()
        // One session with full access must not make it the rule.
        newSessionSettings.permissionMode = library.defaultPermissionMode
        newSessionProvider = library.lastProvider ?? .claude
        rebuildSidebar()
        applyAppearance()
    }

    func provider(_ id: ProviderID) -> any AgentProvider {
        // Every ProviderID is constructed in `init`.
        providers.first { $0.id == id }!
    }

    // MARK: Loading

    func start() async {
        await withTaskGroup { group in
            for provider in providers { group.addTask { await self.catalog.load(provider, refresh: false) } }
            group.addTask { await self.refreshSessions() }
        }
        adoptAvailableModel()
        saveLaunchCache()
    }

    /// Rereads the clients' session lists.
    func refreshSessions(of ids: Set<ProviderID>? = nil) async {
        if ids == nil {
            guard !isRefreshing else { return }
            isRefreshing = true
        }
        defer { if ids == nil { isRefreshing = false } }
        lastRefresh = .now
        await withTaskGroup(of: (ProviderID, [SessionSummary]?).self) { group in
            for provider in providers where ids?.contains(provider.id) ?? true {
                group.addTask { (provider.id, try? await provider.sessions()) }
            }
            for await (id, list) in group {
                // Keep showing the previous list when a client cannot be queried right now.
                guard let list else { continue }
                sessions[id] = list
                for summary in list { ownSessions[summary.key] = nil }
                rebuildSidebar()
            }
        }
        if ids == nil { await refreshCurrentConversation() }
    }

    /// For readers of the lists who cannot wait for the user to come back to the app.
    func refreshSessionsIfStale() async {
        if lastRefresh.timeIntervalSinceNow < -10 { await refreshSessions() }
    }

    /// The user comes back from, or goes to, another app, where they may continue a session.
    func setActive(_ isActive: Bool) {
        self.isActive = isActive
        for conversation in allConversations { conversation.isAway = !isActive }
        guard isActive else { return }
        Task {
            // The open conversation first; the lists take longer.
            await refreshCurrentConversation()
            await refreshSessionsIfStale()
        }
    }

    func reloadModels(of id: ProviderID) async {
        await catalog.load(provider(id), refresh: true)
        adoptAvailableModel()
        saveLaunchCache()
    }

    /// If the selected conversation was continued in another front end, show the new messages.
    private func refreshCurrentConversation() async {
        guard let conversation = currentConversation, await conversation.refresh(), let key = conversation.key
        else { return }
        if currentConversation === conversation { updateLibrary { $0[session: key].lastViewedAt = .now } }
        // Its title and place in the sidebar may have changed as well.
        await refreshSessions(of: [key.provider])
    }

    private func saveLaunchCache() {
        var cache = LaunchCache(models: catalog.models)
        // Automated runs can number in the thousands and are hidden by default.
        cache.sessions = sessions.mapValues { list in Array(list.lazy.filter { !$0.isAutomated }.prefix(500)) }
        let file = paths.snapshotCache
        Task.detached(priority: .utility) { cache.save(to: file) }
    }

    // MARK: Sidebar

    var allSessions: [SessionSummary] { sessions.values.flatMap(\.self) + ownSessions.values }

    func summary(of key: SessionKey) -> SessionSummary? {
        sessions[key.provider]?.first { $0.key == key } ?? ownSessions[key]
    }

    private func rebuildSidebar() {
        let input = (allSessions, library, resolver, searchText, selectedKey)
        sidebarTask?.cancel()
        sidebarTask = Task {
            let content = await Task.detached(priority: .userInitiated) {
                SidebarContent.build(
                    sessions: input.0, state: input.1, resolver: input.2, query: input.3, selected: input.4
                )
            }.value
            if !Task.isCancelled { sidebar = content }
        }
    }

    func projectPath(for directory: String?) -> String? { resolver.projectPath(for: directory) }

    private func updateLibrary(_ change: (inout LibraryState) -> Void) {
        change(&library)
        rebuildSidebar()
        Task { [store, library] in await store.save(library) }
    }

    // MARK: Navigation

    var selectedKey: SessionKey? {
        if case .session(let key) = selection { key } else { nil }
    }

    var currentConversation: Conversation? {
        selectedKey.flatMap { conversations[$0] } ?? startingConversation
    }

    var newSessionProject: String? {
        if case .newSession(let project) = selection { project } else { nil }
    }

    func showNewSession(project: String? = nil) {
        focusRequests += 1
        leaveStartingConversation()
        selection = .newSession(project: project)
        currentConversationChanged()
    }

    func open(_ key: SessionKey) {
        guard selection != .session(key), summary(of: key) != nil else { return }
        leaveStartingConversation()
        selection = .session(key)
        updateLibrary { $0[session: key].lastViewedAt = .now }
        if let conversation = makeConversation(for: key) {
            Task { await conversation.loadHistory() }
        } else {
            // It may have been continued elsewhere while another conversation was visible.
            Task { await refreshCurrentConversation() }
        }
        currentConversationChanged()
    }

    /// - Returns: `nil` when the conversation exists already, or the session does not.
    private func makeConversation(for key: SessionKey, cappedAt limit: PermissionMode = .fullAccess) -> Conversation? {
        guard conversations[key] == nil, let summary = summary(of: key) else { return nil }
        var settings = initialSettings(for: summary)
        if library[session: key].settings == nil { settings.permissionMode = min(settings.permissionMode, limit) }
        let conversation = Conversation(
            existing: summary,
            agent: provider(key.provider),
            directory: summary.directory ?? NSHomeDirectory(),
            settings: settings
        )
        observe(conversation)
        conversations[key] = conversation
        return conversation
    }

    /// Opens the session without showing it.
    /// - Parameter limit: The most a session may do that was never used here and thus has no settings.
    func openInBackground(_ key: SessionKey, cappedAt limit: PermissionMode) async -> Conversation? {
        if let conversation = makeConversation(for: key, cappedAt: limit) {
            await conversation.loadHistory()
            return conversation
        }
        return conversations[key]
    }

    /// `nil` when the session has never been used here.
    func permissionMode(of key: SessionKey) -> PermissionMode? {
        conversations[key]?.reachableMode ?? library[session: key].settings?.permissionMode
    }

    /// It keeps starting in the background, unless that has failed already.
    private func leaveStartingConversation() {
        guard let conversation = startingConversation else { return }
        startingConversation = nil
        conversation.detach()
        if !conversation.isRunning { abandon(conversation) }
    }

    /// Drops a conversation that never got a session, but not what the user wrote.
    private func abandon(_ conversation: Conversation) {
        pendingConversations.removeAll { $0 === conversation }
        newSessionDraft.prepend([conversation.unsent.input])
    }

    private var allConversations: [Conversation] { conversations.values + pendingConversations }

    private func currentConversationChanged() {
        for conversation in conversations.values where conversation !== currentConversation { conversation.detach() }
        if let currentConversation {
            attach(currentConversation)
        } else {
            transcriptController.clear()
        }
        disconnectIdleConversations()
    }

    private func attach(_ conversation: Conversation) {
        conversation.attach(transcriptController)
        conversation.subagents.attach(subagentTranscriptController, directory: conversation.directory)
    }

    private func initialSettings(for summary: SessionSummary) -> TurnSettings {
        if let known = library[session: summary.key].settings { return known }
        let model = catalog.model(summary.modelID, of: summary.key.provider)
        return TurnSettings(
            modelID: summary.modelID ?? model?.id,
            effort: summary.effort,
            permissionMode: library.defaultPermissionMode
        )
    }

    /// Live sessions cost a process each; keep only the running and the most recent ones.
    private func disconnectIdleConversations() {
        let idle = conversations.values
            .filter { $0.isConnected && !$0.isBusy && $0 !== currentConversation }
            .sorted { $0.lastActivity > $1.lastActivity }
        for conversation in idle.dropFirst(3) { Task { await conversation.disconnect() } }
    }

    // MARK: Links

    /// - Parameter isInPanel: The link was in the side panel rather than in the conversation.
    func perform(_ action: TranscriptAction, isInPanel: Bool) {
        switch action {
        case .openURL(let url):
            LinkOpener.open(url)
        case .openFile(let path, let line):
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            if let documents = currentConversation?.documents, !exists || !isDirectory.boolValue {
                documents.open(path, line: line)
            } else {
                LinkOpener.openFile(at: path)
            }
        case .openSubagent(let id):
            currentConversation?.documents.isPresented = false
            currentConversation?.subagents.open(id, nested: isInPanel)
        }
    }

    // MARK: New sessions

    /// Creates a session with the new-session page's draft and sends it.
    func startNewSession() {
        guard !newSessionDraft.isEmpty else { return }
        let project = newSessionProject
        let directory: String
        do {
            directory = try project ?? paths.makeWorkspace().path
        } catch {
            alert = "无法创建工作目录：\(error.localizedDescription)"
            return
        }
        let input = newSessionDraft.input
        let title = input.text.asSessionTitle()
        let conversation = Conversation(
            new: provider(newSessionProvider),
            directory: directory,
            settings: newSessionSettings,
            title: title.isEmpty ? "新会话" : title
        )
        newSessionDraft = Draft()
        updateLibrary {
            $0.lastSettings = newSessionSettings
            $0.lastProvider = newSessionProvider
            // The new session has to show up in the sidebar.
            if $0.sidebarProvider != newSessionProvider { $0.sidebarProvider = nil }
        }
        newSessionSettings.permissionMode = library.defaultPermissionMode
        observe(conversation)
        pendingConversations.append(conversation)
        startingConversation = conversation
        attach(conversation)
        conversation.submit(input)
    }

    /// Starts a session for the agent of another one. It does not come to the front, and nothing of it
    /// ends up in the user's own draft or settings.
    func startSession(
        for creator: Conversation, with provider: ProviderID, in directory: String, settings: TurnSettings,
        title: String, message: UserInput
    ) async throws -> Conversation {
        let conversation = Conversation(
            new: self.provider(provider), directory: directory, settings: settings, title: title
        )
        conversation.creator = creator.key
        // Otherwise sessions could start sessions without end.
        conversation.budget = creator.budget
        observe(conversation)
        pendingConversations.append(conversation)
        defer {
            pendingConversations.removeAll { $0 === conversation }
            // The client names a session after its first message, which begins with a remark on its author.
            if let key = conversation.key { rename(key, to: title) }
        }
        _ = try await conversation.deliver(message)
        return conversation
    }

    private func observe(_ conversation: Conversation) {
        conversation.isAway = !isActive
        conversation.makeHostTools = { [weak self, weak conversation] in
            guard let self, let conversation else { return nil }
            return await sessionTools.hostTools(for: conversation)
        }
        conversation.onChange = { [weak self, weak conversation] change in
            guard let self, let conversation else { return }
            handle(change, of: conversation)
            sessionTools.conversationChanged(change, conversation)
        }
    }

    private func handle(_ change: Conversation.Change, of conversation: Conversation) {
        switch change {
        case .sessionCreated(let key):
            pendingConversations.removeAll { $0 === conversation }
            conversations[key] = conversation
            touch(conversation)
            if startingConversation === conversation {
                startingConversation = nil
                selection = .session(key)
            }
        case .turnStarted:
            touch(conversation)
        case .titleChanged:
            touch(conversation)
        case .commandsChanged(let commands):
            catalog.commands[conversation.provider] = commands
        case .approvalRequested:
            Notifications.post(for: conversation, body: "需要你的批准", isVisible: isVisible(conversation))
        case .agentReplaced:
            Task { await shutDownRetiredProviders() }
        case .turnFinished(let result):
            if conversation.key == nil {
                // Visible failures are explained in the conversation itself, and those of a session
                // started by an agent to that agent.
                guard startingConversation !== conversation, conversation.creator == nil else { return }
                abandon(conversation)
                if let error = result.error {
                    alert = "会话「\(conversation.title)」没有启动：\(error.localizedDescription)\n内容已放回新会话的输入框。"
                }
                return
            }
            touch(conversation)
            if result.status != .interrupted {
                Notifications.post(
                    for: conversation,
                    body: result.error?.localizedDescription ?? "已完成",
                    isVisible: isVisible(conversation)
                )
            }
            // Sessions can be at work without ever having been visible.
            disconnectIdleConversations()
            Task { await refreshSessions(of: [conversation.provider]) }
        }
    }

    private func isVisible(_ conversation: Conversation) -> Bool {
        NSApp.isActive && currentConversation === conversation
    }

    /// Moves the conversation to the top of the sidebar and remembers its settings.
    private func touch(_ conversation: Conversation) {
        guard let key = conversation.key else { return }
        var summary = summary(of: key) ?? SessionSummary(
            key: key, title: conversation.title, directory: conversation.directory, createdAt: .now,
            updatedAt: .now, origin: "agentdesk"
        )
        summary.title = conversation.title
        summary.updatedAt = .now
        summary.modelID = conversation.settings.modelID ?? summary.modelID
        summary.isAutomated = false
        if let index = sessions[key.provider]?.firstIndex(where: { $0.key == key }) {
            sessions[key.provider]?[index] = summary
        } else {
            ownSessions[key] = summary
        }
        updateLibrary {
            $0[session: key].settings = conversation.settings
            if currentConversation === conversation { $0[session: key].lastViewedAt = .now }
        }
    }

    // MARK: Settings of the visible composer

    var activeProvider: ProviderID { currentConversation?.provider ?? newSessionProvider }

    var activeSettings: TurnSettings {
        get { currentConversation?.settings ?? newSessionSettings }
        set {
            if let currentConversation {
                currentConversation.settings = newValue
                if let key = currentConversation.key { updateLibrary { $0[session: key].settings = newValue } }
            } else {
                newSessionSettings = newValue
            }
        }
    }

    /// The model the next turn will use, or `nil` when the client decides.
    var activeModel: ModelInfo? {
        catalog.model(activeSettings.modelID, of: activeProvider)
    }

    func select(_ model: ModelInfo) {
        var settings = activeSettings
        settings.modelID = model.id
        if let effort = settings.effort, !model.efforts.contains(effort) { settings.effort = model.defaultEffort }
        if currentConversation == nil { newSessionProvider = model.provider }
        activeSettings = settings
    }

    /// Falls back to a usable default when the remembered model does not exist (any more).
    private func adoptAvailableModel() {
        guard catalog.model(newSessionSettings.modelID, of: newSessionProvider) == nil else { return }
        let candidates = [newSessionProvider] + ProviderID.allCases.filter { $0 != newSessionProvider }
        for provider in candidates {
            guard let model = catalog.defaultModel(of: provider) else { continue }
            newSessionProvider = provider
            newSessionSettings.modelID = model.id
            if let effort = newSessionSettings.effort, !model.efforts.contains(effort) {
                newSessionSettings.effort = model.defaultEffort
            }
            return
        }
    }

    // MARK: Session actions

    func rename(_ key: SessionKey, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        updateLibrary { $0[session: key].title = trimmed.isEmpty ? nil : trimmed }
    }

    func togglePin(_ key: SessionKey) {
        updateLibrary { $0[session: key].isPinned.toggle() }
    }

    /// Hides the session in AgentDesk. The client's own history is not touched.
    func archive(_ key: SessionKey) {
        updateLibrary { $0[session: key].isArchived = true }
        if selectedKey == key { showNewSession() }
        sessionTools.forget(key)
        if let conversation = conversations.removeValue(forKey: key) {
            Task { await conversation.close() }
        }
    }

    func isArchived(_ key: SessionKey) -> Bool { library[session: key].isArchived }

    func unarchiveAll() {
        updateLibrary { state in
            for key in state.sessions.keys { state.sessions[key]?.isArchived = false }
        }
    }

    var archivedCount: Int { library.sessions.values.count(where: \.isArchived) }

    /// Title shown for a session: the user's own wins over the client's.
    func title(of conversation: Conversation) -> String {
        conversation.key.flatMap { library[session: $0].title } ?? conversation.title
    }

    func title(of key: SessionKey) -> String {
        library[session: key].title ?? conversations[key]?.title ?? summary(of: key)?.title ?? key.id
    }

    // MARK: Projects

    func addProject(at url: URL) {
        let path = resolver.projectPath(for: url.path) ?? url.path
        updateLibrary {
            $0[project: path].isAdded = true
            $0[project: path].isHidden = false
            $0[project: path].isCollapsed = false
            // The filter hides projects without matching sessions.
            $0.sidebarProvider = nil
        }
        showNewSession(project: path)
    }

    func hideProject(_ path: String) {
        updateLibrary {
            $0[project: path].isAdded = false
            $0[project: path].isHidden = true
        }
        if newSessionProject == path { showNewSession() }
    }

    func toggleProject(_ path: String) {
        guard let project = sidebar.projects.first(where: { $0.path == path }) else { return }
        updateLibrary { $0[project: path].isCollapsed = !project.isCollapsed }
    }

    // MARK: Preferences

    var showsAutomatedSessions: Bool {
        get { library.showsAutomatedSessions }
        set { updateLibrary { $0.showsAutomatedSessions = newValue } }
    }

    var sortsSidebarByActivity: Bool {
        get { library.sortsSidebarByActivity }
        set { updateLibrary { $0.sortsSidebarByActivity = newValue } }
    }

    /// The only client whose sessions are listed, or `nil` for all.
    var sidebarProvider: ProviderID? {
        get { library.sidebarProvider }
        set { updateLibrary { $0.sidebarProvider = newValue } }
    }

    var defaultPermissionMode: PermissionMode {
        get { library.defaultPermissionMode }
        set {
            updateLibrary { $0.defaultPermissionMode = newValue }
            newSessionSettings.permissionMode = newValue
        }
    }

    var sessionToolLimits: SessionToolLimits {
        get { library.sessionToolLimits }
        set { updateLibrary { $0.sessionToolLimits = newValue } }
    }

    var allowsSessionTools: Bool {
        get { library.allowsSessionTools }
        set {
            updateLibrary { $0.allowsSessionTools = newValue }
            if !newValue { sessionTools.stopAll() }
        }
    }

    var appearance: Appearance {
        get { library.appearance }
        set {
            guard newValue != library.appearance else { return }
            updateLibrary { $0.appearance = newValue }
            applyAppearance()
        }
    }

    private func applyAppearance() {
        let style = TranscriptStyle(library.appearance)
        transcriptController.style = style
        subagentTranscriptController.style = style
        if hasDocumentController { documentController.style = style }
    }

    /// - Parameter step: Points to add; `nil` returns to the default size.
    func changeTextSize(by step: Double?) {
        let size = step.map { appearance.textSize + $0 } ?? Appearance().textSize
        appearance.textSize = min(max(size, Appearance.textSizes.lowerBound), Appearance.textSizes.upperBound)
    }

    func executablePath(of id: ProviderID) -> String { library.executablePaths[id.rawValue] ?? "" }

    /// Applies a new executable path by replacing the client's provider. Conversations that are at
    /// work stay with the old one until they are done.
    func setExecutablePath(_ path: String, of id: ProviderID) async {
        guard path != executablePath(of: id) else { return }
        updateLibrary { $0.executablePaths[id.rawValue] = path.isEmpty ? nil : path }
        guard let index = providers.firstIndex(where: { $0.id == id }),
              let replacement = makeProviders(library).first(where: { $0.id == id })
        else { return }
        retiredProviders.append(providers[index])
        providers[index] = replacement
        for conversation in allConversations where conversation.provider == id { conversation.use(replacement) }
        await shutDownRetiredProviders()
        await catalog.load(replacement, refresh: true)
        await refreshSessions(of: [id])
    }

    private func shutDownRetiredProviders() async {
        let unused = retiredProviders.filter { provider in !allConversations.contains { $0.isUsing(provider) } }
        retiredProviders.removeAll { provider in unused.contains { $0 === provider } }
        for provider in unused { await provider.shutdown() }
    }

    // MARK: Quitting

    /// Conversations with work that quitting would interrupt.
    var busyCount: Int { allConversations.count(where: \.isBusy) }

    func shutdown() async {
        await store.save(library)
        await store.flush()
        await sessionTools.shutdown()
        await withTaskGroup { group in
            for provider in providers + retiredProviders { group.addTask { await provider.shutdown() } }
        }
    }
}
