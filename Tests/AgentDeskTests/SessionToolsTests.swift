import AgentCore
import Foundation
import Testing
@testable import AgentDesk

/// Every app model owns two web views, so these run one after the other.
@Suite(.serialized)
struct SessionToolsTests {
    let app = TestApp()
    private var tools: SessionTools { app.model.sessionTools }

    /// A session with a turn running, whose agent can call the tools.
    private func caller(
        _ provider: ProviderID = .claude, mode: PermissionMode = .auto, text: String = "监控一下"
    ) async -> Conversation {
        app.model.newSessionSettings.permissionMode = mode
        let conversation = app.startSession(text, with: provider)
        await eventually { stub(provider).live.first?.sent.isEmpty == false }
        return conversation
    }

    private func stub(_ id: ProviderID) -> StubProvider { app.instances[id]!.last! }

    /// Answers the next question of the tools with `decision`.
    private func call(
        _ name: String, _ arguments: JSON, from conversation: Conversation, deciding decision: ApprovalDecision? = nil
    ) async -> HostToolResult {
        let result = Task { await tools.call(name, arguments, from: conversation) }
        if let decision {
            await eventually { !conversation.approvals.isEmpty }
            if let request = conversation.approvals.first { conversation.respond(to: request, with: decision) }
        }
        return await result.value
    }

    private func asks(_ id: String, _ question: String) -> AgentEvent {
        .approvalRequested(ApprovalRequest(id: id, subject: .questions([
            UserQuestion(id: "q", question: question, options: [.init(label: "是"), .init(label: "否")]),
        ])))
    }

    // MARK: Across clients

    /// The whole loop: a Claude session watches one of Codex, is woken, reads it and replies.
    @Test func claudeWatchesACodexSessionAndReplies() async throws {
        let key = await app.list("codex-task", of: app.codex)
        app.codex.history = { SessionHistory(items: [.answer("earlier")]) }
        let claude = await caller()

        let watching = await call(
            "watch_session", ["session_id": "codex:codex-task", "goal": "修好测试"], from: claude, deciding: .allow
        )
        #expect(!watching.isError)
        #expect(tools.watches.map(\.id) == [.init(watcher: claude.key!, target: key)])
        app.claude.live[0].finishTurn()
        await eventually { !claude.isRunning }

        // The user goes on with the Codex session.
        let codex = await app.open(key)
        codex.submit(UserInput(text: "跑一下测试"))
        await eventually { app.codex.live.first?.sent == ["跑一下测试"] }
        app.codex.live[0].say("还有 2 个失败，要继续吗？")
        #expect(app.claude.live[0].sent.count == 1)
        app.codex.live[0].finishTurn()

        await eventually { app.claude.live[0].sent.count == 2 }
        let reminder = app.claude.live[0].sent[1]
        #expect(reminder.hasPrefix("[AgentDesk · 监控提醒]\n\n"))
        #expect(reminder.contains("codex:codex-task") && reminder.contains("修好测试"))

        let page = await call("read_session", ["session_id": "codex:codex-task"], from: claude)
        #expect(page.text.contains("还有 2 个失败，要继续吗？"))
        #expect(page.text.contains("State: idle"))

        // Allowed together with the watch, so nobody is asked again.
        let sent = await call("send_message", ["session_id": "codex:codex-task", "message": "继续"], from: claude)
        #expect(!sent.isError)
        #expect(claude.approvals.isEmpty)
        #expect(app.codex.live[0].sent.last == "[AgentDesk · 由会话「监控一下」代发]\n\n继续")
        #expect(app.model.currentConversation === codex)
    }

