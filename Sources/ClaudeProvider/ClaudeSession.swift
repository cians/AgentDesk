import AgentCore
import Foundation
import ProcessKit

/// A live `claude` process bound to one session.
actor ClaudeSession: AgentSession {
    nonisolated let key: SessionKey
    nonisolated let events: AsyncStream<AgentEvent>

    /// What the running CLI is set to, so that only differences are sent.
    private struct Applied {
        var mode: String
        var model: String?
        var effort: ReasoningEffort?
    }

    private struct Turn {
        var number: Int
        /// The `uuid` of the user message it answers; `nil` while the CLI runs it on its own.
        var messageID: String?
        /// The CLI has echoed the message, so it is part of whatever is running now.
        var isTakenUp = false
        /// The `uuid`s of messages sent while it runs that the CLI has not taken up yet.
        var steers: [String] = []
        var isInterrupted = false
        var interruptTimer: Task<Void, any Error>?
    }

    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let connection: ClaudeConnection
    private let directory: String
    private let store: SessionStore
    private let windows: ContextWindows
    private let interruptTimeout: Duration
    private let onEnd: @Sendable () async -> Void

    private var applied: Applied
    private var translator = StreamTranslator()
    private var turn: Turn?
    private var turnCount = 0
    private var isSending = false
    /// The end of the CLI's own turn, held back while a message is on its way into it.
    private var heldResult: TurnResult?
    private var isDead = false
    private var prompts: [String: (prompt: PermissionPrompt, request: ApprovalRequest)] = [:]
    private var lastRequestModel: String?
    private var lastRequestTokens: Int?
    private var title: String?

    init(
        id: String,
        configuration: SessionConfiguration,
        connection: ClaudeConnection,
        initialization: JSON,
        store: SessionStore,
        windows: ContextWindows,
        interruptTimeout: Duration,
        onEnd: @escaping @Sendable () async -> Void
    ) {
        key = SessionKey(.claude, id)
        (events, continuation) = AsyncStream.makeStream()
        self.connection = connection
        directory = configuration.directory
        self.store = store
        self.windows = windows
        self.interruptTimeout = interruptTimeout
        self.onEnd = onEnd
        let settings = configuration.settings
        applied = Applied(
            mode: ClaudeLaunch.nativeMode(settings.permissionMode), model: settings.modelID, effort: settings.effort
        )
        title = configuration.resuming.flatMap { store.file(of: $0) }.flatMap(SessionScanner.storedTitle)
        continuation.yield(.commandsChanged(Catalog.commands(from: initialization)))
    }

    /// Starts consuming the CLI's messages. Call once.
    func start() {
        Task {
            for await message in connection.messages { handle(message) }
            await processEnded()
        }
    }

    // MARK: AgentSession

    func send(_ input: UserInput, settings: TurnSettings) async throws {
        guard !isDead else { throw await connection.exitError() }
        // A turn the CLI started on its own takes the message in, so sending during it is fine.
        guard turn?.messageID == nil, !isSending else { throw AgentError.requestFailed("上一轮还没有结束。") }
        isSending = true
        defer {
            isSending = false
            heldResult = nil
        }

        let id = UUID().uuidString.lowercased()
        let message = try UserContent.message(for: input, uuid: id)
        do {
            try await apply(settings)
            guard !isDead else { throw await connection.exitError() }
        } catch {
            if let heldResult { finishTurn(heldResult) }
            throw error
        }

        if turn == nil { beginTurn() }
        // An interrupt aimed at the CLI's own turn does not apply to this message.
        turn?.interruptTimer?.cancel()
        turn?.isInterrupted = false
        turn?.messageID = id
        connection.send(message)
    }

    /// The CLI puts the message into its queue. It joins the turn with the next request to the model,
    /// or gets a turn of its own right after, which then counts as part of this one.
    func steer(_ input: UserInput, id: String) async throws {
        guard !isDead, let turn, !turn.isInterrupted else {
            throw AgentError.requestFailed("当前没有可以引导的任务。")
        }
        let message = try UserContent.message(for: input, uuid: id)
        self.turn?.steers.append(id)
        connection.send(message)
    }

    func interrupt() async {
        guard let number = turn?.number, turn?.isInterrupted == false else { return }
        // Otherwise the CLI would go on with them after the interrupted turn.
        for id in turn?.steers ?? [] {
            connection.post(["subtype": "cancel_async_message", "message_uuid": id])
        }
        turn?.isInterrupted = true
        turn?.interruptTimer = Task { [weak self, interruptTimeout] in
            try await Task.sleep(for: interruptTimeout)
            await self?.abandon(turn: number)
        }
        connection.post(["subtype": "interrupt"])
    }

    func respond(to requestID: String, with decision: ApprovalDecision) async {
        guard let prompt = prompts.removeValue(forKey: requestID)?.prompt else { return }
        reply(to: requestID, with: prompt.response(to: decision))
        applied.mode = prompt.resultingMode(of: decision) ?? applied.mode
        continuation.yield(.approvalResolved(id: requestID))
        if let call = prompt.toolUseID {
            let isDenied = if case .deny = decision { true } else { false }
            yield(translator.setStatus(isDenied ? .declined : .running, ofCall: call))
        }
    }

    func contextUsage() async -> ContextUsage? {
        if !isDead,
           let response = try? await connection.request(["subtype": "get_context_usage"], timeout: .seconds(10)),
           let usage = Catalog.contextUsage(from: response) {
            return usage
        }
        guard let tokens = lastRequestTokens, let model = lastRequestModel else { return nil }
        return ContextUsage(usedTokens: tokens, windowTokens: windows.size(for: model))
    }

    func close() async {
        guard !isDead else { return }
        finishTurn(TurnResult(status: .interrupted))
        finishSession()
        isDead = true
        continuation.finish()
        connection.terminate()
        await onEnd()
    }

    /// `close`, then waits for the process to be gone.
    func shutdown() async {
        await close()
        await connection.shutdown()
    }

    func usage() async throws -> JSON {
        try await connection.request(["subtype": "get_usage"])
    }

    var isAlive: Bool { !isDead }

    // MARK: Incoming messages

    private func handle(_ message: JSON) {
        guard !isDead else { return }
        switch message["type"].string {
        case "control_request":
            handleControlRequest(message)
        case "control_cancel_request":
            withdraw(message["request_id"].string)
        case "result":
            handleResult(message)
        default:
            track(message)
            // The CLI announces every turn; one we did not ask for is its own, e.g. to report on a
            // background agent.
            if message["type"].string == "system", message["subtype"].string == "init",
               turn == nil, !isSending {
                beginTurn()
                continuation.yield(.turnStarted)
            }
            yield(translator.handle(message))
        }
    }

    /// Follows state the CLI reports outside the transcript.
    private func track(_ message: JSON) {
        if message["isReplay"].bool == true, let id = message["uuid"].string, id == turn?.messageID {
            turn?.isTakenUp = true
        }
        if message["isReplay"].bool == true { settleSteer(message["uuid"].string) }
        if message["type"].string == "system", let mode = message["permissionMode"].string {
            applied.mode = mode
        }
        guard message["type"].string == "stream_event", message["parent_tool_use_id"].isNull else { return }
        let event = message["event"]
        switch event["type"].string {
        case "message_start":
            lastRequestModel = event["message"]["model"].string ?? lastRequestModel
        case "message_delta":
            let usage = event["usage"]
            guard !usage.isNull else { return }
            lastRequestTokens = TokenUsage.requestTokens(usage) + (usage["output_tokens"].int ?? 0)
        default:
            break
        }
    }

    private func settleSteer(_ id: String?) {
        guard let id, let index = turn?.steers.firstIndex(of: id) else { return }
        turn?.steers.remove(at: index)
        continuation.yield(.steered(id: id))
    }

    private func handleControlRequest(_ message: JSON) {
        guard let requestID = message["request_id"].string else { return }
        let request = message["request"]
        guard request["subtype"].string == "can_use_tool",
              let prompt = PermissionPrompt(requestID: requestID, request: request)
        else {
            // Every request needs an answer or the CLI waits forever.
            connection.send([
                "type": "control_response",
                "response": [
                    "subtype": "error", "request_id": requestID, "error": "AgentDesk 不支持该请求",
                ] as JSON,
            ])
            return
        }
        let itemID = prompt.toolUseID.flatMap { translator.contains(call: $0) ? $0 : nil }
        if let itemID { yield(translator.setStatus(.awaitingApproval, ofCall: itemID)) }
        let approval = prompt.approvalRequest(
            directory: directory, itemID: itemID,
            subagentID: prompt.agentID.flatMap { translator.subagentID(forAgent: $0) }
        )
        prompts[requestID] = (prompt, approval)
        continuation.yield(.approvalRequested(approval))
    }

    private func reply(to requestID: String, with response: JSON) {
        connection.send([
            "type": "control_response",
            "response": ["subtype": "success", "request_id": requestID, "response": response] as JSON,
        ])
    }

    private func withdraw(_ requestID: String?) {
        guard let requestID, let prompt = prompts.removeValue(forKey: requestID)?.prompt else { return }
        continuation.yield(.approvalResolved(id: requestID))
        if let call = prompt.toolUseID { yield(translator.setStatus(.running, ofCall: call)) }
    }

    private func handleResult(_ message: JSON) {
        for (model, usage) in message["modelUsage"].object ?? [:] {
            if let window = usage["contextWindow"].int { windows.record(window, for: model) }
        }
        for id in message["user_message_uuids"].array ?? [] { settleSteer(id.string) }
        defer { Task { await publishContextAndTitle() } }
        guard let turn else { return }
        let result = TurnOutcome.result(from: message, wasInterrupted: turn.isInterrupted)
        if turn.messageID == nil {
            guard !isSending else {
                heldResult = result
                return
            }
        } else if let origin = message["origin"]["kind"].string, origin != "human",
                  !turn.isTakenUp, !turn.isInterrupted {
            // The CLI's own turn ended with our message still queued; the next result is ours.
            return
        }
        // Whatever the turn did not take in is next in the CLI's queue.
        guard turn.steers.isEmpty || turn.isInterrupted else { return }
        finishTurn(result)
    }

    // MARK: Turns

    private func beginTurn() {
        translator.beginTurn()
        turnCount += 1
        turn = Turn(number: turnCount)
    }

    private func finishTurn(_ result: TurnResult) {
        guard let turn else { return }
        self.turn = nil
        turn.interruptTimer?.cancel()
        yield(translator.finishTurn())

        // A background agent may still be asking. Anything else is moot, but must be answered so the
        // CLI is not left waiting.
        var waiting: [ApprovalRequest] = []
        for (requestID, entry) in prompts {
            if let agent = entry.request.subagentID, translator.isRunningInBackground(agent) {
                waiting.append(entry.request)
            } else {
                reply(to: requestID, with: entry.prompt.response(to: .deny(feedback: nil)))
                prompts[requestID] = nil
                continuation.yield(.approvalResolved(id: requestID))
            }
        }
        continuation.yield(.item(TranscriptItem(
            id: "turn:\(UUID().uuidString)", timestamp: Date(),
            content: .turnEnd(TurnSummary(status: result.status, durationMs: result.durationMs))
        )))
        continuation.yield(.turnFinished(result))
        // The app forgets pending approvals when a turn ends, so these are announced again.
        for request in waiting { continuation.yield(.approvalRequested(request)) }
    }

    /// Nothing survives the process: background agents and their prompts end with it.
    private func finishSession() {
        for requestID in prompts.keys { continuation.yield(.approvalResolved(id: requestID)) }
        prompts = [:]
        yield(translator.finishSession())
    }

    /// The CLI ignored an interrupt; only killing it stops the turn.
    private func abandon(turn number: Int) async {
        guard turn?.number == number else { return }
        await close()
    }

    private func processEnded() async {
        guard !isDead else { return }
        isDead = true
        if let turn {
            let error = await connection.exitError()
            finishTurn(turn.isInterrupted
                ? TurnResult(status: .interrupted)
                : TurnResult(status: .failed, error: error))
        }
        finishSession()
        continuation.finish()
        await onEnd()
    }

    private func publishContextAndTitle() async {
        if let usage = await contextUsage() { continuation.yield(.contextUsage(usage)) }
        guard let file = store.file(of: key.id), let stored = SessionScanner.storedTitle(of: file),
              stored != title
        else { return }
        title = stored
        continuation.yield(.titleChanged(stored))
    }

    // MARK: Settings

    private func apply(_ settings: TurnSettings) async throws {
        let mode = ClaudeLaunch.nativeMode(settings.permissionMode)
        if mode != applied.mode {
            _ = try await connection.request(["subtype": "set_permission_mode", "mode": mode])
            applied.mode = mode
        }
        if settings.modelID != applied.model {
            _ = try await connection.request(["subtype": "set_model", "model": settings.modelID ?? "default"])
            applied.model = settings.modelID
        }
        if settings.effort != applied.effort {
            let level: any JSONConvertible = settings.effort?.rawValue ?? JSON.null
            _ = try await connection.request(["subtype": "apply_flag_settings", "settings": ["effortLevel": level] as JSON])
            applied.effort = settings.effort
        }
    }

    private func yield(_ events: [AgentEvent]) {
        for event in events { continuation.yield(event) }
    }
}
