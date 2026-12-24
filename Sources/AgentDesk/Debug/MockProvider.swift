#if DEBUG
import AgentCore
import Foundation

/// Scripted stand-in for a client. Lets the UI be exercised without accounts or quota.
nonisolated final class MockProvider: AgentProvider {
    let id: ProviderID

    init(_ id: ProviderID) { self.id = id }

    func status() async -> ProviderStatus {
        ProviderStatus(state: .ready, version: "1.0.0", executablePath: "/usr/local/bin/\(id.rawValue)", accountLabel: "Pro")
    }

    func models(refresh: Bool) async throws -> [ModelInfo] {
        let efforts: [ReasoningEffort] = ["low", "medium", "high", "xhigh", "max"]
        func model(_ id: String, _ name: String, _ detail: String?, isDefault: Bool = false, isLegacy: Bool = false) -> ModelInfo {
            ModelInfo(
                id: id, provider: self.id, displayName: name, detail: detail, efforts: efforts,
                isDefault: isDefault, isLegacy: isLegacy
            )
        }
        return switch id {
        case .claude: [
            model("claude-opus-5-6", "Opus 5.6", "For complex work and everyday tasks", isDefault: true),
            model("claude-sonnet-5-6", "Sonnet 5.6", "Most efficient for simpler tasks"),
            model("claude-fable-5-2", "Fable 5.2", "For your toughest challenges"),
            model("claude-haiku-5-5", "Haiku 5.5", "Fastest for quick answers"),
            model("claude-opus-5-5", "Opus 5.5", "For complex work and everyday tasks", isLegacy: true),
        ]
        case .codex: [
            model("gpt-6.3-astra", "GPT-6.3-Astra", "Our most capable and intuitive model.", isDefault: true),
            model("gpt-6.2-sol", "GPT-6.2-Sol", "Fast, go-to model for coding and everyday work."),
        ]
        case .antigravity: [
            model("gemini-4-neon", "Gemini Neon", nil, isDefault: true),
            model("gemini-4-carbon", "Gemini Carbon", nil),
            model("claude-opus-5-5", "Claude Opus 5.5", nil),
        ]
        case .api: []
        }
    }

    func sessions() async throws -> [SessionSummary] {
        let titles: [(ProviderID, String, String?, Double)] = [
            (.claude, "重构登录流程并补充单元测试", "/Users/me/Projects/web-app", 0.02),
            (.codex, "修复 CI 上偶发的超时失败", "/Users/me/Projects/web-app", 0.3),
            (.antigravity, "把设置页改成响应式布局", "/Users/me/Projects/web-app", 1.2),
            (.claude, "数据库迁移方案评审", "/Users/me/Projects/backend", 0.8),
            (.codex, "Add structured logging to the job runner", "/Users/me/Projects/backend", 3),
            (.antigravity, "分析第三季度的销售数据", "/Users/me/Projects/analytics", 5),
            (.claude, "解释一下 Swift 的 actor 重入", nil, 0.1),
            (.codex, "帮我润色一封英文邮件", nil, 2),
            (.antigravity, "周末京都两日游行程", nil, 9),
        ]
        return titles.filter { $0.0 == id }.map { _, title, directory, daysAgo in
            SessionSummary(
                key: SessionKey(id, title), title: title, directory: directory,
                updatedAt: .now.addingTimeInterval(-daysAgo * 86_400), modelID: nil, origin: "mock"
            )
        }
    }

    func history(of session: SessionSummary) async throws -> SessionHistory {
        try await Task.sleep(for: .milliseconds(150))
        return SessionHistory(items: MockTranscript.items, contextUsage: MockTranscript.usage)
    }

    func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        try await Task.sleep(for: .milliseconds(300))
        return MockSession(key: SessionKey(id, configuration.resuming ?? UUID().uuidString.lowercased()))
    }

    func usageLimits() async throws -> UsageLimits? {
        let windows = [
            UsageLimits.Window(title: "每周限额", remainingFraction: 0.42, resetsAt: .now.addingTimeInterval(5.85 * 86_400)),
            UsageLimits.Window(title: "5 小时限额", remainingFraction: 0.89, resetsAt: .now.addingTimeInterval(4.84 * 3_600)),
        ]
        guard id == .antigravity else { return UsageLimits(groups: [.init(windows: windows)]) }
        let full = windows.map { UsageLimits.Window(title: $0.title, remainingFraction: 1) }
        return UsageLimits(groups: [
            .init(title: "Gemini Models", windows: windows), .init(title: "Claude and GPT models", windows: full),
        ])
    }

    func shutdown() async {}
}

