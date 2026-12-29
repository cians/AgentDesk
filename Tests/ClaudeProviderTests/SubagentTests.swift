import AgentCore
import Foundation
import TestSupport
import Testing
@testable import ClaudeProvider

/// The recorded session with one foreground and one background agent, live and on disk.
struct SubagentTests {
    private static let sessionID = "4f7eb35a-029a-41ff-93a5-1ade8695c097"
    private static let foreground = "toolu_01H5UsWhxJ1GudmAPUUAe7T7"
    private static let background = "toolu_01PenQoqDvewzaXWZLbfwCYx"
    private let settings = TurnSettings(modelID: "claude-haiku-5-5", permissionMode: .ask)

    private var messages: [(isOutgoing: Bool, message: JSON)] {
        get throws {
            try String(decoding: fixture("subagents.log"), as: UTF8.self).split(separator: "\n").map {
                ($0.hasPrefix(">>"), try JSON(parsing: String($0.dropFirst(3))))
            }
        }
    }

    /// Plays the recording: two sends, then the turn the CLI starts itself.
    private func replay() async throws -> (events: EventCollector, harness: Harness, session: any AgentSession) {
        let harness = try Harness()
        let (session, events) = try await harness.start(settings: settings)
        var sends = 0
        for (isOutgoing, message) in try messages.dropFirst(2) {
            if !isOutgoing {
                if message["type"].string != "control_response" { harness.transport.emit(message) }
            } else if message["type"].string == "user" {
                if sends > 0 { _ = await events.turnResult(sends) }
                sends += 1
                try await session.send(UserInput(text: "go"), settings: settings)
            }
        }
        _ = await events.turnResult(3)
        return (events, harness, session)
    }

