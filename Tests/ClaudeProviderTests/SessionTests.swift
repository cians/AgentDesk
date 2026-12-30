import AgentCore
import Foundation
import ImageIO
import TestSupport
import Testing
import UniformTypeIdentifiers
@testable import ClaudeProvider

struct SessionTests {
    private func started(
        _ harness: Harness, settings: TurnSettings = TurnSettings()
    ) async throws -> (any AgentSession, EventCollector) {
        let (session, events) = try await harness.start(settings: settings)
        try await session.send(UserInput(text: "开始"), settings: settings)
        return (session, events)
    }

    private func decision(_ transport: ScriptedTransport, _ requestID: String) async -> JSON? {
        await transport.waitForSent { $0["response"]["request_id"].string == requestID }?["response"]["response"]
    }

    @Test func launchArguments() async throws {
        let harness = try Harness()
        _ = try await harness.start()
        let fresh = harness.arguments
        let id = try #require(fresh.last)
        #expect(fresh[fresh.count - 2] == "--session-id")
        #expect(UUID(uuidString: id) != nil && id == id.lowercased())
        #expect(!fresh.contains("--model") && !fresh.contains("--effort"))

        let (session, _) = try await harness.start(
            resuming: "abc", settings: TurnSettings(modelID: "m", effort: "max", permissionMode: .fullAccess)
        )
        #expect(session.key == SessionKey(.claude, "abc"))
        #expect(harness.arguments.suffix(6) == ["--model", "m", "--effort", "max", "--resume", "abc"])
        #expect(harness.arguments.contains("bypassPermissions"))
    }

    @Test func hostToolsAreAnMCPServerWhoseTokenStaysOutOfTheArguments() async throws {
        let harness = try Harness()
        let tools = HostTools(tools: [], url: URL(string: "http://127.0.0.1:9/mcp")!, token: "s3cret") { _, _ in
            HostToolResult("")
        }
        _ = try await harness.start(resuming: "abc", hostTools: tools)
        let arguments = harness.arguments
        let index = try #require(arguments.firstIndex(of: "--mcp-config"))
        let server = try JSON(parsing: arguments[index + 1])["mcpServers"]["agentdesk"]
        #expect(server["url"].string == "http://127.0.0.1:9/mcp")
        #expect(server["headers"]["Authorization"].string == "Bearer ${AGENTDESK_TOOLS_TOKEN}")
        #expect(harness.environment == ["AGENTDESK_TOOLS_TOKEN": "s3cret"])
        #expect(!arguments.joined().contains("s3cret"))
        #expect(arguments[arguments.firstIndex(of: "--allowedTools")! + 1] == "mcp__agentdesk")
        // Both options would swallow whatever is not an option.
        #expect(arguments.suffix(2) == ["--resume", "abc"])

        _ = try await harness.start()
        #expect(!harness.arguments.contains("--mcp-config") && harness.environment.isEmpty)
    }

