import AgentCore
import Foundation

/// What a sub-agent's own thread says about it. None of it changes after the spawn.
struct CodexAgentProfile: Sendable {
    let threadID: String
    let parentID: String?
    /// Role and nickname, as far as the thread has them.
    let role: String?
    let modelID: String?

    init?(thread: JSON) {
        guard let threadID = thread["id"].string else { return nil }
        // Some answers carry these on the thread itself, some only inside `source`.
        let spawn = thread["source"]["subAgent"]["thread_spawn"]
        self.threadID = threadID
        parentID = thread["parentThreadId"].string ?? spawn["parent_thread_id"].string
        let names = [
            thread["agentRole"].string ?? spawn["agent_role"].string,
            thread["agentNickname"].string ?? spawn["agent_nickname"].string,
        ].compactMap(\.self).filter { !$0.isEmpty }
        role = names.isEmpty ? nil : names.joined(separator: " · ")
        modelID = thread["model"].string
    }
}

/// The sub-agents a transcript refers to, pieced together from the items that mention them.
struct CodexAgentRoster: Sendable {
    private struct Agent: Sendable {
        var prompt: String?
        var path: String?
        var role: String?
        var modelID: String?
        var status: ToolCall.Status?
        /// Its own turn events have been seen, which outrank what a parent item recalls.
        var isObserved = false
    }

    private var agents: [String: Agent] = [:]

    /// The threads an item spawned or addressed.
    static func agentIDs(of item: JSON) -> [String] {
        switch item["type"].string {
        case "collabAgentToolCall": (item["receiverThreadIds"].array ?? []).compactMap(\.string)
        case "subAgentActivity": [item["agentThreadId"].string].compactMap(\.self)
        default: []
        }
    }

    func status(of id: String) -> ToolCall.Status? {
        agents[id].map { $0.status ?? .running }
    }

    func subagent(_ id: String) -> Subagent {
        let agent = agents[id] ?? Agent()
        let title = [agent.prompt?.asSessionTitle(), agent.path?.split(separator: "/").last.map(String.init)]
            .compactMap(\.self)
            .first { !$0.isEmpty }
        return Subagent(
            id: id, title: title ?? "子代理", role: agent.role, modelID: agent.modelID,
            status: agent.status ?? .running
        )
    }

    /// `item` with the agents its source refers to.
    func decorating(_ item: TranscriptItem, from json: JSON) -> TranscriptItem {
        let ids = Self.agentIDs(of: json)
        guard !ids.isEmpty, case .tool(var call) = item.content else { return item }
        call.subagents = ids.map(subagent)
        var item = item
        item.content = .tool(call)
        return item
    }

    /// Takes in what an item tells about its agents.
    /// - Returns: The agents whose status it changed.
    @discardableResult
    mutating func note(_ item: JSON) -> [String] {
        Self.agentIDs(of: item).filter { id in
            var agent = agents[id] ?? Agent()
            let previous = agent.status
            if item["type"].string == "collabAgentToolCall" {
                if item["tool"].string == "spawnAgent" {
                    agent.prompt = item["prompt"].string ?? agent.prompt
                    agent.modelID = item["model"].string ?? agent.modelID
                }
                if !agent.isObserved, let status = Self.status(item["agentsStates"][id]["status"]) {
                    agent.status = status
                }
                // The state reported by `closeAgent` is the one from before it closed.
                if item["tool"].string == "closeAgent", item["status"].string == "completed",
                   agent.status?.isFinished != true {
                    agent.status = .completed
                }
            } else {
                agent.path = item["agentPath"].string ?? agent.path
                agent.modelID = item["model"].string ?? agent.modelID
                if !agent.isObserved {
                    switch item["kind"].string {
                    case "started": agent.status = agent.status ?? .running
                    case "completed": agent.status = .completed
                    case "interrupted": agent.status = .cancelled
                    default: break
                    }
                }
            }
            agents[id] = agent
            return previous != nil && previous != agent.status
        }
    }

    mutating func adopt(_ profile: CodexAgentProfile) {
        var agent = agents[profile.threadID] ?? Agent()
        agent.role = profile.role ?? agent.role
        agent.modelID = agent.modelID ?? profile.modelID
        agents[profile.threadID] = agent
    }

    /// Records what the agent's own thread just did.
    /// - Returns: Whether that changed its status.
    mutating func observe(_ id: String, status: ToolCall.Status) -> Bool {
        var agent = agents[id] ?? Agent()
        let changed = agent.status != status
        agent.status = status
        agent.isObserved = true
        agents[id] = agent
        return changed
    }

    /// Nothing is running in a thread that is not loaded, whatever was last recorded.
    mutating func settle() {
        for (id, agent) in agents where agent.status?.isFinished != true {
            agents[id]?.status = .completed
        }
    }

    private static func status(_ state: JSON) -> ToolCall.Status? {
        switch state.string {
        case "pendingInit", "running": .running
        case "completed", "shutdown": .completed
        case "interrupted": .cancelled
        case "errored", "notFound": .failed
        default: nil
        }
    }
}