    /// The fixture's project directory, as the CLI wrote it.
    private func storedSession() async throws -> (Harness, SessionSummary) {
        let harness = try Harness()
        try FileManager.default.copyItem(
            at: Bundle.module.url(forResource: "Fixtures/project-with-subagents", withExtension: nil)!,
            to: harness.directory.appending(path: "-Users-me-demo")
        )
        return (harness, try #require(try await harness.provider.sessions().first))
    }

    private func subagentEvents(_ events: [AgentEvent]) -> [Subagent.ID: [TranscriptItem]] {
        var buffers: [Subagent.ID: TranscriptBuffer] = [:]
        for case .subagent(let id, let event) in events { buffers[id, default: TranscriptBuffer()].apply(event) }
        return buffers.mapValues(\.items)
    }

    /// Every state the agent's call went through, without repeats.
    private func states(of id: String, in events: [AgentEvent]) -> [String] {
        var states: [String] = []
        for case .item(let item) in events {
            guard item.id == id, case .tool(let call) = item.content else { continue }
            let state = "\(call.status.rawValue)/\(call.subagents.first?.status.rawValue ?? "-")"
            if states.last != state { states.append(state) }
        }
        return states
    }

    @Test func liveAgents() async throws {
        let (events, harness, _) = try await replay()
        #expect(harness.arguments.contains("--forward-subagent-text"))
        let all = await events.events
        let transcript = await events.transcript

        // The sub-agents' own messages stay out of the conversation.
        #expect(transcript.calls.map(\.name) == ["Agent", "Agent"])
        #expect(transcript.texts.count == 3)
        #expect(transcript.turnStatuses == [.completed, .completed, .completed])

        #expect(states(of: Self.foreground, in: all) == ["running/-", "running/running", "running/completed", "completed/completed"])
        #expect(states(of: Self.background, in: all) == ["running/-", "running/running", "completed/running", "completed/completed"])

        let first = transcript.calls[0]
        #expect(first.subagents == [Subagent(
            id: Self.foreground, title: "Count lines in words.txt", role: "general-purpose",
            modelID: "claude-haiku-5-5", status: .completed
        )])
        #expect(first.output == "words.txt has 3 lines (alpha, beta, gamma), though the Read tool also displays an empty line 4.")
        #expect(transcript.calls[1].output == "words.txt contains 3 words.")
        #expect(transcript.calls[1].subagents.first?.modelID == "claude-haiku-5-5")

        let agents = subagentEvents(all)
        #expect(agents.keys.sorted() == [Self.foreground, Self.background].sorted())
        for items in agents.values {
            guard case .user(let prompt) = items.first?.content else { Issue.record("no prompt"); continue }
            #expect(!prompt.text.isEmpty)
            #expect(items.calls.map(\.status) == [.completed])
            #expect(items.texts.count == 1)
        }
        // The background agent's messages arrived after the turn that launched it.
        let secondEnd = all.indices.filter { if case .turnFinished = all[$0] { true } else { false } }[1]
        let firstBackground = all.firstIndex { if case .subagent(Self.background, let event) = $0, case .item(let item) = event, case .tool = item.content { true } else { false } }
        #expect(try #require(firstBackground) > secondEnd)
    }

    @Test func theCLIsOwnTurnIsAnnounced() async throws {
        let (events, _, _) = try await replay()
        let turns = await events.events.compactMap { event in
            switch event {
            case .turnStarted: "started"
            case .turnFinished: "finished"
            default: nil
            }
        }
        #expect(turns == ["finished", "finished", "started", "finished"])
    }

    @Test func historyMatchesLive() async throws {
        let (events, _, _) = try await replay()
        let live = await events.transcript
        let liveAgents = subagentEvents(await events.events)

        let (harness, summary) = try await storedSession()
        let history = try await harness.provider.history(of: summary).items
        #expect(history.replyIDs == live.replyIDs)
        #expect(history.turnStatuses == live.turnStatuses)
        #expect(history.calls.map(\.subagents) == live.calls.map(\.subagents))
        #expect(history.calls.map(\.output) == live.calls.map(\.output))
        #expect(history.calls.map(\.status) == live.calls.map(\.status))

        // Only the session's key can be relied on.
        let bare = SessionSummary(key: summary.key, title: "?", updatedAt: .distantPast)
        for id in [Self.foreground, Self.background] {
            let recorded = try await harness.provider.subagentHistory(id, of: bare).items
            #expect(recorded.map(\.id) == liveAgents[id]?.map(\.id))
            #expect(recorded.map(\.content).map(withoutDuration) == liveAgents[id]?.map(\.content).map(withoutDuration))
        }
        #expect(try await harness.provider.subagentHistory("unknown", of: bare).items.isEmpty)
    }

    /// Live calls are timed by the clock, stored ones by their records.
    private func withoutDuration(_ content: TranscriptItem.Content) -> TranscriptItem.Content {
        guard case .tool(var call) = content else { return content }
        call.durationMs = nil
        return .tool(call)
    }

    @Test func findsAnAgentWithoutItsMetaFile() async throws {
        let (harness, summary) = try await storedSession()
        let agents = harness.directory.appending(path: "-Users-me-demo/\(Self.sessionID)/subagents")
        for file in try FileManager.default.contentsOfDirectory(at: agents, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasSuffix(".meta.json") {
            try FileManager.default.removeItem(at: file)
        }
        let items = try await harness.provider.subagentHistory(Self.foreground, of: summary).items
        #expect(items.calls.map(\.name) == ["Read"])
        // The notification still settles the background agent without the meta file.
        let calls = try await harness.provider.history(of: summary).items.calls
        #expect(calls.map { $0.subagents.first?.status } == [.completed, .completed])
    }

    @Test func unfinishedAgents() async throws {
        let call: JSON = [
            "type": "tool_use", "id": "a1", "name": "Task",
            "input": ["description": "查资料", "subagent_type": "Explore", "prompt": "p"] as JSON,
        ]
        let records = [Record.prompt("1", "开始"), Record.reply("2", message: "m", parent: "1", block: call)]
        let data = Data(records.map { $0.text + "\n" }.joined().utf8)

        let dead = HistoryParser.parse(data, windows: ContextWindows()).items.calls
        #expect(dead.map(\.status) == [.cancelled])
        #expect(dead.first?.subagents.first?.status == .cancelled)

        let done = HistoryParser.parse(data, windows: ContextWindows(), subagents: [
            "a1": SubagentFile(transcript: URL(filePath: "/x"), model: "claude-opus-5-6", isFinished: true),
        ]).items.calls
        #expect(done.first?.subagents.first?.status == .completed)
        #expect(done.first?.subagents.first?.modelID == "claude-opus-5-6")

        // While it runs, its own transcript shows its calls as running and no turn as ended.
        let side = records.map { $0.setting("isSidechain", to: true).text + "\n" }.joined()
        let running = HistoryParser.parse(
            Data(side.utf8), windows: ContextWindows(), subagentID: "p", isFinished: false
        ).items
        #expect(running.calls.map(\.status) == [.running])
        #expect(running.turnStatuses.isEmpty)
    }

    @Test func foldedCompletionSettlesTheAgent() {
        let call: JSON = ["type": "tool_use", "id": "a1", "name": "Agent", "input": ["description": "d"] as JSON]
        let launch = Record.result("3", call: "a1", "Async agent launched successfully.\nagentId: x")
        let notification: JSON = [
            "type": "attachment", "uuid": "4", "attachment": [
                "type": "queued_command",
                "prompt": "<task-notification>\n<tool-use-id>a1</tool-use-id>\n<status>failed</status>\n</task-notification>",
            ] as JSON,
        ]
        let records = [Record.prompt("1", "开始"), Record.reply("2", message: "m", block: call), launch, notification]
        let items = HistoryParser.parse(
            Data(records.map { $0.text + "\n" }.joined().utf8), windows: ContextWindows()
        ).items
        #expect(items.calls.map(\.status) == [.completed])
        #expect(items.calls.first?.output == nil)
        #expect(items.calls.first?.subagents.first?.status == .failed)
        #expect(items.turnStatuses == [.completed])
    }

    @Test func foldedMessagesOfTheUserAreShown() {
        func queued(_ uuid: String, _ prompt: String, _ fields: JSON) -> JSON {
            let attachment = fields.setting("type", to: "queued_command").setting("commandMode", to: "prompt")
                .setting("prompt", to: prompt)
            return ["type": "attachment", "uuid": uuid, "attachment": attachment]
        }
        let records = [
            Record.prompt("1", "开始"), Record.reply("2", message: "m", text: "第一步"),
            queued("3", "插话", ["origin": ["kind": "human"] as JSON]),
            queued("4", "别的会话", ["origin": ["kind": "peer"] as JSON, "isMeta": true]),
            Record.reply("5", message: "n", text: "第二步"),
        ]
        let items = HistoryParser.parse(
            Data(records.map { $0.text + "\n" }.joined().utf8), windows: ContextWindows()
        ).items
        let texts = items.compactMap { item -> String? in
            switch item.content {
            case .user(let message): message.text
            case .assistant(let message): message.text
            default: nil
            }
        }
        #expect(texts == ["开始", "第一步", "插话", "第二步"])
        #expect(items.turnStatuses == [.completed])
    }

    @Test func reportsAreUnwrapped() {
        let wrapped = "[Subagent hand-back] Not a user message. The report follows:\n  第一行\n    缩进\n"
            + "agentId: abc (use SendMessage)\n<usage>total_tokens: 1</usage>"
        #expect(ToolMapping.agentReport(from: wrapped) == "第一行\n  缩进")
        #expect(ToolMapping.agentReport(from: "结果\n<usage>x</usage>") == "结果")
    }

    // MARK: Turns and prompts around background agents

    private func launched(
        _ harness: Harness
    ) async throws -> (any AgentSession, EventCollector) {
        let (session, events) = try await harness.start()
        try await session.send(UserInput(text: "开始"), settings: TurnSettings())
        let transport = harness.transport
        transport.emit(Script.toolUse("a1", "Agent", ["description": "d", "run_in_background": true]))
        transport.emit([
            "type": "system", "subtype": "task_started", "task_id": "agent", "tool_use_id": "a1",
            "task_type": "local_agent", "is_backgrounded": true,
        ])
        transport.emit(Script.toolResult("a1", "Async agent launched successfully."))
        return (session, events)
    }

    @Test func subagentPromptsSurviveTheTurn() async throws {
        let harness = try Harness()
        let (session, events) = try await launched(harness)
        let transport = harness.transport
        transport.emit(
            Script.toolUse("t1", "Bash", ["command": "x"], message: "sub").setting("parent_tool_use_id", to: "a1")
        )
        let permission = Script.permission("r", tool: "Bash", input: ["command": "x"], call: "t1")
        transport.emit(permission.setting("request", to: permission["request"].setting("agent_id", to: "agent")))
        let request = try #require(await events.approval())
        #expect(request.subagentID == "a1")
        #expect(request.itemID == "t1")

        transport.emit(Script.success)
        #expect(await events.turnResult()?.status == .completed)
        // Announced again after the turn, and not answered on the user's behalf.
        #expect(await events.approval(2) == request)
        #expect(!transport.sent.contains { $0["response"]["request_id"].string == "r" })

        await session.respond(to: "r", with: .allow)
        #expect(await transport.waitForSent { $0["response"]["request_id"].string == "r" } != nil)
        _ = await events.first { if case .subagent = $0 { false } else { $0 == .approvalResolved(id: "r") } }

        transport.finish()
        _ = await events.first(timeout: .seconds(2)) { event in
            if case .item(let item) = event, case .tool(let call) = item.content {
                call.subagents.first?.status == .cancelled
            } else {
                false
            }
        }
        #expect(await events.transcript.calls.first?.subagents.first?.status == .cancelled)
        #expect(subagentEvents(await events.events)["a1"]?.calls.map(\.status) == [.cancelled])
    }

    @Test func interruptingTheCLIsOwnTurn() async throws {
        let harness = try Harness()
        let (session, events) = try await launched(harness)
        let transport = harness.transport
        transport.emit(Script.success)
        _ = await events.turnResult()
        transport.emit(["type": "system", "subtype": "init"])
        #expect(await events.first { $0 == .turnStarted } != nil)

        await session.interrupt()
        #expect(await transport.waitForSent { $0["request"]["subtype"].string == "interrupt" } != nil)
        transport.emit([
            "type": "result", "subtype": "error_during_execution", "is_error": true,
            "origin": ["kind": "task-notification"] as JSON,
        ])
        #expect(await events.turnResult(2)?.status == .interrupted)
        // The launched agent was not part of that turn.
        #expect(await events.transcript.calls.first?.subagents.first?.status == .running)
    }

    @Test(arguments: [true, false])
    func sendingDuringTheCLIsOwnTurn(isFoldedIn: Bool) async throws {
        let harness = try Harness()
        let (session, events) = try await launched(harness)
        let transport = harness.transport
        transport.emit(Script.success)
        _ = await events.turnResult()
        transport.emit(["type": "system", "subtype": "init"])
        _ = await events.first { $0 == .turnStarted }

        try await session.send(UserInput(text: "插话"), settings: TurnSettings())
        let sent = await transport.waitForSent { $0["message"]["content"][0]["text"] == "插话" }
        let echo: JSON = ["type": "user", "isReplay": true, "uuid": try #require(sent?["uuid"].string)]
        let ownResult = Script.success.setting("origin", to: ["kind": "task-notification"] as JSON)
        if isFoldedIn {
            transport.emit(echo)
            transport.emit(ownResult)
        } else {
            // Still queued when the CLI's turn ends: the app must stay busy until the next result.
            transport.emit(ownResult)
            #expect(await events.turnResult(2, timeout: .milliseconds(100)) == nil)
            transport.emit(["type": "system", "subtype": "init"])
            transport.emit(echo)
            transport.emit(Script.success)
        }
        #expect(await events.turnResult(2)?.status == .completed)
        #expect(await events.turnResult(3, timeout: .milliseconds(50)) == nil)
        #expect(await events.events.count { $0 == .turnStarted } == 1)
    }
}
