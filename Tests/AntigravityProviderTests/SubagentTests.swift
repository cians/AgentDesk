import AgentCore
import Foundation
import Synchronization
import TestSupport
import Testing

@testable import AntigravityProvider

private let parent = "11111111-1111-1111-1111-111111111111"
private let child = "22222222-2222-2222-2222-222222222222"
private let secondChild = "33333333-3333-3333-3333-333333333333"

/// The fields of `raw_summary` that identify a sub-agent: 17.2 creation time, 17.8.2 role.
private func summary(role: String, created: UInt8) -> String {
    func field(_ number: Int, _ content: [UInt8]) -> [UInt8] {
        // Keys above field 15 take two bytes.
        let key = number << 3 | 2
        let encoded = key < 128 ? [UInt8(key)] : [UInt8(key & 0x7F | 0x80), UInt8(key >> 7)]
        return encoded + [UInt8(content.count)] + content
    }
    let timestamp = field(2, [1 << 3, created])
    let message = field(1, [9]) + field(17, timestamp + field(8, field(2, Array(role.utf8))))
    return "X'" + message.map { String(format: "%02X", $0) }.joined() + "'"
}

private extension GeminiDirectory {
    func addSubagent(_ id: String, of parentID: String = parent, role: String, created: UInt8, running: Bool) throws {
        try addSummary(
            id, to: .cli, parent: parentID,
            extra: (
                "raw_summary, status",
                "\(summary(role: role, created: created)), "
                    + "'CASCADE_RUN_STATUS_\(running ? "RUNNING" : "IDLE")'"
            )
        )
    }

    func kill(_ id: String) throws {
        try execute("UPDATE conversation_summaries SET killed = 1 WHERE conversation_id = '\(id)'", store: .cli)
    }

    func setStatus(_ id: String, running: Bool) throws {
        try execute("""
            UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_\(running ? "RUNNING" : "IDLE")'
            WHERE conversation_id = '\(id)'
            """, store: .cli)
    }
}

private func invoke(_ callID: String, role: String, type: String = "self", status: String = "completed") -> JSON {
    [
        "sessionUpdate": "tool_call", "toolCallId": callID, "name": "invoke_subagent", "kind": "other",
        "status": status, "title": "Run invoke_subagent",
        "rawInput": ["Role": role, "Prompt": "Count the files\nthen report", "TypeName": type] as JSON,
    ]
}

private func agents(_ items: [TranscriptItem]) -> [Subagent] {
    items.flatMap { item -> [Subagent] in
        if case .tool(let call) = item.content { call.subagents } else { [] }
    }
}

/// Replays of the parent, which made `calls`, and of a sub-conversation, which ran one command.
private func agy(calls: [JSON]) -> FakeAgy {
    let standard = FakeAgy.standardResponder { id, transport in
        if id == parent {
            transport.emit(update(id, [
                "sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "delegate"] as JSON,
            ]))
            calls.forEach { transport.emit(update(id, $0)) }
        } else {
            transport.emit(update(id, commandCall("own-call", status: "in_progress")))
            transport.emit(update(id, chunk("working", id: "step-2")))
        }
    }
    return FakeAgy(responder: { message, transport in
        if message["method"].string == "session/new" {
            transport.emit(response(message, ["sessionId": parent, "configOptions": FakeAgy.configOptions()]))
        } else {
            standard(message, transport)
        }
    })
}

private func session(_ id: String = parent) -> SessionSummary {
    SessionSummary(key: SessionKey(.antigravity, id), title: "t", updatedAt: .now)
}

@Suite struct SubagentTests {
    @Test func callsPairWithConversationsByRoleAndOrder() {
        func call(_ id: String, _ role: String, didNotStart: Bool = false) -> SubagentCall {
            SubagentCall(toolCallID: id, role: role, prompt: "", didNotStart: didNotStart)
        }
        func record(_ id: String, _ role: String, _ created: Double) -> SubagentRecord {
            SubagentRecord(conversationID: id, role: role, created: created, isRunning: false, isKilled: false)
        }
        let matches = SubagentID.match(
            [call("a", "x"), call("b", "y"), call("c", "x", didNotStart: true), call("d", "x"), call("e", "x")],
            with: [record("x2", "x", 3), record("y1", "y", 2), record("x1", "x", 1)]
        )
        #expect(matches.mapValues(\.conversationID) == ["a": "x1", "b": "y1", "d": "x2"])
    }