/// Plays one scripted turn per message: reasoning, a search, an approval, an edit, an answer.
actor MockSession: AgentSession {
    nonisolated let key: SessionKey
    nonisolated let events: AsyncStream<AgentEvent>
    private let continuation: AsyncStream<AgentEvent>.Continuation
    private var turn: Task<Void, Never>?
    private var decision: CheckedContinuation<ApprovalDecision, Never>?
    private var turnCount = 0

    init(key: SessionKey) {
        self.key = key
        (events, continuation) = AsyncStream.makeStream()
        continuation.yield(.commandsChanged([
            SlashCommand(name: "compact", detail: "压缩上下文"), SlashCommand(name: "review", detail: "审查当前改动"),
        ]))
    }

    func send(_ input: UserInput, settings: TurnSettings) async throws {
        turnCount += 1
        let prefix = "\(key.id)-\(turnCount)"
        turn = Task {
            let start = Date.now
            let isComplete = await play(prefix, asksPermission: settings.permissionMode == .ask)
            let duration = Int(Date.now.timeIntervalSince(start) * 1_000)
            let status: TurnSummary.Status = isComplete ? .completed : .interrupted
            continuation.yield(.item(TranscriptItem(
                id: "\(prefix)-end", timestamp: .now, content: .turnEnd(TurnSummary(status: status, durationMs: duration))
            )))
            continuation.yield(.contextUsage(MockTranscript.usage))
            continuation.yield(.turnFinished(TurnResult(status: status, durationMs: duration)))
        }
    }

    private func play(_ prefix: String, asksPermission: Bool) async -> Bool {
        func emit(_ suffix: String, _ content: TranscriptItem.Content) {
            continuation.yield(.item(TranscriptItem(id: "\(prefix)-\(suffix)", timestamp: .now, content: content)))
        }
        func pause(_ milliseconds: Int) async -> Bool {
            (try? await Task.sleep(for: .milliseconds(milliseconds))) != nil
        }

        let thought = "先看看现有的实现，再决定从哪里改起。"
        emit("r", .reasoning(Reasoning(text: "", isStreaming: true)))
        for character in thought {
            guard await pause(15) else { return false }
            continuation.yield(.textDelta(itemID: "\(prefix)-r", delta: String(character)))
        }
        emit("r", .reasoning(Reasoning(text: thought)))

        var search = ToolCall(kind: .search, name: "Grep", title: "func login")
        emit("s", .tool(search))
        guard await pause(300) else { return false }
        search.status = .completed
        search.output = "Sources/Auth/Login.swift:12\nSources/Auth/Session.swift:40"
        emit("s", .tool(search))

        let change = FileChange.comparing(
            path: "/Users/me/Projects/web-app/Sources/Auth/Login.swift",
            old: "func login() {\n    let token = fetch()\n    save(token)\n}\n",
            new: "func login() async throws {\n    let token = try await fetch()\n    try save(token)\n}\n"
        )
        var edit = ToolCall(kind: .edit, name: "Edit", title: change.path, fileChanges: [change])
        if asksPermission {
            edit.status = .awaitingApproval
            emit("e", .tool(edit))
            let answer = await ask(ApprovalRequest(
                id: "\(prefix)-a", itemID: "\(prefix)-e", subject: .fileChanges([change]),
                sessionGrantLabel: "本会话内自动接受编辑"
            ))
            if case .deny = answer {
                edit.status = .declined
                emit("e", .tool(edit))
                emit("m", .assistant(AssistantMessage(text: "好的，我没有修改这个文件。")))
                return true
            }
            if Task.isCancelled { return false }
        }
        edit.status = .completed
        emit("e", .tool(edit))

        emit("m", .assistant(AssistantMessage(text: "", isStreaming: true)))
        for chunk in MockTranscript.answer.split(separator: " ", omittingEmptySubsequences: false) {
            guard await pause(18) else { return false }
            continuation.yield(.textDelta(itemID: "\(prefix)-m", delta: "\(chunk) "))
        }
        emit("m", .assistant(AssistantMessage(text: MockTranscript.answer)))
        return true
    }

    private func ask(_ request: ApprovalRequest) async -> ApprovalDecision {
        continuation.yield(.approvalRequested(request))
        let answer = await withCheckedContinuation { decision = $0 }
        continuation.yield(.approvalResolved(id: request.id))
        return answer
    }

    func interrupt() async {
        turn?.cancel()
        decision?.resume(returning: .deny(feedback: nil))
        decision = nil
    }

    func respond(to requestID: String, with decision: ApprovalDecision) async {
        self.decision?.resume(returning: decision)
        self.decision = nil
    }

    func contextUsage() async -> ContextUsage? { MockTranscript.detailedUsage }

    func close() async { continuation.finish() }
}

