import AgentCore
import Foundation
import Testing
@testable import APIProvider

struct InterruptTests {
    @Test func keepsThePartialAnswerWhenStreamingIsInterrupted() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(
            .stream([Chat.chunk(["content": "partial "]), Chat.chunk(["content": "answer"])], hangs: true),
            Chat.text("fresh")
        )
        let run = try await harness.start()
        try await run.send()
        _ = await run.events.first { if case .textDelta(_, "answer") = $0 { true } else { false } }
        await run.session.interrupt()
        let result = try #require(await run.events.turnResult())
        #expect(result.status == .interrupted && result.error == nil)
        #expect(await run.replies == ["partial answer"])
        let streaming = await run.events.transcript.contains {
            if case .assistant(let message) = $0.content { message.isStreaming } else { false }
        }
        #expect(!streaming)

        try await run.turn(2, "next")
        let messages = harness.service.bodies[1]["messages"]
        #expect(messages[2]["content"].string == "partial answer")
        #expect(messages[3]["content"].string == "next")
    }

    @Test func steeredMessageGoesOutWithTheNextRequest() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        let write = ScriptedCall("write_file", ["path": "a", "content": "x"], id: "w")
        harness.service.enqueue(Chat.calls([write]), Chat.text("done"))
        let run = try await harness.start(.ask)
        try await run.send()
        let approval = try #require(await run.approval())
        try await run.session.steer(UserInput(text: "also b"), id: "s")
        await run.session.respond(to: approval.id, with: .allow)
        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await run.events.events.contains(.steered(id: "s")))
        let messages = harness.service.bodies[1]["messages"].array ?? []
        #expect(messages.map { $0["role"].string } == ["system", "user", "assistant", "tool", "user"])
        #expect(messages.last?["content"].string == "also b")
        await #expect(throws: AgentError.self) {
            try await run.session.steer(UserInput(text: "late"), id: "t")
        }

        let summary = SessionSummary(key: run.session.key, title: "", updatedAt: .now)
        let stored = try await harness.relaunched().history(of: summary).items
        #expect(stored.count { if case .user = $0.content { true } else { false } } == 2)
    }

    @Test func interruptedTurnLeavesTheSteeredMessageAlone() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(
            .stream([Chat.chunk(["content": "partial"])], hangs: true), Chat.text("unused")
        )
        let run = try await harness.start()
        try await run.send()
        _ = await run.events.first { if case .textDelta = $0 { true } else { false } }
        try await run.session.steer(UserInput(text: "more"), id: "s")
        await run.session.interrupt()
        #expect(await run.events.turnResult()?.status == .interrupted)
        // Not taken in, so it is the app's again.
        #expect(await !run.events.events.contains(.steered(id: "s")))
        #expect(harness.service.bodies.count == 1)
    }

    @Test func interruptsARunningCommandAndItsChildren() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        let slow = ScriptedCall("run_command", ["command": "sleep 30 & echo $! > pid; wait"], id: "slow")
        let next = ScriptedCall("write_file", ["path": "never", "content": "x"], id: "next")
        harness.service.enqueue(Chat.calls([slow, next]), Chat.text("after"))
        let run = try await harness.start()
        try await run.send()
        var child: pid_t?
        let deadline = ContinuousClock.now + .seconds(5)
        while child == nil, ContinuousClock.now < deadline {
            child = harness.read("pid").flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = try #require(child)
        await run.session.interrupt()
        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(await run.tools.map(\.status) == [.cancelled, .cancelled])
        #expect(harness.read("never") == nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(kill(started, 0) == -1, "the background child should be gone")

        // Every call has a result, so the next request is valid.
        try await run.turn(2)
        let messages = harness.service.bodies[1]["messages"].array ?? []
        #expect(messages.map { $0["role"].string } == ["system", "user", "assistant", "tool", "tool", "user"])
        #expect(messages[3]["tool_call_id"].string == "slow")
        #expect(messages[4]["content"].string?.contains("interrupted") == true)
    }

    @Test func interruptsWhileWaitingForApproval() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(Chat.calls([ScriptedCall("run_command", ["command": "touch made"])]))
        let run = try await harness.start(.ask)
        try await run.send()
        let request = try #require(await run.approval())
        await run.session.interrupt()
        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(await run.events.events.contains(.approvalResolved(id: request.id)))
        #expect(await run.tools.first?.status == .cancelled)
    }

    @Test func repairsAHistoryLeftByACrash() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        let store = SessionStore(directory: harness.data)
        var record = SessionRecord(id: "crashed", directory: harness.path, createdAt: .now, updatedAt: .now)
        record.conversation = [
            .user(UserTurn(text: "go")),
            .assistant(AssistantTurn(
                text: "", toolCalls: [ToolRequest(id: "lost", name: "read_file", arguments: "{}")]
            )),
        ]
        record.items = [TranscriptItem(
            id: "t", content: .tool(ToolCall(kind: .read, name: "read_file", title: "a", status: .running))
        )]
        try await store.save(record)

        harness.service.enqueue(Chat.text("ok"))
        let run = try await harness.start(resuming: "crashed")
        try await run.turn()
        let messages = harness.service.bodies[0]["messages"]
        #expect(messages[3]["tool_call_id"].string == "lost")
        let summary = SessionSummary(key: SessionKey(.api, "crashed"), title: "", updatedAt: .now)
        let history = try await harness.provider.history(of: summary)
        guard case .tool(let call) = history.items.first?.content else {
            Issue.record("the interrupted call should be in the history")
            return
        }
        #expect(call.status == .cancelled)
    }
}
