import AgentCore
import Foundation
import Testing
@testable import APIProvider

struct SessionTests {
    @Test func followsTheTurnContract() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(Chat.text("hello"), Chat.text("again"))
        let run = try await harness.start()
        try await run.turn(1, "First line\nsecond line")
        try await run.turn(2, "another")

        let events = await run.events.events
        #expect(events.count { if case .turnFinished = $0 { true } else { false } } == 2)
        #expect(events.compactMap { if case .titleChanged(let title) = $0 { title } else { nil } } == ["First line"])
        let items = await run.events.transcript
        #expect(!items.contains { if case .user = $0.content { true } else { false } })
        // The turn's end comes before the event that finishes it.
        let finished = try #require(events.firstIndex { if case .turnFinished = $0 { true } else { false } })
        guard case .item(let last) = events[finished - 1], case .turnEnd(let summary) = last.content else {
            Issue.record("expected the turn's end item")
            return
        }
        #expect(summary.status == .completed)

        await run.session.close()
        await run.session.close()
        await #expect(throws: AgentError.self) { try await run.send() }
    }

    @Test func persistsAndReloads() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        try harness.write("a.txt", "alpha\n")
        harness.service.enqueue(
            Chat.calls([ScriptedCall("read_file", ["path": "a.txt"])], reasoning: "hm"), Chat.text("alpha")
        )
        let run = try await harness.start()
        try await run.turn(1, "read a.txt")
        let live = await run.events.transcript

        let provider = harness.relaunched()
        let summary = try #require(try await provider.sessions().first)
        #expect(summary.key == run.session.key)
        #expect(summary.title == "read a.txt")
        #expect(summary.directory == harness.path)
        #expect(summary.modelID == "ep/model-a")
        let history = try await provider.history(of: summary)
        #expect(history.items.map(\.id).dropFirst() == live.map(\.id)[...])
        #expect(history.items.dropFirst().map(\.content) == live.map(\.content))
        if case .user(let message) = history.items.first?.content {
            #expect(message.text == "read a.txt")
        } else {
            Issue.record("the history starts with the prompt")
        }
        #expect(history.contextUsage?.usedTokens == 110)

        harness.service.enqueue(Chat.text("more"))
        let resumed = try await harness.start(resuming: summary.key.id, with: provider)
        try await resumed.turn()
        let messages = harness.service.bodies[2]["messages"].array ?? []
        #expect(messages.map { $0["role"].string } == ["system", "user", "assistant", "tool", "assistant", "user"])
        #expect(await resumed.events.events.allSatisfy { if case .titleChanged = $0 { false } else { true } })
    }

    @Test func readsSessionsWhoseEndpointWasDeleted() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(Chat.text("kept"))
        let run = try await harness.start()
        try await run.turn()
        try await harness.provider.deleteEndpoint(id: "ep")
        let summary = try #require(try await harness.provider.sessions().first)
        #expect(try await harness.provider.history(of: summary).items.count == 3)
        await #expect(throws: AgentError.self) { try await run.send() }
    }

    @Test(arguments: ["missing", "damaged", "stale"])
    func rebuildsTheIndex(problem: String) async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(Chat.text("one"), Chat.text("two"))
        for prompt in ["older", "newer"] {
            let run = try await harness.start()
            try await run.turn(1, prompt)
        }
        let index = harness.data.appending(path: "sessions/index.json")
        switch problem {
        case "missing": try FileManager.default.removeItem(at: index)
        case "damaged": try Data("{".utf8).write(to: index)
        default: try Data("{}".utf8).write(to: index)
        }
        #expect(try await harness.relaunched().sessions().map(\.title) == ["newer", "older"])
        #expect(try Data(contentsOf: index).count > 2)
    }

    @Test func deletesSessions() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(.stream([Chat.chunk(["content": "..."])], hangs: true))
        let run = try await harness.start()
        try await run.send()
        _ = await run.events.first { if case .textDelta = $0 { true } else { false } }
        try await harness.provider.deleteSession(id: run.session.key.id)
        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(try await harness.provider.sessions().isEmpty)
    }

    @Test func refusesIDsThatLeaveTheStore() async throws {
        let harness = try Harness()
        await #expect(throws: AgentError.self) { try await harness.start(resuming: "../endpoints") }
    }

    @Test func requiresAnExistingDirectory() async throws {
        let harness = try Harness()
        let configuration = SessionConfiguration(directory: harness.path + "/nowhere", settings: TurnSettings())
        await #expect(throws: AgentError.directoryMissing(harness.path + "/nowhere")) {
            _ = try await harness.provider.startSession(configuration)
        }
    }

    @Test func switchesModelsAcrossFormats() async throws {
        let harness = try Harness()
        try await harness.addEndpoint("chat", format: .openAIChat)
        try await harness.addEndpoint("claude", format: .anthropicMessages)
        try await harness.addEndpoint("resp", format: .openAIResponses)
        try await harness.addEndpoint("text", models: [APIEndpoint.Model(id: "model-a", supportsTools: false)])
        try harness.write("a.txt", "alpha\n")
        let read = ["path": "a.txt"] as JSON
        harness.service.enqueue(
            Chat.calls([ScriptedCall("read_file", read, id: "call_chat")], reasoning: "chat thinks"),
            Chat.text("from chat"),
            Messages.reply(thinking: "claude thinks", calls: [ScriptedCall("read_file", read, id: "toolu_2")]),
            Messages.reply(text: "from claude"),
            Responses.reply(reasoning: "resp thinks", text: "from responses"),
            Chat.text("from text"),
            Chat.text("back")
        )
        let run = try await harness.start(model: "chat/model-a")
        func settings(_ endpoint: String) -> TurnSettings {
            TurnSettings(modelID: "\(endpoint)/model-a", permissionMode: .fullAccess)
        }
        for (turn, endpoint) in ["chat", "claude", "resp", "text", "chat"].enumerated() {
            #expect(try await run.turn(turn + 1, "go", settings(endpoint))?.status == .completed)
        }
        let bodies = harness.service.bodies

        let claude = bodies[2].text
        #expect(claude.contains("call_chat") && !claude.contains("chat thinks"))
        let responses = bodies[4].text
        #expect(responses.contains("function_call_output") && responses.contains("toolu_2"))
        #expect(!responses.contains("claude thinks") && !responses.contains("sig-"))

        // A model without tools gets the calls as text.
        let plain = bodies[5]
        #expect(plain["tools"].isNull)
        #expect(plain["messages"].array?.allSatisfy { $0["tool_calls"].isNull && $0["role"].string != "tool" } == true)
        #expect(plain.text.contains("[Called read_file"))

        // Back at the first model, its own reasoning is replayed again, and no one else's.
        let back = bodies[6].text
        #expect(back.contains("chat thinks"))
        #expect(!back.contains("sealed") && !back.contains("claude thinks"))
    }

    @Test func trimsOldToolResultsWhenTheContextFills() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(models: [APIEndpoint.Model(id: "model-a", contextWindow: 1_000)])
        try harness.write("big.txt", String(repeating: "data line\n", count: 100))
        harness.service.enqueue(
            Chat.calls([ScriptedCall("read_file", ["path": "big.txt"])]),
            Chat.text("seen", usage: (900, 10)),
            Chat.text("trimmed", usage: (200, 10)),
            Chat.text("steady")
        )
        let run = try await harness.start()
        try await run.turn(1)
        try await run.turn(2, String(repeating: "later ", count: 300))
        try await run.turn(3)
        #expect(chatToolResults(harness.service.bodies[1]).first?.contains("data line") == true)
        #expect(chatToolResults(harness.service.bodies[2]) == [ContextWindow.removedOutput])
        #expect(chatToolResults(harness.service.bodies[3]) == [ContextWindow.removedOutput])
        #expect(await run.notices.map(\.level) == [.info])
    }

    @Test func keepsResultsTheModelHasNotSeen() throws {
        let call = ToolRequest(id: "1", name: "read_file", arguments: "{}")
        let huge = ToolResult(callID: "1", name: "read_file", content: String(repeating: "x", count: 4_000))
        let messages: [ConversationMessage] = [
            .user(UserTurn(text: "go")),
            .assistant(AssistantTurn(text: "", toolCalls: [call, call])),
            .toolResult(huge), .toolResult(huge),
        ]
        #expect(ContextWindow.trimming(messages) == nil)
    }

    @Test func stopsAfterTheRequestLimit() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        for _ in 0..<APISession.requestLimit {
            harness.service.enqueue(Chat.calls([ScriptedCall("list_directory", [:])]))
        }
        let run = try await harness.start()
        try await run.send()
        #expect(await run.events.turnResult(timeout: .seconds(60))?.status == .completed)
        #expect(harness.service.requests.count == APISession.requestLimit)
        #expect(await run.notices.last?.level == .warning)
    }
}
