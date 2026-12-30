import AgentCore
import APIProvider
import AppKit
import SessionLibrary
import Testing
@testable import AgentDesk

// The conformance to a `Sendable` protocol would otherwise make these classes nonisolated.

/// A client under the test's control. Every session can be held back, fed with events and ended.
@MainActor
final class StubProvider: AgentProvider {
    nonisolated let id: ProviderID
    var summaries: [SessionSummary] = []
    var history: () async throws -> SessionHistory = { SessionHistory(items: []) }
    /// What the client records about sub-agents, when asked for them.
    var agentStatuses: [Subagent.ID: ToolCall.Status]? = [:]
    private(set) var agentQueries: [Set<Subagent.ID>] = []
    /// When somebody else last wrote to any of the sessions.
    var changed: Date? = .distantPast
    /// Holds `startSession` back while closed.
    let startGate = Gate()
    /// Holds `StubSession.send` back while closed.
    let sendGate = Gate()
    /// Holds `StubSession.close` back while closed.
    let closeGate = Gate()
    private(set) var live: [StubSession] = []
    private(set) var configurations: [SessionConfiguration] = []
    private(set) var historyCount = 0
    private(set) var shutdownCount = 0

    init(_ id: ProviderID = .claude) { self.id = id }

    func status() async -> ProviderStatus { ProviderStatus(state: .ready) }
    func models(refresh: Bool) async throws -> [ModelInfo] { [] }
    func sessions() async throws -> [SessionSummary] { summaries }
    func usageLimits() async throws -> UsageLimits? { nil }
    func shutdown() async { shutdownCount += 1 }

    func lastChange(of session: SessionSummary) async -> Date? { changed }
    nonisolated var locksOpenSessions: Bool { id == .codex }

    func history(of session: SessionSummary) async throws -> SessionHistory {
        historyCount += 1
        return try await history()
    }

    func subagentStatuses(
        _ ids: Set<Subagent.ID>, of session: SessionSummary
    ) async -> [Subagent.ID: ToolCall.Status]? {
        agentQueries.append(ids)
        return agentStatuses?.filter { ids.contains($0.key) }
    }

    func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        configurations.append(configuration)
        try await startGate.pass()
        let session = StubSession(key: SessionKey(id, configuration.resuming ?? "new-\(live.count + 1)"), of: self)
        live.append(session)
        return session
    }
}

@MainActor
final class StubSession: AgentSession {
    nonisolated let key: SessionKey
    nonisolated let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let provider: StubProvider
    private(set) var sent: [String] = []
    private(set) var interruptCount = 0
    private(set) var isClosed = false

    init(key: SessionKey, of provider: StubProvider) {
        self.key = key
        self.provider = provider
        (events, continuation) = AsyncStream.makeStream()
    }

    func send(_ input: UserInput, settings: TurnSettings) async throws {
        try await provider.sendGate.pass()
        sent.append(input.text)
    }

    /// IDs of the messages given to `steer`, by text.
    private(set) var steers: [String: String] = [:]
    var refusesSteers = false

    func steer(_ input: UserInput, id: String) async throws {
        if refusesSteers { throw AgentError.requestFailed("no turn") }
        steers[input.text] = id
    }

    func interrupt() async { interruptCount += 1 }
    private(set) var decisions: [String: ApprovalDecision] = [:]
    func respond(to requestID: String, with decision: ApprovalDecision) async { decisions[requestID] = decision }
    func contextUsage() async -> ContextUsage? { nil }

    func close() async {
        isClosed = true
        try? await provider.closeGate.pass()
        continuation.finish()
    }

    // MARK: What the client does

    func emit(_ event: AgentEvent) { continuation.yield(event) }

    func say(_ text: String) {
        emit(.item(TranscriptItem(id: UUID().uuidString, content: .assistant(AssistantMessage(text: text)))))
    }

    func finishTurn(_ status: TurnSummary.Status = .completed) {
        emit(.turnFinished(TurnResult(status: status, error: status == .failed ? .requestFailed("出错了") : nil)))
    }

    func report(agent id: String, _ status: ToolCall.Status) { emit(.item(.agentCall(id, status))) }