nonisolated enum MockTranscript {
    static let usage = ContextUsage(
        usedTokens: 73_500, windowTokens: 512_000,
        segments: [
            .init(kind: .instructions, name: "指令与工具", tokens: 28_000),
            .init(kind: .conversation, name: "对话", tokens: 45_500),
        ],
        isBreakdownEstimated: true
    )

    static let detailedUsage = ContextUsage(
        usedTokens: 73_500, windowTokens: 512_000,
        segments: [
            .init(kind: .instructions, name: "系统提示", tokens: 4_057),
            .init(kind: .instructions, name: "系统工具", tokens: 13_670),
            .init(kind: .instructions, name: "记忆文件", tokens: 618),
            .init(kind: .instructions, name: "技能", tokens: 9_655),
            .init(kind: .conversation, name: "对话", tokens: 45_500),
        ]
    )

    static let answer = """
        登录流程已改为 `async/await`，主要变化：

        1. **`Login.swift`**：`login()` 现在会抛出错误，调用方需要处理失败。
        2. 令牌保存失败时不再静默忽略。

        ```swift
        func login() async throws {
            let token = try await fetch()
            try save(token)
        }
        ```

        | 场景 | 之前 | 现在 |
        | --- | --- | --- |
        | 网络失败 | 无提示 | 抛出 `URLError` |
        | 保存失败 | 忽略 | 抛出 `KeychainError` |

        全部 24 个测试通过。
        """

    static let items: [TranscriptItem] = {
        let start = Date.now.addingTimeInterval(-3_600)
        func item(_ id: String, _ offset: Double, _ content: TranscriptItem.Content) -> TranscriptItem {
            TranscriptItem(id: id, timestamp: start.addingTimeInterval(offset), content: content)
        }
        let change = FileChange.comparing(
            path: "/Users/me/Projects/web-app/Sources/Auth/Session.swift",
            old: (1...30).map { "line \($0)" }.joined(separator: "\n"),
            new: (1...30).map { $0 == 12 ? "changed line 12\nand one more" : "line \($0)" }.joined(separator: "\n")
        )
        return [
            item("u1", 0, .user(UserMessage(text: "登录偶尔会失败但没有任何提示，帮我看看原因并修好，记得补测试。"))),
            item("r1", 2, .reasoning(Reasoning(text: "先定位登录相关代码，再看错误是在哪里被吞掉的。"))),
            item("t1", 4, .tool(ToolCall(
                kind: .search, name: "Grep", title: "login", output: "Sources/Auth/Login.swift:12", status: .completed
            ))),
            item("t2", 6, .tool(ToolCall(
                kind: .read, name: "Read", title: "/Users/me/Projects/web-app/Sources/Auth/Login.swift",
                output: "func login() {\n    let token = fetch()\n    save(token)\n}", status: .completed
            ))),
            item("p1", 8, .plan(Plan(steps: [
                .init(title: "定位被忽略的错误", status: .completed), .init(title: "改为 async/await", status: .completed),
                .init(title: "补充单元测试", status: .completed),
            ]))),
            item("t3", 20, .tool(ToolCall(
                kind: .edit, name: "Edit", title: change.path, fileChanges: [change], status: .completed
            ))),
            item("t4", 40, .tool(ToolCall(
                kind: .command, name: "Bash", title: "swift test --filter AuthTests", detail: "运行认证模块的测试",
                output: "Test run with 24 tests passed after 0.8 seconds.", exitCode: 0, status: .completed,
                durationMs: 8_400
            ))),
            item("a1", 80, .assistant(AssistantMessage(text: answer))),
            item("e1", 84, .turnEnd(TurnSummary(status: .completed, durationMs: 84_000))),
        ]
    }()
}
#endif
