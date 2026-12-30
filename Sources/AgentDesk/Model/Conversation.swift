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
    private(set) var phase: Phase
    private(set) var title: String
    /// Start of the running turn; `nil` when idle.
    private(set) var runningSince: Date?
    private(set) var approvals: [ApprovalRequest] = []
    private(set) var contextUsage: ContextUsage?
    /// The agent's to-do list since the user's last message, until everything on it is done and the
    /// turn is over.
    private(set) var plan: Plan?
    /// Messages that have to wait for the running turn or the history; delivered one by one.
    private(set) var queue: [UserInput] = []
    /// Messages handed to the running turn that it has not taken in yet.
    private(set) var steers: [Steer] = []

    struct Steer: Identifiable {
        /// Clients that want a UUID get it in lower case.
        let id = UUID().uuidString.lowercased()
        let input: UserInput
    }

    var settings: TurnSettings
    var draft = Draft()
    let subagents = SubagentPanel()
    let documents = DocumentPanel()

    /// How the client knows the session; `nil` until it has created one.
    private var summary: SessionSummary?
    /// Agents of the live session that have not reported back. The history may call others running
    /// that died with an earlier process.
    private var workingSubagents: Set<Subagent.ID> = []

    var key: SessionKey? { summary?.key }
    var isRunning: Bool { runningSince != nil }

    /// Something would be lost if the live session went away: a turn, a background agent, or a
    /// question somebody still has to answer.
    var isBusy: Bool { isRunning || !approvals.isEmpty || !workingSubagents.isEmpty }

    /// Reports state changes that concern the rest of the app.
    @ObservationIgnored var onChange: ((Change) -> Void)?

    enum Change {
        case sessionCreated(SessionKey)
        case titleChanged
        case commandsChanged([SlashCommand])
        case turnStarted
        case turnFinished(TurnResult)
        case approvalRequested
        /// The provider passed to `use(_:)` has taken over.
        case agentReplaced
    }

    @ObservationIgnored private var agent: any AgentProvider
    /// Takes over as soon as the conversation is no longer busy.
    @ObservationIgnored private var nextAgent: (any AgentProvider)?
    @ObservationIgnored fileprivate var transcript = TranscriptBuffer()
    @ObservationIgnored private weak var view: TranscriptController?
    private var session: (any AgentSession)?
    @ObservationIgnored private var turnTask: Task<Void, Never>?
    /// Stop was pressed; the client may not know the turn yet, so it is told again once it does.
    private var isStopRequested = false
    @ObservationIgnored private var isClosed = false
    /// The first message, kept until the session exists so that it can be given back.
    @ObservationIgnored private var firstInput: UserInput?
    /// End of the last activity produced here.
    @ObservationIgnored private(set) var lastActivity = Date.now
    /// Changes in the client's store after this date came from another front end.
    @ObservationIgnored private var upToDate: Date?
    /// Set while the user is in another app: a live session that keeps other front ends out is then
    /// let go as soon as it is idle.
    @ObservationIgnored var isAway = false { didSet { unlockIfAway() } }

    /// A conversation the client already knows. Call `loadHistory()` next.
    init(existing summary: SessionSummary, agent: any AgentProvider, directory: String, settings: TurnSettings) {
        provider = summary.key.provider
        title = summary.title
        self.directory = directory
        self.agent = agent
        self.settings = settings
        self.summary = summary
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
            guard let self, let summary else { return [] }
            return try await agent.subagentHistory(id, of: summary).items
        }
        subagents.checkAgents = { [weak self] in await self?.checkSubagents() ?? false }
    }

    /// Settles agents that the history called running and that have ended since. The live session, if
    /// there is one, does not know them.
    /// - Returns: Whether there are some left that the client can tell something about.
    private func checkSubagents() async -> Bool {
        let unattended = subagents.running.subtracting(workingSubagents)
        guard !unattended.isEmpty, let summary else { return false }
        let statuses = await agent.subagentStatuses(unattended, of: summary)
        guard !Task.isCancelled else { return false }
        // The live session may have taken one up in the meantime, and knows better.
        let remaining = subagents.running.subtracting(workingSubagents)
        let ended = (statuses ?? [:]).filter { remaining.contains($0.key) && $0.value.isFinished }
        if !ended.isEmpty {
            subagents.update(ended)
            for item in transcript.items.compactMap({ $0.updatingSubagents(ended) }) { add(item) }
        }
        return statuses != nil && !remaining.subtracting(ended.keys).isEmpty
    }

    func loadHistory() async {
        guard let summary else { return }
        phase = .loading
        do {
            try await readHistory(of: summary)
            lastActivity = max(summary.updatedAt, .now)
            phase = .ready
        } catch {
            phase = .failed(AgentError(error).localizedDescription)
        }
        showTranscript()
        adoptNextAgentIfIdle()
        if phase == .ready { startNextInQueue() } else { returnQueueToDraft() }
    }

    /// Replaces the transcript by what the client has recorded.
    private func readHistory(of summary: SessionSummary) async throws {
        // Asked first: what is added while reading must count as a change later.
        let change = await agent.lastChange(of: summary)
        let history = try await agent.history(of: summary)
        transcript = TranscriptBuffer(history.items)
        history.items.forEach { subagents.register(from: $0) }
        contextUsage = history.contextUsage
        plan = Self.openPlan(in: history.items)
        upToDate = change
    }

    private static func openPlan(in items: [TranscriptItem]) -> Plan? {
        for item in items.reversed() {
            switch item.content {
            case .plan(let plan): return plan.isCompleted ? nil : plan
            case .user: return nil
            default: continue
            }
        }
        return nil
    }

    /// The date of messages added by another front end since the history was read or a turn ended here.
    private func changeMadeElsewhere() async -> Date? {
        guard let summary, let upToDate, let change = await agent.lastChange(of: summary), change > upToDate
        else { return nil }
        return change
    }

    /// Shows what another front end has added to the session, if anything.
    /// - Returns: Whether there was something new.
    @discardableResult
    func refresh() async -> Bool {
        guard !isBusy, phase == .ready, let change = await changeMadeElsewhere() else { return false }
        // Much may have happened while the client was asked.
        guard !isBusy, phase == .ready, var summary else { return false }
        summary.updatedAt = change
        await reload(from: summary)
        return true
    }

    /// Drops the live session and rereads the history after the session was continued elsewhere.
    func reload(from summary: SessionSummary) async {
        guard !isBusy, phase != .loading else { return }
        self.summary = summary
        // Before the first suspension: messages sent from now on have to wait for the history.
        phase = .loading
        await disconnect()
        await loadHistory()
    }

    /// The same for a message that is about to be sent. Its session would otherwise not know the new
    /// messages, or even overwrite them.
    private func catchUp(before message: TranscriptItem) async throws {
        guard let summary, await changeMadeElsewhere() != nil else { return }
        let outdated = session
        session = nil
        // Its agents go with it, and nobody would report their end. The history may know better.
        if outdated != nil { stopSubagents() }
        await outdated?.close()
        try await readHistory(of: summary)
        plan = nil
        transcript.upsert(message)
        showTranscript()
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

    /// Sends the message, or queues it while a turn is running or the history is not there yet.
    func submit(_ input: UserInput) {
        guard isRunning || phase != .ready else { return start(input) }
        queue.append(input)
        // Without its history a session cannot be continued sensibly, so try to read it again.
        if case .failed = phase { Task { await loadHistory() } }
    }

    var canSteer: Bool { isRunning && isConnected && !isStopRequested }

    /// Gives the message to the running turn instead of letting it wait for the end.
    func steer(_ input: UserInput) {
        guard canSteer, let session else { return submit(input) }
        let steer = Steer(input: input)
        steers.append(steer)
        Task {
            do {
                try await session.steer(input, id: steer.id)
            } catch {
                // The turn is over, or not far enough yet. When its end has been handled already,
                // the message has moved on as well.
                guard let index = steers.firstIndex(where: { $0.id == steer.id }) else { return }
                steers.remove(at: index)
                queue.insert(input, at: 0)
                startNextInQueue()
            }
        }
    }

    func steerFromQueue(at index: Int) {
        guard canSteer, queue.indices.contains(index) else { return }
        steer(queue.remove(at: index))
    }

    private func steered(_ id: String) {
        guard let index = steers.firstIndex(where: { $0.id == id }) else { return }
        let input = steers.remove(at: index).input
        add(TranscriptItem(
            id: "user:\(id)", timestamp: .now,
            content: .user(UserMessage(text: input.text, attachments: input.attachments))
        ))
    }

    private func startNextInQueue() {
        if !isRunning, !queue.isEmpty { start(queue.removeFirst()) }
    }

    /// Messages that will not be sent are still the user's text.
    private func returnQueueToDraft() {
        draft.prepend(queue)
        queue.removeAll()
    }

    /// Everything written here that no client has received.
    var unsent: Draft {
        var unsent = draft
        unsent.prepend([firstInput].compactMap(\.self) + steers.map(\.input) + queue)
        return unsent
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        queue.remove(at: index)
    }

    private func start(_ input: UserInput) {
        let now = Date.now
        let message = TranscriptItem(
            id: "user:\(UUID().uuidString)",
            timestamp: now,
            content: .user(UserMessage(text: input.text, attachments: input.attachments))
        )
        add(message)
        plan = nil
        isStopRequested = false
        if key == nil { firstInput = input }
        beginTurn(at: now)
        view?.scrollToBottom()
        turnTask = Task {
            do {
                try await catchUp(before: message)
                try Task.checkCancellation()
                let session = try await connect()
                try Task.checkCancellation()
                try await session.send(input, settings: settings)
                if isStopRequested { await session.interrupt() }
            } catch {
                let status: TurnSummary.Status = Task.isCancelled ? .interrupted : .failed
                let failure = AgentError(error)
                // The client never saw it, e.g. because the session is open elsewhere.
                if status == .failed, key != nil, session == nil { draft.prepend([input]) }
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
        returnQueueToDraft()
        isStopRequested = true
        if let session {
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
        if plan?.isCompleted == true { plan = nil }
        lastActivity = .now
        // The client may still be storing the turn, or a title for it. Without a session nothing was
        // added here, and whoever has the session open instead may be adding something right now.
        if isConnected { upToDate = lastActivity + 5 }
        // Background agents keep working, and asking, after the turn.
        approvals.removeAll { $0.subagentID.map { subagents.isRunning($0) } != true }
        view?.setRunning(since: nil)
        onChange?(.turnFinished(result))
        adoptNextAgentIfIdle()
        let missed = steers.map(\.input)
        steers.removeAll()
        if result.status == .interrupted { draft.prepend(missed) } else { queue = missed + queue }
        // Stopping empties the queue, so whatever is in it after an interruption was meant to follow.
        if result.status == .failed { returnQueueToDraft() } else { startNextInQueue() }
        unlockIfAway()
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
        if isClosed {
            await created.close()
            throw CancellationError()
        }
        session = created
        if summary == nil {
            summary = SessionSummary(key: created.key, title: title, directory: directory, updatedAt: .now)
            firstInput = nil
            onChange?(.sessionCreated(created.key))
        }
        Task { [weak self] in
            for await event in created.events {
                // A session that was let go may still settle its affairs; nobody is interested.
                guard let self, session === created else { continue }
                handle(event)
            }
            self?.sessionEnded(created)
        }
        return created
    }

    /// Releases the client's resources unless they are needed; the next message reconnects.
    func disconnect() async {
        guard let session, !isBusy else { return }
        self.session = nil
        await session.close()
    }

    private func unlockIfAway() {
        guard isAway, agent.locksOpenSessions, isConnected, !isBusy else { return }
        Task { await disconnect() }
    }

    /// Ends the live session whatever it is doing. The conversation cannot be used afterwards.
    func close() async {
        isClosed = true
        queue.removeAll()
        steers.removeAll()
        turnTask?.cancel()
        guard let session else { return }
        self.session = nil
        await session.interrupt()
        await session.close()
    }

    /// Continues with another instance of the same client, e.g. after its path was changed.
    func use(_ agent: any AgentProvider) {
        nextAgent = agent
        adoptNextAgentIfIdle()
    }

    func isUsing(_ provider: any AgentProvider) -> Bool { agent === provider }

    private func adoptNextAgentIfIdle() {
        guard let next = nextAgent, !isBusy, phase != .loading else { return }
        let old = session
        nextAgent = nil
        session = nil
        agent = next
        Task {
            await old?.close()
            onChange?(.agentReplaced)
        }
    }

    private func sessionEnded(_ ended: any AgentSession) {
        guard session === ended else { return }
        session = nil
        // Nobody is left to answer or to finish the background work.
        approvals.removeAll()
        stopSubagents()
        // Normally the session reports the end of the turn before it goes away.
        if isRunning { finishTurn(TurnResult(status: .failed, error: .processExited(provider, detail: nil))) }
    }

    private func stopSubagents() {
        workingSubagents.removeAll()
        subagents.stopAll()
        for var item in transcript.items {
            guard case .tool(var call) = item.content, call.subagents.contains(where: { !$0.status.isFinished })
            else { continue }
            for index in call.subagents.indices where !call.subagents[index].status.isFinished {
                call.subagents[index].status = .cancelled
            }
            item.content = .tool(call)
            add(item)
        }
    }

    private func trackSubagents(in item: TranscriptItem) {
        guard case .tool(let call) = item.content else { return }
        for agent in call.subagents {
            if agent.status.isFinished { workingSubagents.remove(agent.id) } else { workingSubagents.insert(agent.id) }
        }
    }

    private func handle(_ event: AgentEvent) {
        switch event {
        case .item(let item):
            add(item)
            if case .plan(let plan) = item.content { self.plan = plan }
            trackSubagents(in: item)
        case .textDelta(let itemID, let delta):
            transcript.append(delta, to: itemID)
            view?.append(delta, to: itemID)
        case .steered(let id):
            steered(id)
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
        adoptNextAgentIfIdle()
        unlockIfAway()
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
