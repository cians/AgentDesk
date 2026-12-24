import AgentCore
import Foundation
import ProcessKit
import TestSupport
import Testing

@testable import CodexProvider

private func spawn(
    _ agent: String, id: String = "spawn", prompt: String = "Check the tests\nthoroughly", state: String = "pendingInit"
) -> JSON {
    [
        "type": "collabAgentToolCall", "id": id, "tool": "spawnAgent", "status": "completed",
        "receiverThreadIds": [agent], "prompt": prompt, "model": "gpt-x",
        "agentsStates": [agent: ["status": state] as JSON] as JSON,
    ]
}

private func call(_ tool: String, id: String, agents: [String], state: String? = nil) -> JSON {
    var states: JSON = [:]
    if let state {
        for agent in agents { states = states.setting(agent, to: ["status": state] as JSON) }
    }
    return [
        "type": "collabAgentToolCall", "id": id, "tool": tool, "status": "completed",
        "receiverThreadIds": agents, "prompt": tool == "sendInput" ? "one more thing" : nil, "agentsStates": states,
    ]
}

/// Thread metadata as `thread/read` returns it for a sub-agent.
private func agentThread(_ id: String, parent: String, turns: [JSON] = []) -> JSON {
    [
        "id": id, "parentThreadId": parent, "agentNickname": "Ada", "agentRole": "tester", "model": "gpt-y",
        "status": ["type": "notLoaded"] as JSON, "turns": turns,
    ]
}

extension [AgentEvent] {
    /// The transcript the side panel would show for `agent`.
    fileprivate func transcript(of agent: String) -> [TranscriptItem] {
        var buffer = TranscriptBuffer()
        for case .subagent(agent, let event) in self { buffer.apply(event) }
        return buffer.items
    }
}

extension EventCollector {
    /// Waits until the main transcript's tool item `id` lists agents with these states.
    fileprivate func agents(of id: String, reach states: [ToolCall.Status]) async -> [Subagent] {
        for _ in 0..<1_000 {
            let agents = transcript.subagents(of: id)
            if agents.map(\.status) == states { return agents }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return transcript.subagents(of: id)
    }
}

extension [TranscriptItem] {
    fileprivate func subagents(of id: String) -> [Subagent] {
        guard case .tool(let call) = first(where: { $0.id == id })?.content else { return [] }
        return call.subagents
    }
}

@Suite struct SubagentHistoryTests {
    private let summary = SessionSummary(key: SessionKey(.codex, "main"), title: "t", updatedAt: .now)

    private func provider(mainStatus: String, items: [JSON]) -> (FakeCodex, CodexProvider) {
        let fake = FakeCodex(["thread/read": { params in
            let id = params["threadId"].string ?? ""
            if id == "main" {
                return ["thread": [
                    "id": "main", "status": ["type": mainStatus] as JSON,
                    "turns": [["id": "t", "status": "completed", "items": items] as JSON],
                ] as JSON]
            }
            if id == "gone" { return ["error": ["code": 1, "message": "no such thread"] as JSON] }
            let answer: JSON = ["id": "m", "type": "agentMessage", "text": "looking"]
            let turns: [JSON] = params["includeTurns"].bool == true
                ? [["id": "a1", "status": "completed", "items": [
                    ["type": "userMessage", "id": "u", "content": [["type": "text", "text": "Check"] as JSON]] as JSON,
                    answer,
                ]] as JSON]
                : []
            return ["thread": agentThread(id, parent: "main", turns: turns)]
        }])
        return (fake, fake.provider())
    }

    @Test func showsTheFinalStateOnEveryItem() async throws {
        let (fake, provider) = provider(mainStatus: "notLoaded", items: [
            spawn("a"),
            spawn("b", id: "spawn-b", prompt: "Other"),
            call("sendInput", id: "send", agents: ["a"], state: "running"),
            call("wait", id: "wait-none", agents: []),
            call("wait", id: "wait", agents: ["a"], state: "errored"),
            call("closeAgent", id: "close", agents: ["b"], state: "running"),
        ])
        let items = try await provider.history(of: summary).items

        let expected = Subagent(
            id: "a", title: "Check the tests", role: "tester · Ada", modelID: "gpt-x", status: .failed
        )
        for id in ["spawn", "send", "wait"] { #expect(items.subagents(of: id) == [expected]) }
        #expect(items.subagents(of: "wait-none").isEmpty)
        #expect(items.subagents(of: "close").map(\.status) == [.completed])
        #expect(items.subagents(of: "spawn-b").map(\.title) == ["Other"])
        await provider.shutdown()
        #expect(fake.sent("thread/read").filter { $0["includeTurns"].bool == false }.count == 2)
    }

    @Test(arguments: [("notLoaded", ToolCall.Status.completed), ("idle", .running)])
    func countsUnfinishedAgentsAsCompletedOnlyWhenNotLoaded(status: String, expected: ToolCall.Status) async throws {
        let (_, provider) = provider(mainStatus: status, items: [
            spawn("a"),
            [
                "type": "subAgentActivity", "id": "activity", "kind": "started", "agentThreadId": "gone",
                "agentPath": "/root/scout",
            ],
        ])
        let items = try await provider.history(of: summary).items

        #expect(items.subagents(of: "spawn").map(\.status) == [expected])
        #expect(items.subagents(of: "activity") == [Subagent(id: "gone", title: "scout", status: expected)])
        await provider.shutdown()
    }

    @Test func readsAnAgentsOwnThread() async throws {
        let (fake, provider) = provider(mainStatus: "notLoaded", items: [])
        let history = try await provider.subagentHistory("a", of: summary)

        #expect(history.items.map(\.id) == ["u", "m", "end:a1"])
        #expect(fake.sent("thread/read") == [["threadId": "a", "includeTurns": true]])
        await provider.shutdown()
    }
}

@Suite struct SubagentSessionTests {
    private struct Running {
        var fake: FakeCodex
        var provider: CodexProvider
        var session: any AgentSession
        var events: EventCollector