    @Test func readsSubagentRecordsFromTheIndex() throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSubagent(child, role: "Reviewer", created: 7, running: true)

        let records = ConversationIndex(gemini: gemini.url).subagents(of: parent, in: .cli)

        #expect(records == [SubagentRecord(
            conversationID: child, role: "Reviewer", created: 7, isRunning: true, isKilled: false
        )])
    }

    @Test func historyListsAgentsWithTheirState() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSubagent(child, role: "One", created: 1, running: false)
        try gemini.addSubagent(secondChild, role: "Two", created: 2, running: true)
        let fake = agy(calls: [invoke("c1", role: "One"), invoke("c2", role: "Two", type: "research"), invoke("c3", role: "")])

        let history = try await fake.provider(gemini).history(of: session())

        let listed = agents(history.items)
        #expect(listed.map(\.id) == ["\(parent)/c1", "\(parent)/c2", "\(parent)/c3"])
        #expect(listed.map(\.title) == ["One", "Two", "Count the files"])
        #expect(listed.map(\.role) == [nil, "research", nil])
        // The third is not in the index, and history is over.
        #expect(listed.map(\.status) == [.completed, .running, .completed])
    }

    @Test(arguments: [true, false])
    func transcriptOfASubagent(running: Bool) async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSubagent(child, role: "One", created: 1, running: running)
        let fake = agy(calls: [invoke("c1", role: "One")])
        let provider = fake.provider(gemini)

        // Nothing is known yet, as after a restart, so the parent is read first.
        let history = try await provider.subagentHistory("\(parent)/c1", of: session())

        #expect(history.items.first?.content == .user(UserMessage(text: "Count the files\nthen report")))
        #expect(history.items.dropFirst().map(\.id)
            == ["own-call", "assistant-step-2"] + (running ? [] : ["turn-end-0"]))
        guard case .tool(let command) = history.items[1].content else {
            Issue.record("expected the command")
            return
        }
        #expect(command.status == (running ? .running : .completed))
        let closed = try fake.transport().sent
            .filter { $0["method"].string == "session/close" }
            .compactMap { $0["params"]["sessionId"].string }
        // Closing a running sub-conversation would stop its agent.
        #expect(closed == (running ? [parent] : [parent, child]))
    }

    /// The agent works in another process while the history is read, and the session that continues the
    /// conversation later never hears of it.
    @Test func recordedAgentsAreFollowedWithoutTheirSession() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSummary(parent, to: .cli)
        try gemini.addSubagent(child, role: "One", created: 1, running: true)
        try gemini.addSubagent(secondChild, role: "Two", created: 2, running: true)
        let fake = agy(calls: [invoke("c1", role: "One"), invoke("c2", role: "Two")])
        let provider = fake.provider(gemini)
        let ids: Set = ["\(parent)/c1", "\(parent)/c2"]
        #expect(agents(try await provider.history(of: session()).items).map(\.status) == [.running, .running])
        #expect(await provider.subagentStatuses(ids, of: session())
            == ["\(parent)/c1": .running, "\(parent)/c2": .running])

        let live = try await provider.startSession(SessionConfiguration(
            directory: gemini.workspace, resuming: parent, settings: TurnSettings()
        ))
        try gemini.setStatus(child, running: false)
        #expect(await provider.subagentStatuses(ids, of: session())
            == ["\(parent)/c1": .completed, "\(parent)/c2": .running])
        try gemini.setStatus(secondChild, running: false)
        try gemini.kill(secondChild)
        #expect(await provider.subagentStatuses(ids, of: session())
            == ["\(parent)/c1": .completed, "\(parent)/c2": .cancelled])
        // The transcript is not read again for that.
        #expect(try fake.transport().sent.count { $0["method"].string == "session/load" } == 1)
        await live.close()
    }

    /// As after the user has changed the path of the executable.
    @Test func aNewProviderLearnsTheCallsFirst() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSubagent(child, role: "One", created: 1, running: false)
        let provider = agy(calls: [invoke("c1", role: "One")]).provider(gemini)
        #expect(await provider.subagentStatuses(["\(parent)/c1"], of: session()) == ["\(parent)/c1": .completed])
        // Not in the index, which may be unreadable for a moment.
        #expect(await provider.subagentStatuses(["\(parent)/c9"], of: session()) == [:])
        // Of a sub-conversation that has not been loaded.
        #expect(await provider.subagentStatuses(["\(child)/c1"], of: session()) == [:])
    }

    @Test func killedAgentsAreOverWhateverTheirStatus() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSubagent(child, role: "One", created: 1, running: true)
        try gemini.kill(child)
        let fake = agy(calls: [invoke("c1", role: "One")])
        let provider = fake.provider(gemini)

        #expect(agents(try await provider.history(of: session()).items).map(\.status) == [.cancelled])
        let history = try await provider.subagentHistory("\(parent)/c1", of: session())
        #expect(history.items.last?.id == "turn-end-0")
        // Should it still be at work after all, closing its conversation would interfere.
        #expect(try !fake.transport().sent.contains {
            $0["method"].string == "session/close" && $0["params"]["sessionId"].string == child
        })
    }

    @Test func subagentNotYetCreatedShowsItsPrompt() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        let provider = agy(calls: [invoke("c1", role: "One")]).provider(gemini)

        let history = try await provider.subagentHistory("\(parent)/c1", of: session())
        let unknown = try await provider.subagentHistory("\(parent)/nope", of: session())

        #expect(history.items.map(\.id) == ["prompt-\(parent)/c1"])
        #expect(unknown.items.isEmpty)
    }

    private func start(_ gemini: GeminiDirectory, _ fake: FakeAgy) async throws
        -> (provider: AntigravityProvider, session: any AgentSession, events: EventCollector, transport: ScriptedTransport)
    {
        let provider = fake.provider(gemini)
        let started = try await provider.startSession(
            SessionConfiguration(directory: gemini.workspace, settings: TurnSettings())
        )
        return (provider, started, EventCollector(started.events), try fake.transport())
    }

    @Test func liveAgentStaysRunningUntilTheIndexSaysSo() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        let run = try await start(gemini, agy(calls: []))
        try await run.session.send(UserInput(text: "go"), settings: TurnSettings())
        let request = try await prompt(on: run.transport)
        try gemini.addSubagent(child, role: "One", created: 1, running: true)
        run.transport.emit(update(parent, invoke("c1", role: "One")))
        run.transport.emit(response(request, ["stopReason": "end_turn"]))
        #expect(await run.events.turnResult()?.status == .completed)
        // The call has returned; its agent has not.
        #expect(agents(await run.events.transcript).map(\.status) == [.running])

        try gemini.setStatus(child, running: false)
        let deadline = ContinuousClock.now + .seconds(5)
        while agents(await run.events.transcript).map(\.status) != [.completed], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(agents(await run.events.transcript).map(\.status) == [.completed])
    }

    @Test func forwardedCallsBelongToTheirAgent() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        let run = try await start(gemini, agy(calls: []))
        try await run.session.send(UserInput(text: "go"), settings: TurnSettings())
        let request = try await prompt(on: run.transport)
        try gemini.addSubagent(child, role: "One", created: 1, running: true)
        run.transport.emit(update(parent, invoke("c1", role: "One")))
        run.transport.emit(update(parent, commandCall("\(child):own-call", status: "pending")))
        run.transport.emit(permission(
            parent, requestID: "1", toolCall: commandCall("\(child):own-call", status: "pending")
        ))

        let approval = try await run.events.approval()
        #expect(approval.subagentID == "\(parent)/c1")
        #expect(approval.itemID == "own-call")
        await run.session.respond(to: approval.id, with: .allow)
        _ = try #require(await run.transport.waitForSent { $0["id"].string == "1" })
        run.transport.emit(update(parent, commandCall("\(child):own-call", status: "completed")))
        run.transport.emit(response(request, ["stopReason": "end_turn"]))
        #expect(await run.events.turnResult()?.status == .completed)

        let own = await run.events.transcript(ofSubagent: "\(parent)/c1")
        #expect(own.map(\.id) == ["own-call"])
        if case .tool(let call) = own.first?.content { #expect(call.status == .completed) }
        #expect(await run.events.tools.map(\.name) == ["invoke_subagent"])
    }

    @Test func permissionOfALoadedSubconversationReachesItsParent() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        let run = try await start(gemini, agy(calls: []))
        try await run.session.send(UserInput(text: "go"), settings: TurnSettings())
        _ = try await prompt(on: run.transport)
        try gemini.addSubagent(child, role: "One", created: 1, running: true)
        run.transport.emit(update(parent, invoke("c1", role: "One")))
        _ = await run.events.first { if case .item = $0 { true } else { false } }
        _ = try await run.provider.subagentHistory("\(parent)/c1", of: session())

        run.transport.emit(permission(child, requestID: "2", toolCall: commandCall("later", status: "pending")))

        let approval = try await run.events.approval()
        #expect(approval.subagentID == "\(parent)/c1")
        #expect(approval.itemID == "later")
    }

    @Test func interruptingStopsTheAgents() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        let run = try await start(gemini, agy(calls: []))
        try await run.session.send(UserInput(text: "go"), settings: TurnSettings())
        let request = try await prompt(on: run.transport)
        try gemini.addSubagent(child, role: "One", created: 1, running: true)
        run.transport.emit(update(parent, invoke("c1", role: "One")))
        _ = await run.events.first { if case .item = $0 { true } else { false } }
        await run.session.interrupt()
        run.transport.emit(response(request, ["stopReason": "cancelled"]))

        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(agents(await run.events.transcript).map(\.status) == [.cancelled])
        // The index still has the agent as running; that must not bring it back.
        try await Task.sleep(for: .milliseconds(100))
        #expect(agents(await run.events.transcript).map(\.status) == [.cancelled])
    }

    @Test func workTheClientStartsIsATurnOfItsOwn() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSummary(parent, to: .cli, extra: ("status", "'CASCADE_RUN_STATUS_RUNNING'"))
        let run = try await start(gemini, agy(calls: []))

        run.transport.emit(update(parent, chunk("the agent is back", id: "step-4")))
        #expect(await run.events.first { $0 == .turnStarted } != nil)
        // The index still has it working, however quiet it is.
        #expect(await run.events.turnResult(timeout: .milliseconds(100)) == nil)
        try gemini.setStatus(parent, running: false)
        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await run.events.answers == ["the agent is back"])
    }

    @Test func aPromptSentMeanwhileJoinsThatTurn() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        try gemini.addSummary(parent, to: .cli, extra: ("status", "'CASCADE_RUN_STATUS_RUNNING'"))
        let run = try await start(gemini, agy(calls: []))
        run.transport.emit(update(parent, chunk("back", id: "step-4")))
        _ = await run.events.first { $0 == .turnStarted }

        try await run.session.send(UserInput(text: "and now?"), settings: TurnSettings())
        try gemini.setStatus(parent, running: false)
        // Only the response ends it now.
        #expect(await run.events.turnResult(timeout: .milliseconds(100)) == nil)
        run.transport.emit(response(try await prompt(on: run.transport), ["stopReason": "end_turn"]))

        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await run.events.turnResult(2, timeout: .milliseconds(100)) == nil)
    }

    @Test func interruptingSuchATurnCancelsIt() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .cli)
        let run = try await start(gemini, agy(calls: []))
        run.transport.emit(update(parent, commandCall("late", status: "in_progress")))
        _ = await run.events.first { $0 == .turnStarted }

        await run.session.interrupt()

        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(run.transport.sent.contains { $0["method"].string == "session/cancel" })
    }
}