    /// The process is gone.
    func die() { continuation.finish() }
}

/// Holds callers back while it is closed.
final class Gate {
    private var isClosed = false
    private var waiters: [CheckedContinuation<Void, any Error>] = []

    var waiterCount: Int { waiters.count }

    func close() { isClosed = true }

    func open() { release { $0.resume() } }

    /// Fails everyone who is waiting.
    func fail(_ error: AgentError) { release { $0.resume(throwing: error) } }

    func pass() async throws {
        guard isClosed else { return }
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    private func release(_ resume: (CheckedContinuation<Void, any Error>) -> Void) {
        isClosed = false
        let released = waiters
        waiters.removeAll()
        released.forEach(resume)
    }
}

/// The whole app model on two stub clients, with its files in a temporary directory.
final class TestApp {
    let model: AppModel
    /// Every instance created per client, oldest first.
    private(set) var instances: [ProviderID: [StubProvider]]
    private let root: URL

    var claude: StubProvider { instances[.claude]!.last! }
    var codex: StubProvider { instances[.codex]!.last! }

    init() {
        // `AppModel` asks whether the app is active.
        _ = NSApplication.shared
        root = .temporaryDirectory.appending(path: "agentdesk-tests-\(UUID().uuidString)")
        let paths = AppPaths(root: root)
        let factory = Factory()
        model = AppModel(
            paths: paths,
            library: LibraryState(),
            store: LibraryStore(file: paths.library),
            apiProvider: APIProvider(directory: paths.api),
            makeProviders: factory.make
        )
        instances = factory.instances
        factory.onChange = { [weak self] in self?.instances = $0 }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Makes the client list a session, as if another front end had just written to it.
    func list(_ id: String, of provider: StubProvider, updatedAt: Date = .now) async -> SessionKey {
        let key = SessionKey(provider.id, id)
        provider.summaries.removeAll { $0.key == key }
        provider.summaries.append(SessionSummary(key: key, title: id, directory: "/tmp", updatedAt: updatedAt))
        await model.refreshSessions()
        return key
    }

    /// Opens the session and waits for its history.
    func open(_ key: SessionKey) async -> Conversation {
        model.open(key)
        let conversation = model.conversations[key]!
        await eventually { conversation.phase == .ready }
        return conversation
    }

    /// Sends a message from the new-session page.
    func startSession(_ text: String, with provider: ProviderID = .claude) -> Conversation {
        model.newSessionProvider = provider
        model.newSessionDraft.text = text
        model.startNewSession()
        return model.startingConversation!
    }

    private final class Factory {
        var instances: [ProviderID: [StubProvider]] = [:]
        var onChange: (([ProviderID: [StubProvider]]) -> Void)?

        func make(_ library: LibraryState) -> [any AgentProvider] {
            let created = [ProviderID.claude, .codex, .antigravity].map { StubProvider($0) }
            for provider in created { instances[provider.id, default: []].append(provider) }
            onChange?(instances)
            return created
        }
    }
}

extension TranscriptItem {
    static func agentCall(_ id: String, _ status: ToolCall.Status) -> TranscriptItem {
        TranscriptItem(id: "call-\(id)", content: .tool(ToolCall(
            kind: .agent, name: "Agent", title: id, status: .completed,
            subagents: [Subagent(id: id, title: id, status: status)]
        )))
    }

    static func answer(_ text: String) -> TranscriptItem {
        TranscriptItem(id: text, content: .assistant(AssistantMessage(text: text)))
    }
}

extension Conversation {
    var texts: [String] { debugItems.texts }
}

extension [TranscriptItem] {
    /// What was said by either side, in order.
    var texts: [String] {
        compactMap {
            switch $0.content {
            case .user(let message): message.text
            case .assistant(let message): message.text
            default: nil
            }
        }
    }
}

/// Waits for something that happens on its own within moments.
func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
    #expect(condition(), sourceLocation: sourceLocation)
}

/// Gives everything that is under way the time to happen, to show that something does not.
func settle() async {
    try? await Task.sleep(for: .milliseconds(30))
}