        var main: String { session.key.id }

        func notify(_ method: String, thread: String, turn: String? = nil, _ params: JSON = [:]) {
            fake.notify(method, params.setting("threadId", to: thread).setting("turnId", to: turn))
        }

        func item(_ json: JSON, thread: String, turn: String, completed: Bool = true) {
            notify(completed ? "item/completed" : "item/started", thread: thread, turn: turn, ["item": json])
        }

        func turn(_ id: String, thread: String, _ status: String) {
            let method = status == "inProgress" ? "turn/started" : "turn/completed"
            notify(method, thread: thread, ["turn": ["id": id, "status": status] as JSON])
        }

        func startAgent(_ id: String, parent: String) {
            fake.notify("thread/started", ["thread": agentThread(id, parent: parent)])
            turn("\(id)-1", thread: id, "inProgress")
        }
    }

    private func running() async throws -> Running {
        let fake = FakeCodex()
        let provider = fake.provider()
        let session = try await provider.startSession(configuration())
        let events = EventCollector(session.events)
        try await session.send(UserInput(text: "hello"), settings: TurnSettings())
        return Running(fake: fake, provider: provider, session: session, events: events)
    }

    @Test func streamsAnAgentAndFollowsItsStateAcrossTurns() async throws {
        let turn = try await running()
        turn.startAgent("a", parent: turn.main)
        // The spawn completes after the agent's thread has started, still calling it pending.
        turn.item(spawn("a"), thread: turn.main, turn: "turn-1")
        turn.item(
            ["type": "userMessage", "id": "u", "content": [["type": "text", "text": "Check"] as JSON]],
            thread: "a", turn: "a-1"
        )
        turn.notify("item/agentMessage/delta", thread: "a", turn: "a-1", ["itemId": "m", "delta": "look"])
        turn.notify("thread/tokenUsage/updated", thread: "a", ["tokenUsage": [
            "last": ["totalTokens": 9] as JSON, "modelContextWindow": 10,
        ] as JSON])
        turn.turn("turn-1", thread: turn.main, "completed")
        #expect(await turn.events.turnResult()?.status == .completed)

        let spawned = Subagent(id: "a", title: "Check the tests", role: "tester · Ada", modelID: "gpt-x")
        #expect(await turn.events.agents(of: "spawn", reach: [.running]) == [spawned])

        // The agent goes on after the main turn.
        turn.notify("item/agentMessage/delta", thread: "a", turn: "a-1", ["itemId": "m", "delta": "ing"])
        turn.turn("a-1", thread: "a", "completed")
        #expect(await turn.events.agents(of: "spawn", reach: [.completed]).map(\.status) == [.completed])

        let events = await turn.events.events
        let items = events.transcript(of: "a")
        #expect(items.map(\.id) == ["u", "m", "end:a-1"])
        #expect(items.assistantTexts == ["looking"])
        #expect(await turn.events.transcript.assistantTexts.isEmpty)
        #expect(await turn.session.contextUsage() == nil)

        turn.turn("a-2", thread: "a", "inProgress")
        #expect(await turn.events.agents(of: "spawn", reach: [.running]).map(\.status) == [.running])
        turn.notify("thread/closed", thread: "a")
        #expect(await turn.events.agents(of: "spawn", reach: [.completed]).map(\.status) == [.completed])
        await turn.provider.shutdown()
    }

    @Test func keepsNestedAgentsInTheSameSession() async throws {
        let turn = try await running()
        turn.startAgent("a", parent: turn.main)
        turn.item(spawn("a"), thread: turn.main, turn: "turn-1")
        // No `thread/started` for the grandchild: the spawning item is enough to route it.
        turn.item(spawn("b", id: "inner", prompt: "Dig"), thread: "a", turn: "a-1")
        turn.turn("b-1", thread: "b", "inProgress")
        turn.item(["type": "agentMessage", "id": "bm", "text": "found"], thread: "b", turn: "b-1")
        turn.turn("b-1", thread: "b", "failed")
        turn.turn("turn-1", thread: turn.main, "completed")
        _ = await turn.events.turnResult()

        let events = await turn.events.events
        #expect(events.transcript(of: "a").subagents(of: "inner").map(\.status) == [.failed])
        #expect(events.transcript(of: "a").subagents(of: "inner").map(\.title) == ["Dig"])
        #expect(events.transcript(of: "b").assistantTexts == ["found"])
        await turn.provider.shutdown()
    }

