import AgentCore
import Foundation
import TestSupport
import Testing

@testable import AntigravityProvider

private let recordedID = "9903f99a-8676-41b8-91d5-45726c381de1"

@Suite struct ReplayTests {
    @Test func turnWithPermissionsAndCancellation() async throws {
        let gemini = try GeminiDirectory()
        let recording = try Recording("turn-permissions-cancel")
        let agy = FakeAgy(responder: recording.respond)
        let provider = agy.provider(gemini)

        let settings = TurnSettings(effort: "low")
        let session = try await provider.startSession(
            SessionConfiguration(directory: gemini.workspace, settings: settings)
        )
        #expect(session.key == SessionKey(.antigravity, recordedID))
        let events = EventCollector(session.events)

        try await session.send(UserInput(text: "Create a file named hello.txt"), settings: settings)
        let write = try await events.approval(1)
        guard case .fileChanges(let changes) = write.subject else {
            Issue.record("expected a file change, got \(write.subject)")
            return
        }
        #expect(changes.map(\.path) == ["/Users/me/demo/hello.txt"])
        #expect(changes.first?.kind == .add)
        #expect(write.sessionGrantLabel == nil)
        #expect(await events.tools.first?.status == .awaitingApproval)
        await session.respond(to: write.id, with: .allow)

        let command = try await events.approval(2)
        #expect(command.subject == .command(
            "cat hello.txt | tr a-z A-Z > up.txt && cat up.txt", directory: gemini.workspace
        ))
        #expect(command.reason == "Uppercase hello.txt into up.txt")
        await session.respond(to: command.id, with: .allow)

        let first = try #require(await events.turnResult(1))
        #expect(first.status == .completed)
        #expect(first.error == nil)

        let tools = await events.tools
        #expect(tools.map(\.kind) == [.edit, .command])
        #expect(tools.map(\.status) == [.completed, .completed])
        #expect(tools[0].title == "/Users/me/demo/hello.txt")
        #expect(tools[0].fileChanges.first?.additions == 1)
        #expect(tools[0].output == nil)
        #expect(tools[1].output == "HI THERE")
        #expect(tools[1].exitCode == 0)
        let answer = try #require(await events.answers.first)
        #expect(answer.hasPrefix("Created [hello.txt]("))
        #expect(answer.hasSuffix("producing `HI THERE`."))

        let transport = try agy.transport()
        let replies = transport.sent.filter { $0["method"].isNull }
        #expect(replies.map { $0["id"].string } == ["1", "2"])
        #expect(replies.map { $0["result"]["outcome"]["optionId"].string } == ["allow", "allow"])
        // The model stays as it is and the mode is already right, so only the level is set.
        let options = transport.sent.filter { $0["method"].string == "session/set_config_option" }
        #expect(options.map { $0["params"]["configId"].string } == ["thought_level"])

        try await session.send(UserInput(text: "Write the numbers 1 to 300"), settings: settings)
        _ = await events.first { if case .textDelta(let id, _) = $0 { id == "assistant-step-7" } else { false } }
        await session.interrupt()
        let second = try #require(await events.turnResult(2))
        #expect(second.status == .interrupted)
        #expect(await events.answers.last == "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19")

        let transcript = await events.transcript
        let ends = transcript.compactMap { if case .turnEnd(let summary) = $0.content { summary } else { nil } }
        #expect(ends.map(\.status) == [.completed, .interrupted])
        #expect(ends.allSatisfy { $0.durationMs != nil })
        #expect(!transcript.contains { item in
            if case .assistant(let message) = item.content { message.isStreaming } else { false }
        })

        let all = await events.events
        #expect(all.filter { if case .titleChanged = $0 { true } else { false } }
            == [.titleChanged("Create hello.txt and transform text")])
        #expect(all.filter { if case .commandsChanged = $0 { true } else { false } }.count == 1)
        #expect(all.filter { if case .approvalResolved = $0 { true } else { false } }.count == 2)

        let usage = try #require(await session.contextUsage())
        #expect(usage.usedTokens == 17_688)
        #expect(usage.windowTokens == 1_048_576)
        #expect(usage.isBreakdownEstimated)
        // The first request of the session, less its prompt.
        #expect(usage.tokens(of: .instructions) == 17_179 - "Create a file named hello.txt".estimatedTokenCount)

        await session.close()
        await provider.shutdown()
        #expect(transport.wasTerminated)
    }

    @Test func historyFromAReplay() async throws {
        let gemini = try GeminiDirectory()
        let log = AntigravityStore.cli.transcriptLog(recordedID, in: gemini.url)
        try gemini.write("""
            {"type":"USER_INPUT","content":"<USER_REQUEST>hi</USER_REQUEST>"}
            {"type":"PLANNER_RESPONSE","input_tokens":17000,"cache_read_tokens":179}
            {"type":"PLANNER_RESPONSE","input_tokens":5,"cache_read_tokens":5}

            """, to: log)
        let recording = try Recording("session-load")
        let agy = FakeAgy(responder: recording.respond)
        let summary = SessionSummary(
            key: SessionKey(.antigravity, recordedID), title: "t", directory: "/Users/me/missing", updatedAt: .now
        )

        let history = try await agy.provider(gemini).history(of: summary)

        #expect(history.items.map(\.id) == [
            "user-1", "call_9366911925347302066", "call_5775021741651053787", "assistant-step-5", "turn-end-1",
            "user-2", "assistant-step-7", "turn-end-2",
        ])
        let tools = history.items.compactMap { if case .tool(let call) = $0.content { call } else { nil } }
        #expect(tools.map(\.status) == [.completed, .completed])
        #expect(tools[0].fileChanges.first?.diff == "@@ -0,0 +1,1 @@\n+hi there")
        #expect(tools[1].output == "HI THERE")
        guard case .user(let first) = history.items[0].content else {
            Issue.record("expected the prompt first")
            return
        }
        #expect(first.text.hasPrefix("Create a file named hello.txt"))
        #expect(history.items.allSatisfy { item in
            if case .assistant(let message) = item.content { !message.isStreaming } else { true }
        })

        let usage = try #require(history.contextUsage)
        #expect(usage.usedTokens == 17_688)
        #expect(usage.tokens(of: .instructions) == 17_179 - first.text.estimatedTokenCount)

        let sent = try agy.transport().sent
        #expect(sent.compactMap { $0["method"].string } == ["initialize", "session/load", "session/close"])
        // The recorded directory is gone, so the replay runs somewhere that exists.
        let cwd = try #require(sent[1]["params"]["cwd"].string)
        #expect(FileManager.default.fileExists(atPath: cwd))
    }
}

