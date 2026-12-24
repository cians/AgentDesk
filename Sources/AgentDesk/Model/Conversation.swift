import AgentCore
import Foundation
import Observation
import TranscriptUI

/// One open conversation: its transcript, its live session and what the user can do with it.
@Observable
final class Conversation: Identifiable {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    let id = UUID()
    let provider: ProviderID
    /// Working directory of the session.
    let directory: String
    /// `nil` until a new session has been created by the client.
    private(set) var key: SessionKey?
    private(set) var phase: Phase
    private(set) var title: String
    /// Start of the running turn; `nil` when idle.
    private(set) var runningSince: Date?
    private(set) var approvals: [ApprovalRequest] = []
    private(set) var contextUsage: ContextUsage?
    /// Messages sent while a turn is running; delivered one by one when it ends.
    private(set) var queue: [UserInput] = []
    var settings: TurnSettings
    var draft = Draft()
    let subagents = SubagentPanel()

    var isRunning: Bool { runningSince != nil }

    /// Reports state changes that concern the rest of the app.
    @ObservationIgnored var onChange: ((Change) -> Void)?

    enum Change {
        case sessionCreated(SessionKey)
        case titleChanged
        case commandsChanged([SlashCommand])
        case turnStarted
        case turnFinished(TurnResult)
        case approvalRequested
    }

    @ObservationIgnored private let agent: any AgentProvider
    @ObservationIgnored fileprivate var transcript = TranscriptBuffer()
    @ObservationIgnored private weak var view: TranscriptController?
    @ObservationIgnored private var session: (any AgentSession)?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var turnTask: Task<Void, Never>?
    /// End of the last activity produced here; later changes in the client's store came from elsewhere.
    @ObservationIgnored private(set) var lastActivity = Date.now

    /// A conversation the client already knows. Call `loadHistory(of:)` next.
    init(existing summary: SessionSummary, agent: any AgentProvider, directory: String, settings: TurnSettings) {
        provider = summary.key.provider
        key = summary.key
        title = summary.title
        self.directory = directory
        self.agent = agent
        self.settings = settings
        phase = .loading
        connectSubagentPanel()
    }

    /// A conversation that comes into existence with its first message.
    init(new agent: any AgentProvider, directory: String, settings: TurnSettings, title: String) {
        provider = agent.id
        self.title = title
        self.directory = directory
        self.agent = agent
        self.settings = settings
        phase = .ready
        connectSubagentPanel()
    }

    // MARK: History

    private func connectSubagentPanel() {
        subagents.loadHistory = { [weak self] id in
            guard let self, let key else { return [] }
            let summary = SessionSummary(key: key, title: title, directory: directory, updatedAt: lastActivity)
            return try await agent.subagentHistory(id, of: summary).items
        }
    }

    func loadHistory(of summary: SessionSummary) async {
        phase = .loading
        do {
            let history = try await agent.history(of: summary)
            transcript = TranscriptBuffer(history.items)
            history.items.forEach { subagents.register(from: $0) }
            contextUsage = history.contextUsage
            lastActivity = max(summary.updatedAt, .now)
            phase = .ready
        } catch {
            phase = .failed(AgentError(error).localizedDescription)
        }
        showTranscript()
    }

    /// Drops the live session and rereads the history after the session was continued elsewhere.
    func reload(from summary: SessionSummary) async {
        guard !isRunning else { return }
        await disconnect()
        await loadHistory(of: summary)
    }

    // MARK: Transcript view

    func attach(_ view: TranscriptController) {
        self.view = view
        showTranscript()
    }

    func detach() {
        view = nil
        subagents.detach()
    }

    private func showTranscript() {
        view?.show(
            transcript.items, sessionID: id.uuidString, workingDirectory: directory, runningSince: runningSince
        )
    }

    private func add(_ item: TranscriptItem) {
        transcript.upsert(item)
        view?.upsert(item)
        subagents.register(from: item)
    }

    private func addNotice(_ level: Notice.Level, _ text: String) {
        add(TranscriptItem(
            id: "notice:\(UUID().uuidString)", timestamp: .now, content: .notice(Notice(level: level, text: text))
        ))
    }

    // MARK: Turns

    /// Sends the draft, or queues it while a turn is running.
    func submit(_ input: UserInput) {
        if isRunning {
            queue.append(input)
        } else {
            start(input)
        }
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        queue.remove(at: index)
    }