    @Test func updatesTheStarterWhenALaterCallReportsOnTheAgent() async throws {
        let turn = try await running()
        turn.item(spawn("a"), thread: turn.main, turn: "turn-1")
        turn.item(call("wait", id: "wait", agents: ["a"], state: "completed"), thread: turn.main, turn: "turn-1")
        #expect(await turn.events.agents(of: "spawn", reach: [.completed]).map(\.status) == [.completed])
        let waited = await turn.events.transcript.subagents(of: "wait")
        #expect(waited.map(\.title) == ["Check the tests"])
        await turn.provider.shutdown()
    }

    @Test func marksApprovalsOfAnAgentAndKeepsThemOpenAfterTheMainTurn() async throws {
        let turn = try await running()
        turn.startAgent("a", parent: turn.main)
        turn.item(
            ["type": "fileChange", "id": "patch", "status": "inProgress", "changes": [
                ["path": "/tmp/x", "kind": ["type": "add"] as JSON, "diff": "x\n"] as JSON,
            ]],
            thread: "a", turn: "a-1", completed: false
        )
        turn.fake.request(4, "item/fileChange/requestApproval", ["threadId": "a", "turnId": "a-1", "itemId": "patch"])
        let approval = try #require(await turn.events.approval())
        #expect(approval.subagentID == "a")
        guard case .fileChanges(let changes) = approval.subject else {
            Issue.record("expected a file change approval")
            return
        }
        #expect(changes.map(\.path) == ["/tmp/x"])
        #expect(await turn.events.events.transcript(of: "a").tools.map(\.status) == [.awaitingApproval])

        turn.turn("turn-1", thread: turn.main, "completed")
        _ = await turn.events.turnResult()
        #expect(await turn.events.resolvedApprovals.isEmpty)
        await turn.session.respond(to: approval.id, with: .allow)
        #expect(await turn.fake.reply(to: 4)?["result"] == ["decision": "accept"])
        #expect(await turn.events.first { $0 == .approvalResolved(id: approval.id) } != nil)
        await turn.provider.shutdown()
    }

    @Test func failsRunningAgentsWhenTheServerDies() async throws {
        let turn = try await running()
        turn.item(spawn("a"), thread: turn.main, turn: "turn-1")
        _ = await turn.events.agents(of: "spawn", reach: [.running])
        turn.fake.transport.finish()
        #expect(await turn.events.waitUntilFinished())
        #expect(await turn.events.transcript.subagents(of: "spawn").map(\.status) == [.failed])
    }

    @Test func reportsAndInterruptsATurnCodexStartedItself() async throws {
        let turn = try await running()
        turn.turn("turn-1", thread: turn.main, "completed")
        _ = await turn.events.turnResult()
        #expect(await !turn.events.events.contains(.turnStarted))

        turn.turn("own", thread: turn.main, "inProgress")
        #expect(await turn.events.first { $0 == .turnStarted } != nil)
        await turn.session.interrupt()
        let interrupt = try #require(await turn.fake.transport.waitForSent { $0["method"] == "turn/interrupt" })
        #expect(interrupt["params"]["turnId"] == "own")
        turn.turn("own", thread: turn.main, "interrupted")

        #expect(await turn.events.turnResult(2)?.status == .interrupted)
        #expect(await turn.events.events.filter { $0 == .turnStarted }.count == 1)
        await turn.provider.shutdown()
    }

    @Test func resumedSessionsKeepWhatHistoryKnewAboutAgents() async throws {
        let turns: JSON = ["id": "t", "status": "completed", "items": [spawn("a")]]
        let fake = FakeCodex([
            "thread/read": { params in
                params["threadId"] == "a"
                    ? ["thread": agentThread("a", parent: "old")]
                    : ["thread": ["id": "old", "status": ["type": "notLoaded"] as JSON, "turns": [turns]] as JSON]
            },
            "thread/resume": { _ in ["thread": ["id": "old"] as JSON] },
        ])
        let provider = fake.provider()
        let summary = SessionSummary(key: SessionKey(.codex, "old"), title: "t", updatedAt: .now)
        _ = try await provider.history(of: summary)
        let session = try await provider.startSession(configuration(resuming: "old"))
        let events = EventCollector(session.events)
        try await session.send(UserInput(text: "go"), settings: TurnSettings())
        fake.notify("item/completed", [
            "threadId": "old", "turnId": "turn-1", "item": call("sendInput", id: "send", agents: ["a"]),
        ])

        let agents = await events.agents(of: "send", reach: [.completed])
        #expect(agents.map(\.title) == ["Check the tests"])
        #expect(agents.map(\.role) == ["tester · Ada"])
        await provider.shutdown()
    }
}