@Suite struct SessionTests {
    private struct Running {
        let gemini: GeminiDirectory
        let agy: FakeAgy
        let provider: AntigravityProvider
        let session: any AgentSession
        let events: EventCollector
        let transport: ScriptedTransport
        let settings: TurnSettings

        func emit(_ content: JSON) {
            transport.emit(update(session.key.id, content))
        }

        func finish(_ prompt: JSON, _ stopReason: String = "end_turn") {
            transport.emit(response(prompt, ["stopReason": stopReason]))
        }
    }

    private func start(
        mode: PermissionMode = .ask, interruptTimeout: Duration = .seconds(10), send: Bool = true
    ) async throws -> Running {
        let gemini = try GeminiDirectory()
        let agy = FakeAgy()
        let provider = agy.provider(gemini, interruptTimeout: interruptTimeout)
        let settings = TurnSettings(permissionMode: mode)
        let session = try await provider.startSession(
            SessionConfiguration(directory: gemini.workspace, settings: settings)
        )
        let events = EventCollector(session.events)
        if send { try await session.send(UserInput(text: "go"), settings: settings) }
        return Running(
            gemini: gemini, agy: agy, provider: provider, session: session, events: events,
            transport: try agy.transport(), settings: settings
        )
    }

    @Test func appliesSettingsThatDiffer() async throws {
        let run = try await start(send: false)
        let settings = TurnSettings(modelID: "model-b", effort: "medium", permissionMode: .plan)
        try await run.session.send(UserInput(text: "go"), settings: settings)
        let sent = run.transport.sent.filter { $0["method"].string == "session/set_config_option" }
        // "medium" is not offered for the model, so it is left alone.
        #expect(sent.map { $0["params"]["configId"].string } == ["model", "mode"])
        #expect(sent.map { $0["params"]["value"].string } == ["model-b", "plan"])
        run.finish(try await prompt(on: run.transport))
        #expect(await run.events.turnResult()?.status == .completed)
    }

