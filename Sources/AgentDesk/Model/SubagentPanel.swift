import AgentCore
import Foundation
import Observation
import TranscriptUI

/// The sub-agents of one conversation and what the side panel currently shows of them.
@Observable
final class SubagentPanel {
    enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    /// Agents started by the conversation itself, in order. Agents started by other sub-agents are
    /// reached through the transcript of their parent.
    private(set) var agents: [Subagent] = []
    /// Agents opened one from within the other; the last one is visible. Empty shows the list.
    private(set) var path: [Subagent.ID] = []
    private(set) var phase = Phase.ready
    /// Whether the visible agent has produced or recorded anything.
    private(set) var isEmpty = true
    var isPresented = false

    var visible: Subagent? { path.last.flatMap { known[$0] } }
    var runningCount: Int { agents.count { !$0.status.isFinished } }

    /// Every agent mentioned anywhere, including nested ones.
    private var known: [Subagent.ID: Subagent] = [:]
    @ObservationIgnored private var transcripts: [Subagent.ID: TranscriptBuffer] = [:]
    /// Set by the conversation: reads what the client has recorded so far.
    @ObservationIgnored var loadHistory: ((Subagent.ID) async throws -> [TranscriptItem])?
    /// Set by the conversation: settles agents that have ended without the live session saying so.
    /// Returns whether there are others to keep an eye on.
    @ObservationIgnored var checkAgents: (() async -> Bool)?
    @ObservationIgnored var checkInterval = Duration.seconds(2)
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private weak var view: TranscriptController?
    @ObservationIgnored private var directory: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var lastLiveEvent = Date.distantPast

    func agent(_ id: Subagent.ID) -> Subagent? { known[id] }

    func isRunning(_ id: Subagent.ID) -> Bool { known[id].map { !$0.status.isFinished } ?? false }

    /// Includes nested agents.
    var running: Set<Subagent.ID> { Set(known.values.lazy.filter { !$0.status.isFinished }.map(\.id)) }

    // MARK: Input from the session

    /// Picks up the agents a tool call mentions.
    func register(from item: TranscriptItem, isTopLevel: Bool = true) {
        guard case .tool(let call) = item.content else { return }
        for agent in call.subagents {
            // Later calls that merely address an agent may know less about it than the first one.
            var merged = agent
            if let old = known[agent.id] {
                if merged.title.isEmpty || call.subagents.count > 1 { merged.title = old.title }
                merged.role = agent.role ?? old.role
                merged.modelID = agent.modelID ?? old.modelID
            }
            known[agent.id] = merged
            guard isTopLevel else { continue }
            if let index = agents.firstIndex(where: { $0.id == agent.id }) {
                agents[index] = merged
            } else {
                agents.append(merged)
            }
        }
        if let id = path.last, call.subagents.contains(where: { $0.id == id }) { updateRunningIndicator() }
        watchAgents()
    }

    /// Takes over what the client says about agents, also in the transcripts that mention them.
    func update(_ statuses: [Subagent.ID: ToolCall.Status]) {
        for (id, status) in statuses { known[id]?.status = status }
        agents = agents.map { known[$0.id] ?? $0 }
        for (id, transcript) in transcripts {
            for item in transcript.items.compactMap({ $0.updatingSubagents(statuses) }) {
                transcripts[id]?.upsert(item)
                if isPresented, path.last == id { view?.upsert(item) }
            }
        }
        updateRunningIndicator()
    }

    /// The live session only reports on agents it started itself. Those that the history calls running
    /// are looked up while the conversation is visible, until none is left.
    private func watchAgents() {
        guard checkTask == nil, view != nil, !running.isEmpty else { return }
        checkTask = Task { [weak self] in
            while let check = self?.checkAgents, await check() {
                guard let interval = self?.checkInterval, (try? await Task.sleep(for: interval)) != nil else { return }
            }
            if !Task.isCancelled { self?.checkTask = nil }
        }
    }

    func receive(_ event: AgentEvent, from id: Subagent.ID) {
        transcripts[id, default: TranscriptBuffer()].apply(event)
        if case .item(let item) = event { register(from: item, isTopLevel: false) }
        guard isPresented, path.last == id else { return }
        lastLiveEvent = .now
        isEmpty = false
        switch event {
        case .item(let item): view?.upsert(item)
        case .textDelta(let itemID, let delta): view?.append(delta, to: itemID)
        default: break
        }
    }

