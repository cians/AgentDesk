import AgentCore
import Foundation
import ProcessKit
import Synchronization
import TestSupport
import Testing

@testable import CodexProvider

@Suite struct SessionTests {
    private struct Running {
        var fake: FakeCodex
        var provider: CodexProvider
        var session: any AgentSession
        var events: EventCollector

        func notify(_ method: String, _ params: JSON) {
            fake.notify(method, params.setting("threadId", to: session.key.id))
        }

        func request(_ id: Int, _ method: String, _ params: JSON) {
            fake.request(id, method, params.setting("threadId", to: session.key.id).setting("turnId", to: "turn-1"))
        }

        func completeTurn(_ status: String = "completed", error: JSON? = nil) {
            notify("turn/completed", ["turn": ["id": "turn-1", "status": status, "error": error] as JSON])
        }
    }

    /// A session with a turn running.
    private func running(
        _ handlers: [String: FakeCodex.Handler] = [:], interruptTimeout: Duration = .seconds(10)
    ) async throws -> Running {
        let fake = FakeCodex(handlers)
        let provider = fake.provider(interruptTimeout: interruptTimeout)
        let session = try await provider.startSession(configuration())
        let events = EventCollector(session.events)
        try await session.send(UserInput(text: "hello"), settings: TurnSettings())
        return Running(fake: fake, provider: provider, session: session, events: events)
    }

    @Test func handshakesOnceForConcurrentFirstCalls() async throws {
        let fake = FakeCodex(["model/list": { _ in ["data": [String]()] }])
        let provider = fake.provider()
        async let first = provider.models(refresh: true)
        async let second = provider.models(refresh: true)
        async let third = provider.sessions()
        _ = try await (first, second, third)

        #expect(fake.processes.count == 1)
        #expect(fake.sent("initialize").count == 1)
        #expect(fake.sent("initialized").count == 1)
        let capabilities = try #require(fake.sent("initialize").first)["capabilities"]
        #expect(capabilities["experimentalApi"].bool == true)
        #expect(capabilities["optOutNotificationMethods"].array?.isEmpty == false)
        await provider.shutdown()
    }

    @Test func hostToolsAreAnMCPServerOfTheThread() async throws {
        let fake = FakeCodex()
        let provider = fake.provider()
        var configuration = configuration()
        configuration.hostTools = HostTools(tools: [], url: URL(string: "http://127.0.0.1:9/mcp")!, token: "t") { _, _ in
            HostToolResult("")
        }
        _ = try await provider.startSession(configuration)
        configuration.resuming = "thread-9"
        _ = try await provider.startSession(configuration)
        for method in ["thread/start", "thread/resume"] {
            let server = try #require(fake.sent(method).first)["config"]["mcp_servers.agentdesk"]
            #expect(server["url"].string == "http://127.0.0.1:9/mcp")
            #expect(server["http_headers"]["Authorization"].string == "Bearer t")
            #expect(server["default_tools_approval_mode"].string == "approve")
            #expect(server["tool_timeout_sec"].int == 3_600)
        }
        configuration.hostTools = nil
        _ = try await provider.startSession(configuration)
        #expect(fake.sent("thread/resume").last?["config"].isNull == true)
        await provider.shutdown()
    }

    @Test func retriesAfterAFailedHandshake() async throws {
        let attempts = Counter()
        let fake = FakeCodex(["initialize": { _ in
            attempts.next() == 1 ? ["error": ["code": 1, "message": "boom"] as JSON] : [:]
        }])
        let provider = fake.provider()
        await #expect(throws: AgentError.requestFailed("boom")) { try await provider.sessions() }
        _ = try await provider.sessions()
        #expect(fake.processes.count == 2)
        #expect(fake.processes.first?.wasTerminated == true)
        await provider.shutdown()
    }