    @Test func denialWithFeedbackSendsItAsTheNextPrompt() async throws {
        let run = try await start()
        let first = try await prompt(on: run.transport)
        run.emit(commandCall("call-1", status: "pending", command: "rm -rf build"))
        run.transport.emit(permission(
            run.session.key.id, requestID: "7", toolCall: commandCall("call-1", status: "pending", command: "rm -rf build")
        ))
        let request = try await run.events.approval()
        await run.session.respond(to: request.id, with: .deny(feedback: "keep the build folder"))
        let reply = try #require(await run.transport.waitForSent { $0["id"].string == "7" })
        #expect(reply["result"]["outcome"]["optionId"].string == "deny")
        #expect(await run.events.toolStatus(.declined))

        run.emit(commandCall("call-1", status: "failed", command: "rm -rf build"))
        run.finish(first)
        let second = try await prompt(2, on: run.transport)
        #expect(second["params"]["prompt"][0]["text"].string == "keep the build folder")
        #expect(await run.events.events.allSatisfy { if case .turnFinished = $0 { false } else { true } })

        run.emit(chunk("understood", id: "step-3"))
        run.finish(second)
        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await run.events.tools.first?.status == .declined)
        #expect(await run.events.answers == ["understood"])
    }

    /// As recorded: the first prompt is answered as soon as the second takes the turn over.
    @Test func promptDuringATurnTakesItOver() async throws {
        let run = try await start()
        let first = try await prompt(on: run.transport)
        run.emit(commandCall("call-1", status: "in_progress", command: "sleep 6"))
        // A step that begins after the message counts as having seen it.
        _ = await run.events.first { if case .item = $0 { true } else { false } }
        try await run.session.steer(UserInput(text: "also this"), id: "s")
        let second = try await prompt(2, on: run.transport)
        #expect(second["params"]["prompt"][0]["text"].string == "also this")
        run.finish(first)
        run.emit(commandCall("call-1", status: "completed", command: "sleep 6"))
        #expect(await run.events.turnResult(timeout: .milliseconds(100)) == nil)
        #expect(await !run.events.events.contains(.steered(id: "s")))

        run.emit(chunk("done", id: "step-3"))
        #expect(await run.events.first { $0 == .steered(id: "s") } != nil)
        run.finish(second)
        #expect(await run.events.turnResult()?.status == .completed)
        let events = await run.events.events
        let taken = try #require(events.firstIndex(of: .steered(id: "s")))
        let answer = try #require(events.firstIndex {
            if case .item(let item) = $0, case .assistant = item.content { true } else { false }
        })
        #expect(taken < answer)
        await #expect(throws: AgentError.self) {
            try await run.session.steer(UserInput(text: "late"), id: "t")
        }
    }

    @Test func stoppingBeforeTheNextStepLeavesTheMessageToTheApp() async throws {
        let run = try await start()
        let first = try await prompt(on: run.transport)
        run.emit(chunk("wri", id: "step-1"))
        _ = await run.events.first { if case .item = $0 { true } else { false } }
        try await run.session.steer(UserInput(text: "also this"), id: "s")
        let second = try await prompt(2, on: run.transport)
        run.finish(first)
        // Still the step that was under way.
        run.emit(chunk("ting", id: "step-1"))
        await run.session.interrupt()
        run.transport.emit(["id": second["id"], "result": ["stopReason": "cancelled"] as JSON])
        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(await !run.events.events.contains(.steered(id: "s")))
    }

    @Test func refusedPromptLeavesTheTurnAlone() async throws {
        let run = try await start()
        let first = try await prompt(on: run.transport)
        try await run.session.steer(UserInput(text: "also this"), id: "s")
        let second = try await prompt(2, on: run.transport)
        run.transport.emit(["id": second["id"], "error": ["code": -32600, "message": "busy"] as JSON])
        #expect(await run.events.turnResult(timeout: .milliseconds(100)) == nil)
        run.finish(first)
        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await !run.events.events.contains(.steered(id: "s")))
    }

    @Test func fullAccessAllowsWithoutAsking() async throws {
        let run = try await start(mode: .fullAccess)
        let request = try await prompt(on: run.transport)
        run.transport.emit(permission(
            run.session.key.id, requestID: "1", toolCall: commandCall("call-1", status: "pending")
        ))
        let reply = try #require(await run.transport.waitForSent { $0["id"].string == "1" })
        #expect(reply["result"]["outcome"]["optionId"].string == "allow")
        run.emit(commandCall("call-1", status: "completed"))
        run.finish(request)
        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await run.events.approvals.isEmpty)
        #expect(!run.transport.sent.contains { $0["method"].string == "session/set_config_option" })
    }

    @Test func hostToolsAreAnMCPServerThatNeedsNoApproval() async throws {
        let gemini = try GeminiDirectory()
        let agy = FakeAgy()
        let provider = agy.provider(gemini)
        let settings = TurnSettings(permissionMode: .ask)
        let tools = HostTools(tools: [], url: URL(string: "http://127.0.0.1:9/mcp")!, token: "t") { _, _ in
            HostToolResult("")
        }
        let session = try await provider.startSession(
            SessionConfiguration(directory: gemini.workspace, settings: settings, hostTools: tools)
        )
        let events = EventCollector(session.events)
        // Reading the history loads the session again, which must not take the tools away.
        _ = try await provider.history(of: SessionSummary(key: session.key, title: "", updatedAt: .now))
        let transport = try agy.transport()
        for method in ["session/new", "session/load"] {
            let request = try #require(transport.sent.first { $0["method"].string == method })
            let server = request["params"]["mcpServers"][0]
            #expect(server["type"].string == "http" && server["name"].string == "agentdesk")
            #expect(server["url"].string == "http://127.0.0.1:9/mcp")
            #expect(server["headers"][0]["value"].string == "Bearer t")
        }

        try await session.send(UserInput(text: "go"), settings: settings)
        _ = try await prompt(on: transport)
        func ask(_ id: String, server: String) {
            transport.emit(permission(session.key.id, requestID: id, toolCall: [
                "toolCallId": JSON("call-" + id), "name": "call_mcp_tool", "kind": "execute", "status": "pending",
                "rawInput": ["ServerName": server, "ToolName": "list_sessions"] as JSON,
            ]))
        }
        ask("ours", server: "agentdesk")
        ask("other", server: "docs")
        _ = try await events.approval()
        #expect(await events.approvals.count == 1)
        let reply = try #require(await transport.waitForSent { $0["id"].string == "ours" })
        #expect(reply["result"]["outcome"]["optionId"].string == "allow")
        await provider.shutdown()
    }

    @Test func allowForSessionUsesAllowAlways() async throws {
        let run = try await start()
        _ = try await prompt(on: run.transport)
        run.transport.emit(permission(
            run.session.key.id, requestID: "1", toolCall: commandCall("call-1", status: "pending"),
            options: [
                ("allow", "allow_once", "Allow"),
                ("saved", "allow_always", "Always allow (Persist to settings)"),
                ("conversation", "allow_always", "Always allow in this conversation"),
                ("deny", "reject_once", "Deny"),
            ]
        ))
        let request = try await run.events.approval()
        #expect(request.sessionGrantLabel == "本会话内不再询问")
        await run.session.respond(to: request.id, with: .allowForSession)
        let reply = try #require(await run.transport.waitForSent { $0["id"].string == "1" })
        #expect(reply["result"]["outcome"]["optionId"].string == "conversation")
        #expect(await run.events.toolStatus(.running))
    }

    @Test func grantsThatOutliveTheSessionAreNotOffered() async throws {
        let run = try await start()
        _ = try await prompt(on: run.transport)
        run.transport.emit(permission(
            run.session.key.id, requestID: "1", toolCall: commandCall("call-1", status: "pending"),
            options: [("saved", "allow_always", "Always allow (Persist to settings)")]
        ))
        #expect(try await run.events.approval().sessionGrantLabel == nil)
    }

    @Test(arguments: [
        ("RESOURCE_EXHAUSTED: quota exceeded, resets in 2h", "usage"),
        ("Authentication required", "auth"),
        ("MODEL_CAPACITY_EXHAUSTED (code 429)", "other"),
    ])
    func failedPrompts(message: String, kind: String) async throws {
        let run = try await start()
        run.transport.emit(failure(try await prompt(on: run.transport), code: -32_603, message))
        let result = try #require(await run.events.turnResult())
        #expect(result.status == .failed)
        switch result.error {
        case .usageLimit(let text): #expect(kind == "usage" && text.hasSuffix(message))
        case .notSignedIn: #expect(kind == "auth")
        case .requestFailed: #expect(kind == "other")
        default: Issue.record("unexpected \(String(describing: result.error))")
        }
    }

    @Test func refusalCompletesWithAWarning() async throws {
        let run = try await start()
        run.finish(try await prompt(on: run.transport), "refusal")
        #expect(await run.events.turnResult()?.status == .completed)
        let transcript = await run.events.transcript
        #expect(transcript.contains { item in
            if case .notice(let notice) = item.content { notice.level == .warning } else { false }
        })
    }

    @Test func processDeathFailsTheTurnAndTheNextCallRestarts() async throws {
        let run = try await start()
        _ = try await prompt(on: run.transport)
        run.emit(commandCall("call-1", status: "in_progress"))
        _ = await run.events.first { if case .item = $0 { true } else { false } }
        run.transport.finish(detail: "boom")

        let result = try #require(await run.events.turnResult())
        #expect(result.status == .failed)
        #expect(result.error == .processExited(.antigravity, detail: "boom"))
        #expect(await run.events.tools.first?.status == .failed)
        _ = await run.events.first(timeout: .milliseconds(200)) { _ in false }
        #expect(await run.events.isFinished)
        await #expect(throws: AgentError.processExited(.antigravity, detail: "boom")) {
            try await run.session.send(UserInput(text: "again"), settings: run.settings)
        }

        let next = try await run.provider.startSession(
            SessionConfiguration(directory: run.gemini.workspace, settings: run.settings)
        )
        #expect(run.agy.starts == [["acp"], ["acp"]])
        await next.close()
    }

    @Test func interruptCancelsOpenRequestsAndGivesUpAfterTheTimeout() async throws {
        let run = try await start(interruptTimeout: .milliseconds(50))
        let first = try await prompt(on: run.transport)
        run.transport.emit(permission(
            run.session.key.id, requestID: "1", toolCall: commandCall("call-1", status: "pending")
        ))
        let request = try await run.events.approval()
        await run.session.interrupt()

        let reply = try #require(await run.transport.waitForSent { $0["id"].string == "1" })
        #expect(reply["result"]["outcome"]["outcome"].string == "cancelled")
        let methods = run.transport.sent.compactMap { $0["method"].string }
        #expect(methods.last == "session/cancel")
        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(await run.events.events.contains(.approvalResolved(id: request.id)))
        #expect(await run.events.tools.first?.status == .cancelled)

        // What the abandoned prompt still produces is not part of the transcript.
        run.emit(chunk("too late", id: "step-9"))
        run.finish(first)
        // A title still counts, and shows that the messages before it have been handled.
        run.emit(["sessionUpdate": "session_info_update", "title": "handled"])
        #expect(await run.events.first { $0 == .titleChanged("handled") } != nil)
        try await run.session.send(UserInput(text: "next"), settings: run.settings)
        let second = try await prompt(2, on: run.transport)
        run.emit(chunk("fresh", id: "step-11"))
        run.finish(second)
        #expect(await run.events.turnResult(2)?.status == .completed)
        #expect(await run.events.answers == ["fresh"])
    }

    @Test func closingDuringATurnStillFinishesIt() async throws {
        let run = try await start()
        _ = try await prompt(on: run.transport)
        await run.session.close()
        await run.session.close()
        #expect(await run.events.turnResult()?.status == .interrupted)
        #expect(run.transport.sent.compactMap { $0["method"].string }.suffix(2)
            == ["session/cancel", "session/close"])
    }

    @Test func sessionsShareOneServer() async throws {
        let gemini = try GeminiDirectory()
        let agy = FakeAgy()
        let provider = agy.provider(gemini)
        let configuration = SessionConfiguration(directory: gemini.workspace, settings: TurnSettings())
        async let first = provider.startSession(configuration)
        async let second = provider.startSession(configuration)
        let sessions = try await [first, second]
        let events = sessions.map { EventCollector($0.events) }
        for session in sessions {
            try await session.send(UserInput(text: session.key.id), settings: configuration.settings)
        }
        let transport = try agy.transport()
        #expect(agy.starts == [["acp"]])
        #expect(transport.sent.filter { $0["method"].string == "initialize" }.count == 1)

        _ = try await prompt(2, on: transport)
        for request in transport.sent where request["method"].string == "session/prompt" {
            let id = try #require(request["params"]["sessionId"].string)
            transport.emit(update(id, chunk("for \(id)", id: "step-1")))
            transport.emit(response(request, ["stopReason": "end_turn"]))
        }
        for (session, events) in zip(sessions, events) {
            #expect(await events.turnResult()?.status == .completed)
            #expect(await events.answers == ["for \(session.key.id)"])
        }
    }

    @Test func refusesUnknownServerRequests() async throws {
        let run = try await start(send: false)
        run.transport.emit(["jsonrpc": "2.0", "id": "x", "method": "fs/read_text_file", "params": [:] as JSON])
        let reply = try #require(await run.transport.waitForSent { $0["id"].string == "x" })
        #expect(reply["error"]["code"].int == -32_601)
    }

    @Test func startingNeedsAnExistingDirectory() async throws {
        let gemini = try GeminiDirectory()
        let agy = FakeAgy()
        await #expect(throws: AgentError.directoryMissing("/no/such/directory")) {
            _ = try await agy.provider(gemini).startSession(
                SessionConfiguration(directory: "/no/such/directory", settings: TurnSettings())
            )
        }
        #expect(agy.starts.isEmpty)
    }
}