    /// The session is gone and took its agents along.
    func stopAll() {
        for agent in known.values where !agent.status.isFinished { known[agent.id]?.status = .cancelled }
        agents = agents.map { known[$0.id] ?? $0 }
        updateRunningIndicator()
    }

    // MARK: Navigation

    /// - Parameter nested: Opened from the transcript of the visible agent.
    func open(_ id: Subagent.ID, nested: Bool = false) {
        isPresented = true
        guard path.last != id else { return }
        path = nested ? path + [id] : [id]
        load()
    }

    func back() {
        guard !path.isEmpty else { return }
        path.removeLast()
        load()
    }

    func showList() {
        path = []
        load()
    }

    func toggle() {
        isPresented.toggle()
        // With a single agent the list would be a detour.
        if isPresented, path.isEmpty, agents.count == 1 { path = [agents[0].id] }
        if isPresented { load() }
    }

    func attach(_ view: TranscriptController, directory: String) {
        self.view = view
        self.directory = directory
        load()
        watchAgents()
    }

    func detach() {
        loadTask?.cancel()
        checkTask?.cancel()
        checkTask = nil
        view = nil
    }

    // MARK: Transcript

    private func load() {
        loadTask?.cancel()
        guard isPresented, let id = path.last, let view else { return }
        phase = .loading
        show(id, in: view)
        loadTask = Task { [weak self] in
            var isFirst = true
            repeat {
                await self?.reloadHistory(of: id, isFirst: isFirst)
                isFirst = false
                try? await Task.sleep(for: .seconds(3))
                // Clients that stream sub-agents need no polling.
                while let self, !Task.isCancelled, isRunning(id), lastLiveEvent.timeIntervalSinceNow > -3 {
                    try? await Task.sleep(for: .seconds(1))
                }
            } while !Task.isCancelled && self?.isRunning(id) == true
            guard !Task.isCancelled else { return }
            // The final messages may have been written after the last poll.
            await self?.reloadHistory(of: id, isFirst: false)
        }
    }

    private func reloadHistory(of id: Subagent.ID, isFirst: Bool) async {
        do {
            let items = try await loadHistory?(id) ?? []
            guard !Task.isCancelled, path.last == id else { return }
            merge(items, into: id, replacesView: isFirst)
            phase = .ready
        } catch {
            guard !Task.isCancelled, isFirst else { return }
            // Live events may already tell enough.
            phase = isEmpty ? .failed(AgentError(error).localizedDescription) : .ready
        }
    }

    /// The recorded items come first; live ones that are not recorded yet follow.
    private func merge(_ items: [TranscriptItem], into id: Subagent.ID, replacesView: Bool) {
        let live = transcripts[id] ?? TranscriptBuffer()
        var merged = TranscriptBuffer(items)
        for item in live.items where merged[item.id] == nil { merged.upsert(item) }
        for item in items { register(from: item, isTopLevel: false) }
        transcripts[id] = merged
        guard let view else { return }
        if replacesView || live.items.isEmpty {
            show(id, in: view)
        } else {
            for item in merged.items where live[item.id] != item { view.upsert(item) }
            isEmpty = merged.items.isEmpty
        }
    }

    private func show(_ id: Subagent.ID, in view: TranscriptController) {
        let items = transcripts[id]?.items ?? []
        isEmpty = items.isEmpty
        view.show(
            items, sessionID: "subagent:\(id)", workingDirectory: directory,
            runningSince: isRunning(id) ? items.first?.timestamp ?? .now : nil
        )
    }

    private func updateRunningIndicator() {
        guard let id = path.last, !isRunning(id) else { return }
        view?.setRunning(since: nil)
    }
}

extension TranscriptItem {
    /// The item with the new states of the agents it mentions; `nil` when that changes nothing.
    func updatingSubagents(_ statuses: [Subagent.ID: ToolCall.Status]) -> TranscriptItem? {
        guard case .tool(var call) = content else { return nil }
        for index in call.subagents.indices {
            if let status = statuses[call.subagents[index].id] { call.subagents[index].status = status }
        }
        var item = self
        item.content = .tool(call)
        return item == self ? nil : item
    }
}