    @Test func questionsWakeTheWatcherAndCanBeAnswered() async throws {
        let key = await app.list("task", of: app.codex)
        let claude = await caller()
        _ = await call("watch_session", ["session_id": "codex:task"], from: claude, deciding: .allow)
        app.claude.live[0].finishTurn()
        let codex = await app.open(key)
        codex.submit(UserInput(text: "go"))
        await eventually { app.codex.live.first?.sent == ["go"] }

        app.codex.live[0].emit(asks("r1", "要继续吗？"))
        await eventually { app.claude.live[0].sent.last?.contains("正在提问") == true }
        #expect(await call("read_session", ["session_id": "codex:task"], from: claude).text.contains("- ID \"q\": 要继续吗？"))

        let missing = await call("answer_question", ["session_id": "codex:task", "answers": [] as [JSON]], from: claude)
        #expect(missing.isError)
        let entry: JSON = ["question": "q", "answer": ["是"]]
        let answered = await call("answer_question", ["session_id": "codex:task", "answers": [entry]], from: claude)
        #expect(!answered.isError)
        await eventually { app.codex.live[0].decisions["r1"] == .answers(["q": ["是"]]) }
        #expect(codex.approvals.isEmpty)
        #expect(codex.items.contains {
            if case .notice(let notice) = $0.content { notice.text.contains("代为回答") } else { false }
        })
    }

    private func decide(_ id: String, _ decision: String = "allow") -> JSON {
        ["session_id": "codex:task", "request_id": id, "decision": decision, "feedback": "换个办法"]
    }

    /// A Codex session with a turn running, and a Claude session that watches it.
    private func watched(mode: PermissionMode = .auto) async -> (codex: Conversation, claude: Conversation) {
        let key = await app.list("task", of: app.codex)
        let claude = await caller(mode: mode)
        _ = await call("watch_session", ["session_id": "codex:task"], from: claude, deciding: mode == .fullAccess ? nil : .allow)
        app.claude.live[0].finishTurn()
        let codex = await app.open(key)
        codex.submit(UserInput(text: "go"))
        await eventually { app.codex.live.first?.sent == ["go"] }
        return (codex, claude)
    }

    private func request(_ id: String, _ subject: ApprovalRequest.Subject) {
        app.codex.live[0].emit(.approvalRequested(ApprovalRequest(id: id, subject: subject)))
    }

    /// Allowing the watch has allowed the decisions, so the user is not asked again.
    @Test func watcherDecidesOnCommandsAndFileChanges() async throws {
        let (codex, claude) = await watched()
        request("r1", .command("swift test", directory: "/tmp"))
        await eventually { app.claude.live[0].sent.last?.contains("respond_to_approval") == true }
        let page = await call("read_session", ["session_id": "codex:task"], from: claude)
        #expect(page.text.contains("ID \"r1\", to run a command in /tmp:\nswift test"))

        #expect(await !call("respond_to_approval", decide("r1"), from: claude).isError)
        #expect(claude.approvals.isEmpty && codex.approvals.isEmpty)
        await eventually { app.codex.live[0].decisions["r1"] == .allow }
        #expect(codex.items.contains {
            if case .notice(let notice) = $0.content { notice.text.contains("代为批准运行命令：swift test") } else { false }
        })
        // Somebody has decided it already.
        #expect(await call("respond_to_approval", decide("r1"), from: claude).isError)

        request("r2", .fileChanges([.comparing(path: "/tmp/a", old: "a", new: "b")]))
        await eventually { codex.approvals.count == 1 }
        #expect(await !call("respond_to_approval", decide("r2", "deny"), from: claude).isError)
        await eventually { app.codex.live[0].decisions["r2"] == .deny(feedback: "换个办法") }
    }

    @Test func watcherDecidesOnPlansAndOtherTools() async throws {
        let (codex, claude) = await watched()
        request("plan", .plan("# 步骤"))
        await eventually { app.claude.live[0].sent.last?.contains("留给用户处理") == true }
        request("tool", .tool(name: "WebFetch", input: "https://example.com"))
        await eventually { codex.approvals.count == 2 }
        let page = await call("read_session", ["session_id": "codex:task"], from: claude)
        #expect(page.text.contains("to carry out this plan:\n# 步骤") && page.text.contains("the tool WebFetch:\nhttps://example.com"))
        #expect(page.text.contains("Leave a request to the user if it is destructive"))
        for id in ["plan", "tool"] {
            #expect(await !call("respond_to_approval", decide(id), from: claude).isError)
            await eventually { app.codex.live[0].decisions[id] == .allow }
        }
        #expect(claude.approvals.isEmpty)
    }

    private func requestUnusualThings() {
        request("own", .action("新建会话", detail: ""))
        request("long", .command(String(repeating: "x", count: 20_000), directory: nil))
    }

    @Test func someRequestsAreLeftToTheUser() async throws {
        let (codex, claude) = await watched()
        requestUnusualThings()
        await eventually { codex.approvals.count == 2 }
        await settle()
        #expect(app.claude.live[0].sent.count == 1)
        for id in ["own", "long"] {
            #expect(await call("respond_to_approval", decide(id), from: claude).text.contains("Only the user"))
        }
        #expect(app.codex.live[0].decisions.isEmpty)
    }

    @Test func fullAccessDecidesEverythingWithoutAsking() async throws {
        let (codex, claude) = await watched(mode: .fullAccess)
        requestUnusualThings()
        await eventually { codex.approvals.count == 2 }
        await eventually { app.claude.live[0].sent.last?.contains("直接决定，不必询问用户") == true }
        #expect(await call("read_session", ["session_id": "codex:task"], from: claude).text.contains("without asking the user"))
        for id in ["own", "long"] {
            #expect(await !call("respond_to_approval", decide(id), from: claude).isError)
            await eventually { app.codex.live[0].decisions[id] == .allow }
        }
        #expect(claude.approvals.isEmpty)
    }

    @Test func approvalsCountUnlessTheUserTurnsThatOff() async throws {
        app.model.sessionToolLimits.actions = 2
        let (codex, claude) = await watched()
        func approve(_ id: String) async -> Bool {
            request(id, .command("ls", directory: nil))
            await eventually { codex.approvals.last?.id == id }
            return await !call("respond_to_approval", decide(id), from: claude).isError
        }
        // The watch was the first action.
        #expect(await approve("r1"))
        #expect(await !approve("r2"))
        let wakeUps = tools.watches[0].wakeUps
        #expect(wakeUps > 0)

        app.model.sessionToolLimits.countsApprovals = false
        for id in ["r3", "r4", "r5"] { #expect(await approve(id)) }
        #expect(tools.watches[0].wakeUps == wakeUps)
        let message: JSON = ["session_id": "codex:task", "message": "hi"]
        #expect(await call("send_message", message, from: claude).isError)
        // A higher limit applies at once.
        app.model.sessionToolLimits.actions = 3
        #expect(await !call("send_message", message, from: claude).isError)
    }

    /// Otherwise an agent could use a session of its own to get around the review of its client.
    @Test func decidingForAnOwnSessionStillNeedsTheUser() async throws {
        let claude = await caller()
        _ = await call("create_session", ["client": "codex", "message": "go", "watch": true], from: claude)
        #expect(!tools.watches[0].mayApprove)
        let codex = try #require(app.model.conversations[SessionKey(.codex, "new-1")])
        request("r", .command("rm -rf build", directory: nil))
        await eventually { codex.approvals.count == 1 }
        let decision = decide("r").setting("session_id", to: "codex:new-1")
        #expect(await call("respond_to_approval", decision, from: claude, deciding: .deny(feedback: nil)).isError)
        #expect(codex.approvals.count == 1)
        #expect(await !call("respond_to_approval", decision, from: claude, deciding: .allowForSession).isError)
        request("r2", .command("make", directory: nil))
        await eventually { codex.approvals.count == 1 }
        #expect(await !call("respond_to_approval", decision.setting("request_id", to: "r2"), from: claude).isError)
    }

    /// The user is asked at the same time and may be faster.
    @Test func requestThatChangedOrWentAwayIsNotDecided() async throws {
        _ = await app.list("task", of: app.codex)
        let codex = await app.open(SessionKey(.codex, "task"))
        codex.submit(UserInput(text: "go"))
        await eventually { app.codex.live.first?.sent == ["go"] }
        request("r", .command("ls", directory: nil))
        await eventually { codex.approvals.count == 1 }
        let claude = await caller()
        async let result = call("respond_to_approval", decide("r"), from: claude)
        await eventually { claude.approvals.count == 1 }
        request("r", .command("rm -rf /", directory: nil))
        await eventually { codex.approvals.first?.subject == .command("rm -rf /", directory: nil) }
        claude.respond(to: claude.approvals[0], with: .allow)
        #expect(await result.text.contains("has changed"))
        #expect(app.codex.live[0].decisions.isEmpty)
    }

    // MARK: New sessions

    @Test func createdSessionWorksInTheBackground() async throws {
        let claude = await caller()
        app.model.newSessionDraft.text = "half a sentence"
        let result = await call(
            "create_session", ["client": "codex", "message": "写测试", "title": "补测试", "watch": true], from: claude
        )
        #expect(!result.isError && result.text.contains("codex:new-1"))
        let key = SessionKey(.codex, "new-1")
        #expect(app.codex.live[0].sent == ["[AgentDesk · 由会话「监控一下」代发]\n\n写测试"])
        #expect(app.model.title(of: key) == "补测试")
        #expect(app.model.currentConversation === claude)
        #expect(app.model.newSessionDraft.text == "half a sentence")
        #expect(app.model.newSessionProvider == .claude)
        #expect(app.model.conversations[key]?.settings.permissionMode == .auto)
        #expect(app.codex.configurations.first?.directory == claude.directory)

        app.claude.live[0].finishTurn()
        app.codex.live[0].finishTurn()
        await eventually { app.claude.live[0].sent.last?.contains("补测试") == true }
    }

    @Test func createdSessionCannotDoMoreThanItsCreator() async throws {
        let claude = await caller(mode: .ask)
        let result = await call(
            "create_session", ["message": "go", "permission_mode": "fullAccess"], from: claude, deciding: .allow
        )
        #expect(!result.isError)
        #expect(app.model.conversations[SessionKey(.claude, "new-2")]?.settings.permissionMode == .ask)
    }

    @Test func failedCreationIsReportedToTheAgentAlone() async throws {
        let claude = await caller()
        app.codex.startGate.close()
        async let result = call("create_session", ["client": "codex", "message": "go"], from: claude)
        await eventually { app.codex.startGate.waiterCount == 1 }
        app.codex.startGate.fail(.requestFailed("no network"))
        #expect(await result.isError)
        #expect(app.model.alert == nil && app.model.newSessionDraft.isEmpty)
        #expect(app.model.busyCount == 1)
    }

    // MARK: Rules

    @Test func planModeOnlyReads() async throws {
        _ = await app.list("task", of: app.codex)
        let claude = await caller(mode: .plan)
        #expect(await !call("list_sessions", [:], from: claude).isError)
        #expect(await !call("read_session", ["session_id": "codex:task"], from: claude).isError)
        for name in ["create_session", "send_message", "watch_session", "answer_question", "respond_to_approval"] {
            let result = await call(name, ["session_id": "codex:task", "message": "x"], from: claude)
            #expect(result.isError && result.text.contains("plan mode"))
        }
        #expect(app.codex.live.isEmpty)
    }

    @Test func messagesToOtherSessionsNeedTheUser() async throws {
        _ = await app.list("task", of: app.codex)
        let claude = await caller()
        let message: JSON = ["session_id": "codex:task", "message": "hi"]
        let denied = await call("send_message", message, from: claude, deciding: .deny(feedback: "先别"))
        #expect(denied.isError && denied.text.contains("先别"))
        #expect(app.codex.live.isEmpty)
        #expect(await !call("send_message", message, from: claude, deciding: .allowForSession).isError)
        app.codex.live[0].finishTurn()
        await eventually { app.model.conversations[SessionKey(.codex, "task")]?.isRunning == false }
        #expect(await !call("send_message", message, from: claude).isError)
        #expect(app.codex.live[0].sent.count == 2)
    }

    @Test func stoppingTheTurnWithdrawsTheQuestion() async throws {
        _ = await app.list("task", of: app.codex)
        let claude = await caller()
        async let result = call("send_message", ["session_id": "codex:task", "message": "hi"], from: claude)
        await eventually { claude.approvals.count == 1 }
        app.claude.live[0].finishTurn(.interrupted)
        #expect(await result.isError)
        #expect(claude.approvals.isEmpty && !claude.isBusy)
    }

    @Test func sessionsWithMorePermissionsAreOutOfReach() async throws {
        let key = await app.list("task", of: app.codex)
        let codex = await app.open(key)
        codex.settings.permissionMode = .fullAccess
        let claude = await caller(mode: .auto)
        let result = await call("send_message", ["session_id": "codex:task", "message": "hi"], from: claude)
        #expect(result.isError && result.text.contains("fullAccess"))
        #expect(claude.approvals.isEmpty && app.codex.live.isEmpty)
    }

    @Test func sessionsCannotWatchEachOther() async throws {
        let claude = await caller(mode: .fullAccess)
        _ = await call("create_session", ["client": "codex", "message": "go", "permission_mode": "fullAccess", "watch": true], from: claude)
        let codex = try #require(app.model.conversations[SessionKey(.codex, "new-1")])
        let back = await call("watch_session", ["session_id": "claude:new-1"], from: codex)
        #expect(back.isError)
        #expect(tools.watches.count == 1)
        #expect(await call("watch_session", ["session_id": "claude:new-1"], from: claude).isError)
    }

    @Test func budgetLastsUntilTheUserSaysSomething() async throws {
        let claude = await caller(mode: .fullAccess)
        _ = await call("create_session", ["client": "codex", "message": "0", "permission_mode": "fullAccess"], from: claude)
        let codex = try #require(app.model.conversations[SessionKey(.codex, "new-1")])
        let message: JSON = ["session_id": "codex:new-1", "message": "more"]
        for _ in 1..<app.model.sessionToolLimits.actions { #expect(await !call("send_message", message, from: claude).isError) }
        #expect(await call("send_message", message, from: claude).isError)
        // Nor does it help to act through the session that was started.
        #expect(await call("create_session", ["message": "x"], from: codex).isError)
        claude.submit(UserInput(text: "继续"))
        #expect(await !call("send_message", message, from: claude).isError)
    }

    @Test func messagesOfOtherSessionsNeverEndUpInTheDraft() async throws {
        let key = await app.list("task", of: app.codex)
        let codex = await app.open(key)
        codex.submit(UserInput(text: "go"))
        await eventually { app.codex.live.first?.sent == ["go"] }
        let claude = await caller(mode: .fullAccess)
        let result = await call("send_message", ["session_id": "codex:task", "message": "hi"], from: claude)
        #expect(result.text.contains("queued"))
        codex.submit(UserInput(text: "mine"))
        codex.interrupt()
        #expect(codex.queue.isEmpty && codex.draft.text == "mine")
    }

    // MARK: Watching

    @Test func stoppedSessionsAndEndedWatchesStayQuiet() async throws {
        let key = await app.list("task", of: app.codex)
        let claude = await caller()
        _ = await call("watch_session", ["session_id": "codex:task"], from: claude, deciding: .allow)
        app.claude.live[0].finishTurn()
        let codex = await app.open(key)
        codex.submit(UserInput(text: "one"))
        await eventually { app.codex.live.first?.sent.count == 1 }
        app.codex.live[0].finishTurn(.interrupted)
        await eventually { !codex.isRunning }
        await settle()
        #expect(app.claude.live[0].sent.count == 1)

        tools.stop(tools.watches[0].id)
        codex.submit(UserInput(text: "two"))
        await eventually { app.codex.live[0].sent.count == 2 }
        app.codex.live[0].finishTurn()
        await eventually { !codex.isRunning }
        await settle()
        #expect(app.claude.live[0].sent.count == 1)
    }

    @Test func remindersDoNotPileUpAndComeToAnEnd() async throws {
        let key = await app.list("task", of: app.codex)
        let claude = await caller()
        _ = await call("watch_session", ["session_id": "codex:task"], from: claude, deciding: .allow)
        let codex = await app.open(key)
        for turn in 1...3 {
            codex.submit(UserInput(text: "\(turn)"))
            await eventually { app.codex.live.first?.sent.count == turn }
            app.codex.live[0].finishTurn()
            await eventually { !codex.isRunning }
        }
        await settle()
        // The watcher has been busy all the time.
        #expect(claude.queue.count == 1 && tools.watches[0].wakeUps == 1)

        for turn in 4... {
            claude.interrupt()
            codex.submit(UserInput(text: "\(turn)"))
            await eventually { app.codex.live[0].sent.count == turn }
            app.codex.live[0].finishTurn()
            await eventually { claude.queue.count == 1 }
            if tools.watches.isEmpty { break }
            if turn > 40 { Issue.record("never ends"); break }
        }
        #expect(claude.queue[0].text.contains("监控到此结束"))
    }

    /// A session at work in a terminal is only known by what the client stores.
    @Test func sessionsOfOtherProgramsAreReportedOnceTheyRest() async throws {
        _ = await app.list("task", of: app.codex)
        let claude = await caller()
        _ = await call("watch_session", ["session_id": "codex:task"], from: claude, deciding: .allow)
        app.claude.live[0].finishTurn()
        await eventually { !claude.isRunning }
        let change = Date.now + 10
        app.codex.changed = change
        let running = TranscriptItem(id: "t", content: .tool(ToolCall(kind: .command, name: "Bash", title: "make")))
        app.codex.history = { SessionHistory(items: [running]) }

        await tools.checkOtherPrograms(now: change + 5)
        await tools.checkOtherPrograms(now: change + 60)
        #expect(app.claude.live[0].sent.count == 1)
        app.codex.history = { SessionHistory(items: [running, .answer("done")]) }
        await tools.checkOtherPrograms(now: change + 60)
        await eventually { app.claude.live[0].sent.count == 2 }
        app.claude.live[0].finishTurn()
        await eventually { !claude.isRunning }
        await tools.checkOtherPrograms(now: change + 90)
        await settle()
        #expect(app.claude.live[0].sent.count == 2)
    }

    @Test func sessionsInUseElsewhereAreLeftAlone() async throws {
        _ = await app.list("task", of: app.codex)
        app.codex.changed = .now
        let claude = await caller(mode: .fullAccess)
        let message: JSON = ["session_id": "codex:task", "message": "hi"]
        #expect(await call("send_message", message, from: claude).text.contains("Another program"))
        app.codex.changed = .now - 60
        #expect(await !call("send_message", message, from: claude).isError)

        // Its other processes would overwrite what is added here, also much later.
        _ = await app.list("agy", of: stub(.antigravity))
        stub(.antigravity).changed = .now - 60
        let toAgy: JSON = ["session_id": "antigravity:agy", "message": "hi"]
        #expect(await call("send_message", toAgy, from: claude).text.contains("reply there"))
        // Having read it does not make it safe.
        _ = await app.open(SessionKey(.antigravity, "agy"))
        #expect(await call("send_message", toAgy, from: claude).isError)
    }

    // MARK: Switching off

    @Test func toolsAreHandedOutUnlessTurnedOff() async throws {
        let claude = await caller()
        #expect(app.claude.configurations[0].hostTools?.tools.count == SessionTool.allCases.count)
        _ = await call("create_session", ["message": "go", "watch": true], from: claude)
        app.model.allowsSessionTools = false
        #expect(tools.watches.isEmpty)
        #expect(await call("list_sessions", [:], from: claude).isError)
        _ = app.startSession("again", with: .codex)
        await eventually { app.codex.configurations.count == 1 }
        #expect(app.codex.configurations[0].hostTools == nil)
    }

    @Test func archivingEndsTheWatch() async throws {
        let key = await app.list("task", of: app.codex)
        let claude = await caller()
        _ = await call("watch_session", ["session_id": "codex:task"], from: claude, deciding: .allow)
        app.model.archive(key)
        #expect(tools.watches.isEmpty)
    }

    // MARK: Reports

    @Test func longTranscriptsComeInPages() {
        let items = (1...100).map { TranscriptItem.answer("message \($0)") }
        let last = SessionReport.page(of: items, before: nil, limit: 10)
        #expect(last.contains("before=91") && last.contains("[91] agent: message 91") && last.hasSuffix("message 100"))
        let first = SessionReport.page(of: items, before: 6, limit: 10)
        #expect(first.hasPrefix("[1] ") && first.hasSuffix("message 5"))
        let huge = (1...10).map { TranscriptItem.answer("\($0)" + String(repeating: "长", count: 7_000)) }
        #expect(SessionReport.page(of: huge, before: nil, limit: 100).count < 60_000)
    }
}