    @Test func sendsOnlyWhatChanged() async throws {
        let harness = try Harness()
        let (session, events) = try await harness.start()
        let transport = harness.transport
        func requests() -> [JSON] {
            transport.sent.filter { $0["type"].string == "control_request" }.map { $0["request"] }.dropFirst().filter {
                $0["subtype"].string != "get_context_usage"
            }
        }
        try await session.send(UserInput(text: "一"), settings: TurnSettings())
        #expect(requests().isEmpty)
        transport.emit(Script.success)
        _ = await events.turnResult()

        let changed = TurnSettings(modelID: "claude-opus-5-6", effort: "high", permissionMode: .plan)
        try await session.send(UserInput(text: "二"), settings: changed)
        #expect(requests() == [
            ["subtype": "set_permission_mode", "mode": "plan"],
            ["subtype": "set_model", "model": "claude-opus-5-6"],
            ["subtype": "apply_flag_settings", "settings": ["effortLevel": "high"] as JSON],
        ])
        // The CLI left plan mode by itself, so it has to be asked again.
        transport.emit(["type": "system", "subtype": "status", "permissionMode": "default"])
        transport.emit(Script.success)
        _ = await events.turnResult(2)
        try await session.send(UserInput(text: "三"), settings: changed)
        #expect(requests().count == 4)
        #expect(requests().last?["mode"].string == "plan")
    }

    @Test func streamsTextAndThinking() async throws {
        let harness = try Harness()
        let (_, events) = try await started(harness)
        let transport = harness.transport
        transport.emit(Script.stream(["type": "message_start", "message": ["id": "m", "model": "x"] as JSON]))
        for (index, type, key) in [(0, "thinking", "thinking"), (1, "text", "text")] {
            transport.emit(Script.stream([
                "type": "content_block_start", "index": index, "content_block": ["type": type] as JSON,
            ]))
            transport.emit(Script.stream([
                "type": "content_block_delta", "index": index,
                "delta": ["type": "\(type)_delta", key: "半"] as JSON,
            ]))
        }
        _ = await events.first { if case .textDelta(let id, _) = $0 { id == "m:1" } else { false } }
        #expect(await events.transcript.map(\.id) == ["m:0", "m:1"])
        #expect(await events.transcript.first?.content == .reasoning(Reasoning(text: "半", isStreaming: true)))

        transport.emit(Script.assistant("m", ["type": "thinking", "thinking": "半成品"]))
        transport.emit(Script.assistant("m", ["type": "text", "text": "半个回答"]))
        // Sub-agent messages are not part of the conversation.
        transport.emit(Script.assistant("sub", ["type": "text", "text": "忽略"]).setting("parent_tool_use_id", to: "t"))
        transport.emit(Script.success)
        _ = await events.turnResult()
        #expect(await events.transcript.map(\.content).dropLast() == [
            .reasoning(Reasoning(text: "半成品")), .assistant(AssistantMessage(text: "半个回答")),
        ])
    }

    @Test func commandOutputHasTheSameIDInHistory() async throws {
        let harness = try Harness()
        let (_, events) = try await started(harness)
        harness.transport.emit(Script.assistant("m", ["type": "text", "text": "## 上下文"])
            .setting("uuid", to: "record-1")
            .setting("local_command_run", to: ["command": "context"] as JSON))
        harness.transport.emit(Script.success)
        _ = await events.turnResult()

        let stored: JSON = [
            "type": "system", "subtype": "local_command", "uuid": "record-1",
            "content": "<local-command-stdout>## 上下文</local-command-stdout>",
        ]
        let history = HistoryParser.parse(Data(stored.text.utf8), windows: ContextWindows()).items
        let live = await events.transcript
        #expect(live.replyIDs == ["record-1"])
        #expect(history.replyIDs == live.replyIDs)
        #expect(history.texts == live.texts)
    }

    @Test func plansReplaceEachOtherWithinATurn() async throws {
        let harness = try Harness()
        let (_, events) = try await started(harness)
        let transport = harness.transport
        func step(_ status: String) -> JSON { [["content": "写代码", "status": status] as JSON] }

        transport.emit(Script.stream([
            "type": "content_block_start", "index": 0,
            "content_block": ["type": "tool_use", "id": "t1", "name": "TodoWrite"] as JSON,
        ]))
        transport.emit(Script.toolUse("t1", "TodoWrite", ["todos": step("pending")]))
        transport.emit(Script.toolResult("t1", "ok"))
        transport.emit(Script.toolUse("t2", "mcp__ccd_turn__update_plan", ["items": step("completed")]))
        transport.emit(Script.success)
        _ = await events.turnResult()

        let transcript = await events.transcript
        #expect(transcript.calls.isEmpty)
        #expect(transcript.first?.id == "t1")
        #expect(transcript.first?.content == .plan(Plan(steps: [.init(title: "写代码", status: .completed)])))
        #expect(transcript.count == 2)
    }

    @Test func denialAndSessionGrant() async throws {
        let harness = try Harness()
        let (session, events) = try await started(harness)
        let transport = harness.transport
        let input: JSON = ["command": "make"]

        transport.emit(Script.toolUse("t1", "Bash", input))
        transport.emit(Script.permission("r1", tool: "Bash", input: input, call: "t1"))
        _ = await events.approval()
        await session.respond(to: "r1", with: .deny(feedback: nil))
        await session.respond(to: "r1", with: .allow)
        #expect(await decision(transport, "r1") == ["behavior": "deny", "message": "用户拒绝了此操作。"])
        transport.emit(Script.toolResult("t1", "用户拒绝了此操作。", isError: true))

        let rule: JSON = ["toolName": "Bash", "ruleContent": "make:*"]
        transport.emit(Script.permission("r2", tool: "Bash", input: input, call: "t2", suggestions: [
            ["type": "addRules", "rules": [rule], "behavior": "allow", "destination": "localSettings"],
            ["type": "setMode", "mode": "acceptEdits", "destination": "session"],
        ]))
        let second = try #require(await events.approval(2))
        #expect(second.sessionGrantLabel == "本会话内不再询问：Bash(make:*)")
        await session.respond(to: "r2", with: .allowForSession)
        // Never written to settings files, and no mode switch the label does not mention.
        #expect(await decision(transport, "r2")?["updatedPermissions"] == [
            ["type": "addRules", "rules": [rule], "behavior": "allow", "destination": "session"] as JSON,
        ])

        transport.emit(Script.success)
        _ = await events.turnResult()
        #expect(await events.transcript.calls.map(\.status) == [.declined])
    }

    @Test(arguments: [(ApprovalDecision.allow, "default"), (.allowForSession, "acceptEdits")])
    func approvingAPlan(choice: ApprovalDecision, mode: String) async throws {
        let harness = try Harness()
        let (session, events) = try await started(harness, settings: TurnSettings(permissionMode: .plan))
        harness.transport.emit(Script.permission("r", tool: "ExitPlanMode", input: ["plan": "# 计划"], call: "t"))
        let request = try #require(await events.approval())
        #expect(request.subject == .plan("# 计划"))
        #expect(request.sessionGrantLabel == "批准并自动接受编辑")
        await session.respond(to: "r", with: choice)
        #expect(await decision(harness.transport, "r")?["updatedPermissions"] == [
            ["type": "setMode", "mode": mode, "destination": "session"] as JSON,
        ])
    }

    @Test func editApprovalUsesTheFileForLineNumbers() async throws {
        let harness = try Harness()
        let file = harness.directory.appending(path: "a.txt")
        try Data("1\n2\n3\n4\n5\n6\n7\n8\nold\n".utf8).write(to: file)
        let (_, events) = try await started(harness)
        let input: JSON = ["file_path": file.path, "old_string": "old", "new_string": "new"]
        harness.transport.emit(Script.permission("r", tool: "Edit", input: input, call: "t"))

        let request = try #require(await events.approval())
        guard case .fileChanges(let changes) = request.subject else { Issue.record("no diff"); return }
        #expect(changes.first?.diff.hasPrefix("@@ -6,4 +6,4 @@") == true)
        #expect(request.itemID == nil)
    }

    @Test func withdrawnAndUnsupportedRequests() async throws {
        let harness = try Harness()
        let (_, events) = try await started(harness)
        let transport = harness.transport
        transport.emit(Script.permission("r", tool: "Other", input: [:], call: "t"))
        _ = await events.approval()
        transport.emit(["type": "control_cancel_request", "request_id": "r"])
        #expect(await events.first { $0 == .approvalResolved(id: "r") } != nil)

        transport.emit(["type": "control_request", "request_id": "h", "request": ["subtype": "hook_callback"] as JSON])
        let answer = await transport.waitForSent { $0["response"]["request_id"].string == "h" }
        #expect(answer?["response"]["subtype"].string == "error")
    }

    @Test func promptsStillOpenWhenTheTurnEndsAreRefused() async throws {
        let harness = try Harness()
        let (_, events) = try await started(harness)
        harness.transport.emit(Script.permission("r", tool: "Bash", input: ["command": "x"], call: "t"))
        _ = await events.approval()
        harness.transport.emit(Script.success)
        _ = await events.turnResult()
        #expect(await decision(harness.transport, "r")?["behavior"] == "deny")
        #expect(await events.first { $0 == .approvalResolved(id: "r") } != nil)
    }

    @Test(arguments: [
        ("You've hit your limit · resets 3pm", JSON.null, AgentError.usageLimit("You've hit your limit · resets 3pm")),
        ("rate limited", JSON(429), .usageLimit("rate limited")),
        ("Invalid API key · Please run /login", JSON.null, .notSignedIn(.claude)),
        ("boom", JSON.null, .requestFailed("boom")),
    ])
    func failedTurns(text: String, status: JSON, expected: AgentError) async throws {
        let harness = try Harness()
        let (_, events) = try await started(harness)
        harness.transport.emit([
            "type": "result", "subtype": "success", "is_error": true, "result": text, "api_error_status": status,
        ])
        let result = await events.turnResult()
        #expect(result?.status == .failed)
        #expect(result?.error == expected)
        #expect(await events.transcript.turnStatuses == [.failed])
    }

    @Test func processDeathEndsTheTurnOnce() async throws {
        let harness = try Harness()
        let (session, events) = try await started(harness)
        let transport = harness.transport
        transport.emit(Script.toolUse("t", "Bash", ["command": "x"]))
        transport.emit(Script.permission("r", tool: "Bash", input: ["command": "x"], call: "t"))
        _ = await events.approval()
        transport.finish(detail: "crashed")

        let result = await events.turnResult()
        #expect(result?.status == .failed)
        #expect(result?.error == .processExited(.claude, detail: "crashed"))
        #expect(await events.first { $0 == .approvalResolved(id: "r") } != nil)
        #expect(await events.transcript.calls.map(\.status) == [.cancelled])
        await session.close()
        #expect(await events.turnResult(2, timeout: .milliseconds(50)) == nil)
        #expect(await events.isFinished)
        await #expect(throws: AgentError.self) {
            try await session.send(UserInput(text: "再来"), settings: TurnSettings())
        }
    }

    @Test func ignoredInterruptKillsTheProcess() async throws {
        let harness = try Harness(interruptTimeout: .milliseconds(50))
        let (session, events) = try await started(harness)
        await session.interrupt()
        #expect(await events.turnResult()?.status == .interrupted)
        #expect(harness.transport.wasTerminated)
        #expect(harness.transport.sent.contains { $0["request"]["subtype"].string == "interrupt" })
    }

    @Test func closingARunningSessionFinishesTheTurn() async throws {
        let harness = try Harness()
        let (_, events) = try await started(harness)
        await harness.provider.shutdown()
        #expect(await events.turnResult()?.status == .interrupted)
        #expect(harness.transport.wasTerminated)
    }

    @Test func turnsStartedByTheCLIDoNotEndTheUsersTurn() async throws {
        let harness = try Harness()
        let (session, events) = try await started(harness)
        let transport = harness.transport
        let reported = Script.success.setting("origin", to: ["kind": "task-notification"] as JSON)
        func echo() async throws -> JSON {
            let sent = await transport.waitForSent { $0["type"].string == "user" && $0["message"]["content"][0]["text"] == "开始" }
            return ["type": "user", "isReplay": true, "uuid": try #require(sent?["uuid"].string)]
        }

        // Queued: the CLI's own turn ends before the message is taken up.
        transport.emit(reported)
        #expect(await events.turnResult(timeout: .milliseconds(100)) == nil)
        transport.emit(try await echo())
        transport.emit(Script.success)
        #expect(await events.turnResult()?.status == .completed)

        // Folded in: the only result carries the CLI's origin.
        try await session.send(UserInput(text: "再来"), settings: TurnSettings())
        let second = await transport.waitForSent { $0["message"]["content"][0]["text"] == "再来" }
        transport.emit(["type": "user", "isReplay": true, "uuid": try #require(second?["uuid"].string)])
        transport.emit(reported)
        #expect(await events.turnResult(2)?.status == .completed)
    }

    @Test(arguments: [true, false])
    func steeredMessageBelongsToTheTurn(isFoldedIn: Bool) async throws {
        let harness = try Harness()
        let (session, events) = try await started(harness)
        let transport = harness.transport
        try await session.steer(UserInput(text: "插话"), id: "s")
        let sent = await transport.waitForSent { $0["message"]["content"][0]["text"] == "插话" }
        #expect(sent?["uuid"] == "s")
        if !isFoldedIn {
            // Too late for this turn: the CLI starts another one with it.
            transport.emit(Script.success)
            #expect(await events.turnResult(timeout: .milliseconds(100)) == nil)
            transport.emit(["type": "system", "subtype": "init"])
        }
        #expect(await !events.events.contains(.steered(id: "s")))
        transport.emit(["type": "user", "isReplay": true, "uuid": "s"])
        transport.emit(Script.success)
        #expect(await events.turnResult()?.status == .completed)
        #expect(await events.events.count { $0 == .steered(id: "s") } == 1)
        #expect(await !events.events.contains(.turnStarted))
    }

    @Test func resultNamesTheMessagesItAnswered() async throws {
        let harness = try Harness()
        let (session, events) = try await started(harness)
        try await session.steer(UserInput(text: "插话"), id: "s")
        harness.transport.emit(Script.success.setting("user_message_uuids", to: ["s"]))
        #expect(await events.turnResult()?.status == .completed)
        #expect(await events.events.contains(.steered(id: "s")))
    }

    @Test func interruptWithdrawsWhatTheTurnHasNotTakenIn() async throws {
        let harness = try Harness()
        let (session, events) = try await started(harness)
        try await session.steer(UserInput(text: "已收下"), id: "a")
        try await session.steer(UserInput(text: "未收下"), id: "b")
        harness.transport.emit(["type": "user", "isReplay": true, "uuid": "a"])
        _ = await events.first { $0 == .steered(id: "a") }
        await session.interrupt()
        let requests = harness.transport.sent.map { $0["request"] }
        let withdrawn = requests.filter { $0["subtype"] == "cancel_async_message" }
        #expect(withdrawn.map { $0["message_uuid"] } == ["b"])
        #expect(requests.last?["subtype"] == "interrupt")
        harness.transport.emit(["type": "result", "subtype": "error_during_execution", "is_error": true])
        #expect(await events.turnResult()?.status == .interrupted)
        #expect(await !events.events.contains(.steered(id: "b")))
        await #expect(throws: AgentError.self) {
            try await session.steer(UserInput(text: "晚了"), id: "c")
        }
    }

    @Test func reportsContextAndNewTitle() async throws {
        let harness = try Harness { message, transport in
            guard message["request"]["subtype"].string == "get_context_usage" else { return false }
            let categories: JSON = [
                ["id": "system_prompt", "name": "System prompt", "tokens": 10, "kind": "used"] as JSON,
                ["id": "messages", "name": "Messages", "tokens": 5, "kind": "used"] as JSON,
                ["id": "free_space", "name": "Free space", "tokens": 85, "kind": "free"] as JSON,
            ]
            transport.emit(Script.success(message, ["categories": categories, "maxTokens": 100, "totalTokens": 15]))
            return true
        }
        let (session, events) = try await started(harness)
        try harness.store([["type": "ai-title", "aiTitle": "新标题"]], session: session.key.id)
        harness.transport.emit(Script.success)

        #expect(await events.first { $0 == .titleChanged("新标题") } != nil)
        let usage = ContextUsage(usedTokens: 15, windowTokens: 100, segments: [
            .init(kind: .instructions, name: "系统提示", tokens: 10),
            .init(kind: .conversation, name: "对话", tokens: 5),
        ])
        #expect(await events.first { $0 == .contextUsage(usage) } != nil)
    }

    @Test func startFailureExplainsItself() async throws {
        let harness = try Harness { _, transport in
            transport.finish(detail: "No conversation found")
            return true
        }
        await #expect(throws: AgentError.processExited(.claude, detail: "No conversation found")) {
            _ = try await harness.start(resuming: "missing")
        }
        await #expect(throws: AgentError.directoryMissing("/nonexistent-agentdesk")) {
            _ = try await harness.provider.startSession(SessionConfiguration(
                directory: "/nonexistent-agentdesk", settings: TurnSettings()
            ))
        }
    }

    @Test func imagesAreSentInAnAcceptedFormat() throws {
        let context = CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let tiff = NSMutableData()
        let destination = CGImageDestinationCreateWithData(tiff, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))

        let input = UserInput(text: "看", attachments: [
            Attachment(kind: .image, name: "a.tiff", dataURL: "data:image/tiff;base64,\((tiff as Data).base64EncodedString())"),
            Attachment(kind: .file, name: "b.txt", path: "/tmp/b.txt"),
        ])
        let content = try UserContent.message(for: input, uuid: "u")["message"]["content"]
        #expect(content[0]["text"].string == "看\n\n附件文件：\n- /tmp/b.txt")
        #expect(content[1]["source"]["media_type"].string == "image/png")
    }
}