@Suite struct StoreTests {
    @Test func desktopConversationsUseTheirOwnServer() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .desktop)
        try gemini.addSummary("desk", to: .desktop)
        // Known only by its file.
        try gemini.write("", to: AntigravityStore.desktop.conversationFile("filed", in: gemini.url))
        let agy = FakeAgy(responder: FakeAgy.standardResponder { id, transport in
            transport.emit(update(id, [
                "sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "from \(id)"] as JSON,
            ]))
        })
        let provider = agy.provider(gemini)

        for id in ["desk", "filed", "elsewhere"] {
            let history = try await provider.history(of: SessionSummary(
                key: SessionKey(.antigravity, id), title: id, updatedAt: .now
            ))
            #expect(history.items.map(\.id) == ["user-1", "turn-end-1"])
            #expect(history.contextUsage?.usedTokens == 100)
        }
        let session = try await provider.startSession(
            SessionConfiguration(directory: gemini.workspace, resuming: "desk", settings: TurnSettings())
        )

        #expect(agy.starts == [["acp", "--app-data-dir", "antigravity"], ["acp"]])
        let desktop = try agy.transport(0).sent
        #expect(desktop.filter { $0["method"].string == "session/resume" }.count == 1)
        await session.close()
    }

    /// `agy` keeps what it has read for ever and would overwrite what others added meanwhile.
    @Test func conversationContinuedElsewhereNeedsANewProcess() async throws {
        let gemini = try GeminiDirectory()
        try gemini.createSummaries(store: .desktop)
        try gemini.addSummary("desk", to: .desktop)
        let agy = FakeAgy()
        let provider = agy.provider(gemini)
        let summary = SessionSummary(key: SessionKey(.antigravity, "desk"), title: "t", updatedAt: .now)
        let configuration = SessionConfiguration(
            directory: gemini.workspace, resuming: "desk", settings: TurnSettings()
        )
        let before = try #require(await provider.lastChange(of: summary))
        _ = try await provider.history(of: summary)
        let other = try await provider.startSession(
            SessionConfiguration(directory: gemini.workspace, settings: TurnSettings())
        )
        #expect(agy.starts.count == 2)

        try gemini.execute(
            "UPDATE conversation_summaries SET last_modified_time = '2026-12-21 10:00:00+00:00'", store: .desktop
        )
        #expect(try #require(await provider.lastChange(of: summary)) > before)
        _ = try await provider.history(of: summary)
        #expect(agy.starts.count == 3)
        #expect(try agy.transport(0).wasTerminated)

        // Nothing happened since, so the process may continue; afterwards its copy is its own.
        let session = try await provider.startSession(configuration)
        #expect(agy.starts.count == 3)
        _ = try await provider.history(of: summary)
        #expect(agy.starts.count == 3)
        await session.close()
        _ = try await provider.history(of: summary)
        #expect(agy.starts.count == 4)
        // The CLI's server is not concerned.
        #expect(try !agy.transport(1).wasTerminated)
        await other.close()
        await provider.shutdown()
    }

    @Test func historyOfALiveSessionLeavesItOpen() async throws {
        let gemini = try GeminiDirectory()
        let agy = FakeAgy(responder: FakeAgy.standardResponder { id, transport in
            transport.emit(update(id, chunk("replayed", id: "step-1")))
        })
        let provider = agy.provider(gemini)
        let session = try await provider.startSession(
            SessionConfiguration(directory: gemini.workspace, settings: TurnSettings())
        )
        let events = EventCollector(session.events)

        let history = try await provider.history(of: SessionSummary(
            key: session.key, title: "t", directory: "/", updatedAt: .now
        ))

        #expect(history.items.map(\.id) == ["assistant-step-1", "turn-end-0"])
        let sent = try agy.transport().sent
        #expect(!sent.contains { $0["method"].string == "session/close" })
        let load = try #require(sent.first { $0["method"].string == "session/load" })
        #expect(load["params"]["cwd"].string == gemini.workspace)
        // The replay goes to the history, not into the running transcript.
        #expect(await events.transcript.isEmpty)
    }

    @Test func missingConversationFails() async throws {
        let gemini = try GeminiDirectory()
        let standard = FakeAgy.standardResponder()
        let agy = FakeAgy(responder: { message, transport in
            if message["method"].string == "session/load" {
                transport.emit(failure(message, code: -32_002, "Resource not found"))
            } else {
                standard(message, transport)
            }
        })
        await #expect(throws: AgentError.requestFailed("Antigravity 中找不到这个会话。")) {
            _ = try await agy.provider(gemini).history(of: SessionSummary(
                key: SessionKey(.antigravity, "gone"), title: "t", updatedAt: .now
            ))
        }
    }
}