    @Test(arguments: [
        (PermissionMode.plan, "on-request", "user", "read-only", "readOnly"),
        (.ask, "untrusted", "user", "workspace-write", "workspaceWrite"),
        (.acceptEdits, "on-request", "user", "workspace-write", "workspaceWrite"),
        (.auto, "on-request", "auto_review", "workspace-write", "workspaceWrite"),
        (.fullAccess, "never", "user", "danger-full-access", "dangerFullAccess"),
    ])
    func mapsPermissionModes(
        mode: PermissionMode, policy: String, reviewer: String, sandbox: String, sandboxPolicy: String
    ) async throws {
        let fake = FakeCodex()
        let provider = fake.provider()
        let session = try await provider.startSession(configuration(mode: mode))
        let image = Attachment(kind: .image, name: "a.png", path: "/tmp/a.png")
        let file = Attachment(kind: .file, name: "b.txt", path: "/tmp/b.txt")
        try await session.send(
            UserInput(text: "look", attachments: [image, file]), settings: TurnSettings(permissionMode: mode)
        )

        let started = try #require(fake.sent("thread/start").first)
        #expect(started["approvalPolicy"].string == policy)
        #expect(started["sandbox"].string == sandbox)
        #expect(started["model"].isNull)
        let turn = try #require(fake.sent("turn/start").first)
        #expect(turn["approvalPolicy"].string == policy)
        #expect(turn["approvalsReviewer"].string == reviewer)
        #expect(turn["sandboxPolicy"]["type"].string == sandboxPolicy)
        #expect(turn["input"] == [
            ["type": "text", "text": "look\n\n附件文件：\n- /tmp/b.txt"] as JSON,
            ["type": "localImage", "path": "/tmp/a.png"] as JSON,
        ])
        await provider.shutdown()
    }

    @Test func refusesAMissingDirectory() async throws {
        let provider = FakeCodex().provider()
        let missing = SessionConfiguration(directory: "/nonexistent-agentdesk", settings: TurnSettings())
        await #expect(throws: AgentError.directoryMissing("/nonexistent-agentdesk")) {
            try await provider.startSession(missing)
        }
    }

    @Test func rejectedTurnThrowsWithoutFinishingATurn() async throws {
        let fake = FakeCodex(["turn/start": { _ in
            ["error": [
                "code": -32_600, "message": "You've hit your limit.",
                "data": ["codexErrorInfo": "usageLimitExceeded"] as JSON,
            ] as JSON]
        }])
        let provider = fake.provider()
        let session = try await provider.startSession(configuration())
        let events = EventCollector(session.events)
        await #expect(throws: AgentError.usageLimit("You've hit your limit.")) {
            try await session.send(UserInput(text: "hi"), settings: TurnSettings())
        }
        await session.close()
        #expect(await events.waitUntilFinished())
        #expect(await events.turnResult(timeout: .milliseconds(20)) == nil)
    }

    @Test func reportsAnExhaustedQuota() async throws {
        let turn = try await running()
        turn.notify("error", [
            "turnId": "turn-1", "willRetry": false, "error": ["message": "You've hit your limit."] as JSON,
        ])
        turn.completeTurn("failed", error: [
            "message": "You've hit your limit.", "codexErrorInfo": "usageLimitExceeded",
        ])

        let result = try #require(await turn.events.turnResult())
        #expect(result.status == .failed)
        #expect(result.error == .usageLimit("You've hit your limit."))
        let items = await turn.events.transcript
        #expect(items.notices == [Notice(level: .error, text: "You've hit your limit.")])
        #expect(items.turnEnds.map(\.status) == [.failed])
        await turn.provider.shutdown()
    }

    @Test func showsRetriesAsOneWarning() async throws {
        let turn = try await running()
        for attempt in 1...2 {
            turn.notify("error", [
                "turnId": "turn-1", "willRetry": true, "error": ["message": "Reconnecting \(attempt)"] as JSON,
            ])
        }
        turn.completeTurn()
        _ = await turn.events.turnResult()
        #expect(await turn.events.transcript.notices == [Notice(level: .warning, text: "Reconnecting 2")])
        await turn.provider.shutdown()
    }

    @Test func steersTheRunningTurn() async throws {
        let turn = try await running()
        try await turn.session.steer(UserInput(text: "use tabs"), id: "s")
        let steer = try #require(turn.fake.sent("turn/steer").first)
        #expect(steer["expectedTurnId"] == "turn-1")
        #expect(steer["input"][0]["text"] == "use tabs")
        #expect(await turn.events.first { $0 == .steered(id: "s") } != nil)
        turn.completeTurn()
        _ = await turn.events.turnResult()
        await #expect(throws: AgentError.self) {
            try await turn.session.steer(UserInput(text: "late"), id: "t")
        }
        await turn.provider.shutdown()
    }

    @Test func refusedSteerIsReported() async throws {
        let turn = try await running(["turn/steer": { _ in ["error": ["code": -1, "message": "no active turn"] as JSON] }])
        await #expect(throws: (any Error).self) {
            try await turn.session.steer(UserInput(text: "x"), id: "s")
        }
        turn.completeTurn()
        #expect(await turn.events.turnResult()?.status == .completed)
        #expect(await !turn.events.events.contains(.steered(id: "s")))
        await turn.provider.shutdown()
    }

    /// The app sends a message again that the turn did not take in by its end.
    @Test func turnDoesNotEndBeforeTheFateOfASteerIsKnown() async throws {
        let turn = try await running(["turn/steer": { _ in .null }])
        async let steered: Void = turn.session.steer(UserInput(text: "x"), id: "s")
        let request = try #require(await turn.fake.transport.waitForSent { $0["method"].string == "turn/steer" })
        turn.completeTurn()
        #expect(await turn.events.turnResult(timeout: .milliseconds(100)) == nil)
        turn.fake.transport.emit(["id": request["id"], "result": ["turnId": "turn-1"] as JSON])
        try await steered
        #expect(await turn.events.turnResult()?.status == .completed)
        let events = await turn.events.events
        let taken = try #require(events.firstIndex(of: .steered(id: "s")))
        let finished = try #require(events.firstIndex { if case .turnFinished = $0 { true } else { false } })
        #expect(taken < finished)
        await turn.provider.shutdown()
    }

    @Test func deniesAnApprovalAndSteersWithTheFeedback() async throws {
        let turn = try await running()
        turn.notify("item/started", ["turnId": "turn-1", "item": [
            "type": "commandExecution", "id": "cmd", "command": "/bin/zsh -lc 'rm -rf build'",
            "status": "inProgress",
        ] as JSON])
        turn.request(7, "item/commandExecution/requestApproval", [
            "itemId": "cmd", "command": "/bin/zsh -lc 'rm -rf build'", "reason": "clean",
        ])
        let approval = try #require(await turn.events.approval())
        #expect(approval.subject == .command("rm -rf build", directory: nil))
        #expect(approval.reason == "clean")
        #expect(approval.itemID == "cmd")
        // Without `availableDecisions` the session grant is possible.
        #expect(approval.sessionGrantLabel != nil)

        await turn.session.respond(to: approval.id, with: .deny(feedback: "keep the cache"))
        #expect(await turn.fake.reply(to: 7)?["result"] == ["decision": "decline"])
        let steer = try #require(await turn.fake.transport.waitForSent { $0["method"].string == "turn/steer" })
        #expect(steer["params"]["expectedTurnId"] == "turn-1")
        #expect(steer["params"]["input"][0]["text"] == "keep the cache")

        turn.notify("item/completed", ["turnId": "turn-1", "item": [
            "type": "commandExecution", "id": "cmd", "command": "/bin/zsh -lc 'rm -rf build'", "status": "declined",
        ] as JSON])
        turn.completeTurn()
        _ = await turn.events.turnResult()
        #expect(await turn.events.transcript.tools.map(\.status) == [.declined])
        #expect(await turn.events.resolvedApprovals == [approval.id])
        await turn.provider.shutdown()
    }

    @Test func cancelsWhenDeclineIsNotOfferedAndGrantsForTheSessionWhenItIs() async throws {
        let turn = try await running()
        turn.request(1, "item/commandExecution/requestApproval", [
            "itemId": "a", "command": "make", "availableDecisions": ["accept", "acceptForSession", "cancel"],
        ])
        let first = try #require(await turn.events.approval(1))
        #expect(first.sessionGrantLabel == "本会话内不再询问")
        await turn.session.respond(to: first.id, with: .allowForSession)
        #expect(await turn.fake.reply(to: 1)?["result"] == ["decision": "acceptForSession"])

        turn.request(2, "item/commandExecution/requestApproval", [
            "itemId": "b", "command": "make", "availableDecisions": ["accept", "cancel"],
        ])
        let second = try #require(await turn.events.approval(2))
        await turn.session.respond(to: second.id, with: .deny(feedback: "no"))
        #expect(await turn.fake.reply(to: 2)?["result"] == ["decision": "cancel"])
        // Cancelling stops the turn, so there is nothing to steer.
        #expect(turn.fake.sent("turn/steer").isEmpty)
        await turn.provider.shutdown()
    }

    @Test func answersUserQuestions() async throws {
        let turn = try await running()
        turn.request(3, "item/tool/requestUserInput", ["itemId": "q", "questions": [
            [
                "id": "db", "header": "Database", "question": "Which one?",
                "options": [["label": "SQLite", "description": "One file"] as JSON],
            ] as JSON,
            ["id": "name", "header": "Name", "question": "Called?", "options": JSON.null] as JSON,
        ]])
        let approval = try #require(await turn.events.approval())
        #expect(approval.subject == .questions([
            UserQuestion(
                id: "db", header: "Database", question: "Which one?",
                options: [.init(label: "SQLite", detail: "One file")]
            ),
            UserQuestion(id: "name", header: "Name", question: "Called?", options: []),
        ]))

        await turn.session.respond(to: "unknown", with: .allow)
        await turn.session.respond(to: approval.id, with: .answers(["db": ["SQLite"], "name": ["app"]]))
        #expect(await turn.fake.reply(to: 3)?["result"] == ["answers": [
            "db": ["answers": ["SQLite"]] as JSON, "name": ["answers": ["app"]] as JSON,
        ] as JSON])
        await turn.provider.shutdown()
    }

    @Test func answersPermissionAndElicitationRequests() async throws {
        let turn = try await running()
        turn.request(1, "item/permissions/requestApproval", [
            "itemId": "p", "cwd": "/tmp", "reason": "needs network",
            "permissions": ["network": ["enabled": true] as JSON, "fileSystem": JSON.null] as JSON,
        ])
        let permissions = try #require(await turn.events.approval(1))
        await turn.session.respond(to: permissions.id, with: .allowForSession)
        #expect(await turn.fake.reply(to: 1)?["result"] == [
            "permissions": ["network": ["enabled": true] as JSON] as JSON, "scope": "session",
        ])

        turn.request(2, "mcpServer/elicitation/request", [
            "serverName": "db", "mode": "form", "message": "Run the query?",
            "requestedSchema": ["type": "object", "properties": [:] as JSON] as JSON,
        ])
        let confirmation = try #require(await turn.events.approval(2))
        #expect(confirmation.subject == .tool(name: "db", input: "Run the query?"))
        await turn.session.respond(to: confirmation.id, with: .allow)
        #expect(await turn.fake.reply(to: 2)?["result"] == ["action": "accept", "content": [:] as JSON])

        // A form that needs input cannot be shown, so it is declined at once.
        turn.request(3, "mcpServer/elicitation/request", [
            "serverName": "db", "mode": "form", "message": "Password?",
            "requestedSchema": ["type": "object", "required": ["password"]] as JSON,
        ])
        #expect(await turn.fake.reply(to: 3)?["result"]["action"] == "decline")
        #expect(await turn.events.approvals.count == 2)
        await turn.provider.shutdown()
    }

    @Test func answersRequestsNobodyHandlesWithAnError() async throws {
        let turn = try await running()
        turn.fake.request(1, "item/fileChange/requestApproval", ["threadId": "someone-else"])
        turn.request(2, "item/tool/call", ["itemId": "x"])
        turn.fake.request(3, "account/chatgptAuthTokens/refresh", [:])
        for id in 1...3 {
            #expect(await turn.fake.reply(to: id)?["error"]["code"].int == -32_601)
        }
        await turn.provider.shutdown()
    }

    @Test func streamsReasoningPartsAndCommandOutput() async throws {
        let turn = try await running()
        for (index, delta) in [(0, "First"), (0, " part"), (1, "Second")] {
            turn.notify("item/reasoning/summaryTextDelta", [
                "turnId": "turn-1", "itemId": "r", "summaryIndex": index, "delta": delta,
            ])
        }
        turn.notify("item/started", ["turnId": "turn-1", "item": [
            "type": "commandExecution", "id": "cmd", "command": "yes", "status": "inProgress",
        ] as JSON])
        for _ in 0..<5 {
            turn.notify("item/commandExecution/outputDelta", [
                "turnId": "turn-1", "itemId": "cmd", "delta": String(repeating: "y", count: 10_000),
            ])
        }
        turn.notify("turn/plan/updated", ["turnId": "turn-1", "plan": [
            ["step": "Look", "status": "completed"] as JSON, ["step": "Fix", "status": "inProgress"] as JSON,
        ]])
        turn.notify("thread/name/updated", ["threadName": "Greeting"])
        turn.completeTurn()
        _ = await turn.events.turnResult()

        let items = await turn.events.transcript
        #expect(items.first?.content == .reasoning(Reasoning(text: "First part\n\nSecond")))
        #expect(items.tools.first?.output?.count == 40_000)
        #expect(items.tools.first?.status == .completed)
        #expect(items.first { $0.id == "plan:turn-1" }?.content == .plan(Plan(steps: [
            .init(title: "Look", status: .completed), .init(title: "Fix", status: .inProgress),
        ])))
        #expect(await turn.events.first { $0 == .titleChanged("Greeting") } != nil)
        await turn.provider.shutdown()
    }

    @Test func endsTheTurnLocallyWhenTheInterruptionIsNeverConfirmed() async throws {
        let turn = try await running(interruptTimeout: .milliseconds(50))
        turn.request(1, "item/commandExecution/requestApproval", ["itemId": "a", "command": "make"])
        let approval = try #require(await turn.events.approval())
        await turn.session.interrupt()

        #expect(await turn.events.turnResult() == TurnResult(status: .interrupted))
        #expect(await turn.events.resolvedApprovals == [approval.id])
        // The late notification must not finish a second turn.
        turn.completeTurn("interrupted")
        try await turn.session.send(UserInput(text: "again"), settings: TurnSettings())
        turn.completeTurn("interrupted")
        turn.notify("turn/completed", ["turn": ["id": "turn-2", "status": "completed"] as JSON])
        #expect(await turn.events.turnResult(2)?.status == .completed)
        await turn.provider.shutdown()
    }

    @Test func takesUpdatesThatArriveAfterACompletedTurn() async throws {
        let turn = try await running()
        let item: JSON = ["type": "commandExecution", "id": "cmd", "command": "serve", "status": "inProgress"]
        turn.notify("item/started", ["turnId": "turn-1", "item": item])
        turn.completeTurn()
        _ = await turn.events.turnResult()
        turn.notify("item/completed", ["turnId": "turn-1", "item": item.setting("status", to: "failed")])
        _ = await turn.events.first { event in
            if case .item(let item) = event, case .tool(let call) = item.content { call.status == .failed } else { false }
        }
        #expect(await turn.events.transcript.tools.map(\.status) == [.failed])
        await turn.provider.shutdown()
    }

    @Test func survivesTheDeathOfTheServer() async throws {
        let turn = try await running()
        turn.notify("item/started", ["turnId": "turn-1", "item": [
            "type": "commandExecution", "id": "cmd", "command": "make", "status": "inProgress",
        ] as JSON])
        turn.fake.transport.finish(detail: "panicked")

        let result = try #require(await turn.events.turnResult())
        #expect(result.status == .failed)
        #expect(result.error == .processExited(.codex, detail: "panicked"))
        #expect(await turn.events.waitUntilFinished())
        #expect(await turn.events.transcript.tools.map(\.status) == [.failed])
        await #expect(throws: AgentError.self) {
            try await turn.session.send(UserInput(text: "more"), settings: TurnSettings())
        }

        let session = try await turn.provider.startSession(configuration(resuming: "thread-1"))
        let events = EventCollector(session.events)
        #expect(turn.fake.processes.count == 2)
        #expect(turn.fake.sent("initialize").count == 2)
        try await session.send(UserInput(text: "again"), settings: TurnSettings())
        turn.fake.notify("turn/completed", [
            "threadId": "thread-1", "turn": ["id": "turn-2", "status": "completed"] as JSON,
        ])
        #expect(await events.turnResult()?.status == .completed)
        await turn.provider.shutdown()
    }

    @Test func failsSendWhenTheServerDiesBeforeAcceptingTheTurn() async throws {
        // `null` leaves the request unanswered.
        let fake = FakeCodex(["turn/start": { _ in .null }])
        let provider = fake.provider()
        let session = try await provider.startSession(configuration())
        let events = EventCollector(session.events)
        let sending = Task { try await session.send(UserInput(text: "hi"), settings: TurnSettings()) }
        _ = await fake.transport.waitForSent { $0["method"].string == "turn/start" }
        fake.transport.finish()

        await #expect(throws: AgentError.processExited(.codex, detail: nil)) { try await sending.value }
        #expect(await events.waitUntilFinished())
        #expect(await events.turnResult(timeout: .milliseconds(20)) == nil)
    }

    @Test func multiplexesTwoSessionsOnOneServer() async throws {
        let fake = FakeCodex()
        let provider = fake.provider()
        let first = try await provider.startSession(configuration())
        let second = try await provider.startSession(configuration())
        let firstEvents = EventCollector(first.events)
        let secondEvents = EventCollector(second.events)
        try await first.send(UserInput(text: "a"), settings: TurnSettings())
        try await second.send(UserInput(text: "b"), settings: TurnSettings())

        for (thread, turn, text) in [("thread-2", "turn-2", "for b"), ("thread-1", "turn-1", "for a")] {
            fake.notify("item/agentMessage/delta", [
                "threadId": thread, "turnId": turn, "itemId": "m-\(turn)", "delta": text,
            ])
            fake.notify("turn/completed", ["threadId": thread, "turn": ["id": turn, "status": "completed"] as JSON])
        }
        _ = await firstEvents.turnResult()
        _ = await secondEvents.turnResult()
        #expect(await firstEvents.transcript.assistantTexts == ["for a"])
        #expect(await secondEvents.transcript.assistantTexts == ["for b"])
        #expect(fake.processes.count == 1)
        await provider.shutdown()
    }

    @Test func shutdownEndsTurnsAndTerminatesTheServer() async throws {
        let turn = try await running()
        await turn.provider.shutdown()

        #expect(await turn.events.turnResult()?.status == .interrupted)
        #expect(await turn.events.waitUntilFinished())
        #expect(turn.fake.transport.wasTerminated)
        #expect(turn.fake.sent("thread/unsubscribe").isEmpty)
    }

    @Test func closingUnsubscribesWithoutArchiving() async throws {
        let turn = try await running()
        await turn.session.close()
        await turn.session.close()

        #expect(await turn.events.turnResult()?.status == .interrupted)
        #expect(await turn.events.waitUntilFinished())
        let methods = turn.fake.transport.sent.compactMap { $0["method"].string }
        #expect(methods.suffix(2) == ["turn/interrupt", "thread/unsubscribe"])
        #expect(!methods.contains { $0.hasPrefix("thread/archive") || $0.hasPrefix("thread/delete") })
        await turn.provider.shutdown()
    }

    @Test func resumingSeedsTheContextFromTheRollout() async throws {
        let rollout = try Rollout([Rollout.tokenCount(used: 1_100, input: 1_000), Rollout.tokenCount(used: 5_000)])
        defer { rollout.delete() }
        let thread: JSON = ["id": "old", "preview": "abcdefgh", "path": rollout.path]
        let fake = FakeCodex(["thread/resume": { _ in ["thread": thread] }])
        let provider = fake.provider()
        let session = try await provider.startSession(configuration(resuming: "old"))

        #expect(session.key.id == "old")
        #expect(fake.sent("thread/resume").first?["excludeTurns"].bool == true)
        #expect(fake.sent("thread/start").isEmpty)
        let usage = try #require(await session.contextUsage())
        #expect(usage.usedTokens == 5_000)
        #expect(usage.tokens(of: .instructions) == 998)
        await provider.shutdown()
    }
}

private final class Counter: Sendable {
    private let value = Mutex(0)
    func next() -> Int { value.withLock { $0 += 1; return $0 } }

    @Test func resumingWaitsForAThreadThatIsStillClosing() async throws {
        let attempts = Mutex(0)
        let codex = FakeCodex(["thread/resume": { params in
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt == 1 {
                return ["error": ["code": -32600, "message": "thread t is closing; retry thread/resume"] as JSON]
            }
            return ["thread": ["id": params["threadId"]] as JSON]
        }])
        let session = try await codex.provider().startSession(
            SessionConfiguration(directory: "/tmp", resuming: "t", settings: TurnSettings())
        )
        #expect(session.key.id == "t")
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test func threadOpenElsewhereIsExplained() async throws {
        let codex = FakeCodex(["thread/resume": { _ in
            ["error": ["code": -32600, "message": "thread t already has an active writer"] as JSON]
        }])
        let error = await #expect(throws: AgentError.self) {
            _ = try await codex.provider().startSession(
                SessionConfiguration(directory: "/tmp", resuming: "t", settings: TurnSettings())
            )
        }
        #expect(error?.localizedDescription.contains("其他窗口或终端") == true)
    }
}