    private func start(_ input: UserInput) {
        let now = Date.now
        add(TranscriptItem(
            id: "user:\(UUID().uuidString)",
            timestamp: now,
            content: .user(UserMessage(text: input.text, attachments: input.attachments))
        ))
        beginTurn(at: now)
        view?.scrollToBottom()
        turnTask = Task {
            do {
                let session = try await connect()
                try Task.checkCancellation()
                try await session.send(input, settings: settings)
            } catch {
                let status: TurnSummary.Status = Task.isCancelled ? .interrupted : .failed
                let failure = AgentError(error)
                add(TranscriptItem(
                    id: "end:\(UUID().uuidString)", timestamp: .now, content: .turnEnd(TurnSummary(status: status))
                ))
                finishTurn(TurnResult(status: status, error: status == .failed ? failure : nil))
            }
        }
    }

    private func beginTurn(at start: Date) {
        runningSince = start
        view?.setRunning(since: start)
        onChange?(.turnStarted)
    }

    func interrupt() {
        queue.removeAll()
        if let session, turnTask?.isCancelled == false {
            Task { await session.interrupt() }
        } else {
            turnTask?.cancel()
        }
    }

    func respond(to request: ApprovalRequest, with decision: ApprovalDecision) {
        approvals.removeAll { $0.id == request.id }
        if case .plan = request.subject {
            // The client leaves plan mode when the plan is accepted; follow it.
            switch decision {
            case .allow: settings.permissionMode = .ask
            case .allowForSession: settings.permissionMode = .acceptEdits
            case .deny, .answers: break
            }
        }
        Task { [session] in await session?.respond(to: request.id, with: decision) }
    }

    private func finishTurn(_ result: TurnResult) {
        guard runningSince != nil else { return }
        if let error = result.error, !hasErrorNoticeInCurrentTurn { addNotice(.error, error.localizedDescription) }
        runningSince = nil
        lastActivity = .now
        // Background agents keep working, and asking, after the turn.
        approvals.removeAll { $0.subagentID.map { subagents.isRunning($0) } != true }
        view?.setRunning(since: nil)
        onChange?(.turnFinished(result))
        if result.status == .completed, !queue.isEmpty { start(queue.removeFirst()) }
    }

    /// Some clients put the failure into the transcript themselves.
    private var hasErrorNoticeInCurrentTurn: Bool {
        for item in transcript.items.reversed() {
            switch item.content {
            case .notice(let notice) where notice.level == .error: return true
            case .user: return false
            default: continue
            }
        }
        return false
    }

    // MARK: Live session

    var isConnected: Bool { session != nil }

    private func connect() async throws -> any AgentSession {
        if let session { return session }
        let configuration = SessionConfiguration(directory: directory, resuming: key?.id, settings: settings)
        let created = try await agent.startSession(configuration)
        session = created
        if key == nil {
            key = created.key
            onChange?(.sessionCreated(created.key))
        }
        eventTask = Task { [weak self] in
            for await event in created.events { self?.handle(event) }
            self?.sessionEnded(created)
        }
        return created
    }

    /// Releases the client's resources; the next message reconnects.
    func disconnect() async {
        guard let session, !isRunning else { return }
        self.session = nil
        eventTask?.cancel()
        await session.close()
    }

    private func sessionEnded(_ ended: any AgentSession) {
        guard session === ended else { return }
        session = nil
        // Normally the session reports the end of the turn before it goes away.
        if isRunning { finishTurn(TurnResult(status: .failed, error: .processExited(provider, detail: nil))) }
    }

    private func handle(_ event: AgentEvent) {
        switch event {
        case .item(let item):
            add(item)
        case .textDelta(let itemID, let delta):
            transcript.append(delta, to: itemID)
            view?.append(delta, to: itemID)
        case .approvalRequested(let request):
            if let index = approvals.firstIndex(where: { $0.id == request.id }) {
                approvals[index] = request
            } else {
                approvals.append(request)
                onChange?(.approvalRequested)
            }
        case .approvalResolved(let id):
            approvals.removeAll { $0.id == id }
        case .titleChanged(let title):
            self.title = title
            onChange?(.titleChanged)
        case .contextUsage(let usage):
            // A bare total must not wipe out a breakdown the client reported before.
            if usage.segments.isEmpty, let known = contextUsage, known.usedTokens == usage.usedTokens { break }
            contextUsage = usage
        case .commandsChanged(let commands):
            onChange?(.commandsChanged(commands))
        case .turnStarted:
            guard !isRunning else { break }
            beginTurn(at: .now)
        case .turnFinished(let result):
            finishTurn(result)
        case .subagent(let id, let event):
            subagents.receive(event, from: id)
        }
    }

    /// Asks the live session for its most detailed breakdown.
    func refreshContextUsage() async {
        guard let session, let usage = await session.contextUsage() else { return }
        contextUsage = usage
    }
}

#if DEBUG
extension Conversation {
    var debugItems: [TranscriptItem] { transcript.items }
}
#endif
