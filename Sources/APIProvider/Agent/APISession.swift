import AgentCore
import Foundation

/// What sessions share with their provider.
struct Services: Sendable {
    var endpoints: EndpointStore
    var sessions: SessionStore
    var credentials: any CredentialStore
    var client: ServiceClient
    /// Variables for `run_command`.
    var environment: @Sendable () async -> [String: String]
}

/// A live session: the agent loop, its approvals and its stored record.
actor APISession: AgentSession {
    static let requestLimit = 100

    /// The service and model that answer the current turn.
    private struct Target: Sendable {
        var endpoint: APIEndpoint
        var model: APIEndpoint.Model
        var key: String?

        var modelID: String { "\(endpoint.id)/\(model.id)" }
    }

    /// The assistant or reasoning item that is receiving text.
    private struct Segment {
        var id: String
        var isReasoning: Bool
    }

    nonisolated let key: SessionKey
    nonisolated let events: AsyncStream<AgentEvent>

    private let continuation: AsyncStream<AgentEvent>.Continuation
    private let services: Services
    private let hostTools: HostTools?
    /// As the app gave it, and resolved for permission checks.
    private let directory: String
    private var record: SessionRecord
    private var transcript: TranscriptBuffer

    private var turn: Task<Void, Never>?
    /// Messages for the running turn, taken in before its next request.
    private var steers: [Steer] = []
    /// Between the start of a turn and its last request.
    private var acceptsSteers = false

    private struct Steer {
        var id: String
        var message: UserTurn
        var item: TranscriptItem
    }
    private var isStarting = false
    private var isClosed = false
    private var isDiscarded = false
    private var approvals: [String: CheckedContinuation<ApprovalDecision, Never>] = [:]
    private var grants = Grants()
    /// Optional request features each model has turned out to reject.
    private var compatibility: [String: Compatibility] = [:]
    private var segment: Segment?
    private var streamedText = ""
    /// Set when a service said the history no longer fits.
    private var hasOverflowed = false
    private var hasReportedSaveFailure = false

    init(record: SessionRecord, services: Services, hostTools: HostTools? = nil) {
        key = SessionKey(.api, record.id)
        (events, continuation) = AsyncStream.makeStream()
        self.services = services
        self.hostTools = hostTools
        self.record = record
        directory = record.directory
        transcript = TranscriptBuffer(record.items)
    }

    // MARK: AgentSession

    func send(_ input: UserInput, settings: TurnSettings) async throws {
        guard !isClosed else { throw AgentError.requestFailed("会话已经关闭。") }
        guard turn == nil, !isStarting else { throw AgentError.requestFailed("上一轮还没有结束。") }
        isStarting = true
        defer { isStarting = false }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue
        else { throw AgentError.directoryMissing(directory) }
        let target = try await target(for: settings.modelID ?? record.modelID)
        let message = UserTurn(text: input.promptText, images: try input.images.map(InlineImage.init))

        var updated = record
        updated.modelID = target.modelID
        updated.effort = settings.effort
        updated.updatedAt = .now
        updated.conversation.append(.user(message))
        let isUntitled = updated.title.isEmpty
        if isUntitled {
            let title = input.text.asSessionTitle()
            updated.title = title.isEmpty ? input.attachments.first?.name ?? "新会话" : title
        }
        let item = TranscriptItem(
            id: UUID().uuidString, timestamp: .now,
            content: .user(UserMessage(text: input.text, attachments: input.attachments))
        )
        updated.items = transcript.items + [item]
        // The session may have been deleted while the endpoint was looked up.
        guard !isClosed else { throw AgentError.requestFailed("会话已经关闭。") }
        try await services.sessions.save(updated)
        guard !isClosed else { throw AgentError.requestFailed("会话已经关闭。") }

        record = updated
        transcript.upsert(item)
        if isUntitled { emit(.titleChanged(updated.title)) }
        if !message.images.isEmpty, !target.model.supportsImages {
            notice(.warning, "当前模型不支持图片，图片没有发送给模型。")
        }
        acceptsSteers = true
        turn = Task { await run(target, settings) }
    }

    func steer(_ input: UserInput, id: String) async throws {
        guard !isClosed, let turn, !turn.isCancelled, acceptsSteers else {
            throw AgentError.requestFailed("当前没有可以引导的任务。")
        }
        steers.append(Steer(
            id: id, message: UserTurn(text: input.promptText, images: try input.images.map(InlineImage.init)),
            item: TranscriptItem(
                id: UUID().uuidString, timestamp: .now,
                content: .user(UserMessage(text: input.text, attachments: input.attachments))
            )
        ))
    }

    func interrupt() {
        turn?.cancel()
        for id in Array(approvals.keys) { respond(to: id, with: .deny(feedback: nil)) }
    }

    func respond(to requestID: String, with decision: ApprovalDecision) {
        guard let waiter = approvals.removeValue(forKey: requestID) else { return }
        emit(.approvalResolved(id: requestID))
        waiter.resume(returning: decision)
    }

    func contextUsage() -> ContextUsage? { record.usage }

    func close() async {
        isClosed = true
        interrupt()
        await turn?.value
        continuation.finish()
    }

    /// Closes without writing anything more, because the session is being deleted.
    func discard() async {
        isDiscarded = true
        await close()
    }

    // MARK: Turn

    private func run(_ target: Target, _ settings: TurnSettings) async {
        let start = ContinuousClock.now
        var failure: AgentError?
        do {
            try await converse(with: target, settings: settings)
        } catch {
            if !Task.isCancelled { failure = AgentError(error) }
        }
        acceptsSteers = false
        steers = []
        let status: TurnSummary.Status = Task.isCancelled ? .interrupted : failure == nil ? .completed : .failed
        // Kept in the transcript so that the reason survives a reload.
        if let failure { notice(.error, failure.localizedDescription) }
        let duration = milliseconds(since: start)
        emit(.item(TranscriptItem(
            id: UUID().uuidString, timestamp: .now,
            content: .turnEnd(TurnSummary(status: status, durationMs: duration))
        )))
        await persist()
        turn = nil
        emit(.turnFinished(TurnResult(status: status, error: failure, durationMs: duration)))
    }

    /// Requests replies and runs their tools until the model answers without calling any.
    private func converse(with target: Target, settings: TurnSettings) async throws {
        let tools = target.model.supportsTools ? ToolName.offered(in: settings.permissionMode) : []
        let hostTools = target.model.supportsTools
            ? (hostTools?.tools ?? []).filter { $0.isReadOnly || settings.permissionMode != .plan } : []
        let system = SystemPrompt.make(
            directory: directory, date: .now, mode: settings.permissionMode,
            tools: tools.map(\.rawValue) + hostTools.map(\.name)
        )
        let effort = settings.effort.flatMap { effort in
            target.model.supportsReasoningEffort && Self.efforts.contains(effort) ? effort : nil
        }
        for _ in 0..<Self.requestLimit {
            try Task.checkCancellation()
            takeInSteers(for: target)
            makeRoom(window: target.model.contextWindow)
            let history = record.conversation
            let request = GenerationRequest(
                endpointID: target.endpoint.id,
                model: target.model.id,
                system: system,
                messages: target.model.supportsTools ? history : history.describingToolCallsAsText(),
                tools: tools.map(\.definition) + hostTools.map {
                    ToolDefinition(name: $0.name, description: $0.description, parameters: $0.parameters)
                },
                effort: effort,
                supportsImages: target.model.supportsImages,
                compatibility: compatibility[target.modelID] ?? Compatibility()
            )
            let calls = try await reply(to: request, from: target)
            if calls.isEmpty {
                if steers.isEmpty { return }
                continue
            }
            await runTools(calls, offered: tools, mode: settings.permissionMode)
            try Task.checkCancellation()
        }
        notice(.warning, "本轮已经请求模型 \(Self.requestLimit) 次，先停在这里。发送“继续”可以接着做。")
    }

    private func takeInSteers(for target: Target) {
        for steer in steers {
            record.conversation.append(.user(steer.message))
            transcript.upsert(steer.item)
            continuation.yield(.steered(id: steer.id))
            if !steer.message.images.isEmpty, !target.model.supportsImages {
                notice(.warning, "当前模型不支持图片，图片没有发送给模型。")
            }
        }
        steers = []
    }

    static let efforts: [ReasoningEffort] = ["low", "medium", "high"]

    /// Streams one reply into the transcript and the conversation.
    /// - Returns: the tools the model wants to run.
    private func reply(to request: GenerationRequest, from target: Target) async throws -> [ToolRequest] {
        streamedText = ""
        let response: ModelResponse
        do {
            let service = ServiceClient.Target(
                baseURL: target.endpoint.baseURL, format: target.endpoint.format, key: target.key
            )
            let result = try await services.client.generate(
                request, target: service,
                onDelta: { await self.receive($0) },
                onRetry: { await self.announceRetry($0, delay: $1, attempt: $2) }
            )
            response = result.response
            compatibility[target.modelID] = result.request.compatibility
            if request.messages.hasReplayData, !result.request.messages.hasReplayData {
                record.conversation = record.conversation.removingReplayData()
            }
        } catch {
            closeSegment()
            // The part the user has seen stays in the history. Unfinished tool calls do not.
            if !streamedText.isEmpty {
                record.conversation.append(.assistant(AssistantTurn(text: streamedText)))
            }
            guard let error = error as? ServiceError else { throw error }
            hasOverflowed = error.isContextOverflow
            throw error.agentError
        }
        closeSegment()
        // Some compatible services send the text only with the finished response.
        if streamedText.isEmpty, !response.text.isEmpty {
            emit(.item(TranscriptItem(
                id: UUID().uuidString, timestamp: .now,
                content: .assistant(AssistantMessage(text: response.text))
            )))
        }

        var seen = Set<String>()
        let calls = response.toolCalls.map { call in
            var call = call
            if !seen.insert(call.id).inserted { call.id = ToolRequest.generatedID() }
            return call
        }
        if !response.text.isEmpty || !calls.isEmpty {
            record.conversation.append(.assistant(
                AssistantTurn(text: response.text, toolCalls: calls, replay: response.replay)
            ))
        }
        let usage = ContextWindow.usage(request: request, response: response, window: target.model.contextWindow)
        record.usage = usage
        emit(.contextUsage(usage))
        switch response.stopReason {
        case .length: notice(.warning, "回复达到了长度上限，内容可能不完整。")
        case .refused: notice(.warning, "模型或服务拒绝了这个请求。")
        case .finished:
            if response.text.isEmpty, calls.isEmpty { notice(.warning, "模型没有返回任何内容。") }
        }
        await persist()
        return calls
    }

    private func receive(_ delta: StreamDelta) {
        switch delta {
        case .text(let part):
            streamedText += part
            append(part, isReasoning: false)
        case .reasoning(let part):
            append(part, isReasoning: true)
        case .toolInput:
            closeSegment()
        }
    }

    private func append(_ part: String, isReasoning: Bool) {
        guard !part.isEmpty else { return }
        if segment?.isReasoning != isReasoning {
            closeSegment()
            let id = UUID().uuidString
            segment = Segment(id: id, isReasoning: isReasoning)
            emit(.item(TranscriptItem(
                id: id, timestamp: .now,
                content: isReasoning
                    ? .reasoning(Reasoning(text: "", isStreaming: true))
                    : .assistant(AssistantMessage(text: "", isStreaming: true))
            )))
        }
        if let segment { emit(.textDelta(itemID: segment.id, delta: part)) }
    }

    private func closeSegment() {
        guard let id = segment?.id, var item = transcript[id] else { return }
        segment = nil
        switch item.content {
        case .assistant(var message):
            message.isStreaming = false
            item.content = .assistant(message)
        case .reasoning(var reasoning):
            reasoning.isStreaming = false
            item.content = .reasoning(reasoning)
        default:
            return
        }
        emit(.item(item))
    }

    private func announceRetry(_ error: ServiceError, delay: Duration, attempt: Int) {
        let seconds = max(1, Int((delay / .seconds(1)).rounded()))
        notice(
            .warning,
            "请求失败（\(error.summary)），\(seconds) 秒后重试（第 \(attempt)/\(ServiceClient.retryLimit) 次）。"
        )
    }

    private func makeRoom(window: Int) {
        let used = record.usage?.usedTokens ?? 0
        guard hasOverflowed || Double(used) > Double(window) * ContextWindow.trimThreshold else { return }
        hasOverflowed = false
        guard let trimmed = ContextWindow.trimming(record.conversation) else { return }
        record.conversation = trimmed
        notice(.info, "上下文快要用满，已移除较早的工具输出。")
    }

    // MARK: Tools

    /// Runs the calls of one reply and records a result for every one of them, in order. Adjacent
    /// reads that need no approval run together.
    private func runTools(_ calls: [ToolRequest], offered: [ToolName], mode: PermissionMode) async {
        var remaining = calls[...]
        while !remaining.isEmpty {
            var batch = remaining.prefix { isUnattendedRead($0, offered: offered, mode: mode) }
            if batch.isEmpty { batch = remaining.prefix(1) }
            remaining = remaining.dropFirst(batch.count)

            let results = await withTaskGroup(of: (Int, ToolResult).self) { group in
                for (position, call) in batch.enumerated() {
                    group.addTask { (position, await self.runTool(call, offered: offered, mode: mode)) }
                }
                var results: [(Int, ToolResult)] = []
                for await result in group { results.append(result) }
                return results.sorted { $0.0 < $1.0 }.map(\.1)
            }
            record.conversation += results.map { .toolResult($0) }
            await persist()
        }
    }

    private func isUnattendedRead(_ request: ToolRequest, offered: [ToolName], mode: PermissionMode) -> Bool {
        guard let tool = ToolName(rawValue: request.name), tool.isReadOnly, offered.contains(tool),
              let invocation = try? invocation(tool, request, mode: mode)
        else { return false }
        return Permission(invocation, mode: mode, grants: grants) == .allowed
    }

    private func invocation(
        _ tool: ToolName, _ request: ToolRequest, mode: PermissionMode
    ) throws -> ToolInvocation {
        try ToolInvocation(
            tool, request: request, directory: try PathResolver.resolve(directory, relativeTo: "/"),
            mayReadAnywhere: mode == .fullAccess
        )
    }

    private func runTool(_ request: ToolRequest, offered: [ToolName], mode: PermissionMode) async -> ToolResult {
        let itemID = UUID().uuidString
        let timestamp = Date.now
        let start = ContinuousClock.now
        var call = ToolCall(kind: .other, name: request.name, title: request.name, input: request.arguments)

        func show(_ status: ToolCall.Status) {
            call.status = status
            emit(.item(TranscriptItem(id: itemID, timestamp: timestamp, content: .tool(call))))
        }
        /// `content` goes to the model. `shown` is what the user sees, when that differs: notes to the
        /// model are in English and the status already says the same in the app's language.
        func finish(
            _ status: ToolCall.Status, _ content: String, shown: String? = nil, exitCode: Int32? = nil
        ) -> ToolResult {
            let shown = shown ?? content
            call.output = shown.isEmpty ? nil : shown.clippedForDisplay()
            call.exitCode = exitCode.map(Int.init)
            call.durationMs = milliseconds(since: start)
            show(status)
            let note = exitCode.flatMap { $0 == 0 ? nil : "\n(exit code \($0))" } ?? ""
            return ToolResult(
                callID: request.id, name: request.name, content: content + note, isError: status != .completed
            )
        }
        let interrupted = ToolResult.interrupted(request).content

        if Task.isCancelled { return finish(.cancelled, interrupted, shown: "") }
        if let hostTools, let tool = hostTools.tools.first(where: { $0.name == request.name }) {
            guard tool.isReadOnly || mode != .plan, let input = request.input else {
                return finish(.failed, "The tool is not available in plan mode, or its arguments are not a JSON object.")
            }
            call = ToolCall(
                kind: .mcp, name: request.name, title: "AgentDesk · \(request.name)",
                input: input.object?.isEmpty == false ? input.prettyText : nil
            )
            show(.running)
            // It asks the user itself where that is necessary.
            let result = await hostTools.call(request.name, input)
            if Task.isCancelled { return finish(.cancelled, interrupted, shown: "") }
            return finish(result.isError ? .failed : .completed, result.text)
        }
        let invocation: ToolInvocation
        do {
            guard let tool = ToolName(rawValue: request.name), offered.contains(tool) else {
                throw ToolFailure("The tool \(request.name) is not available in this turn.")
            }
            invocation = try self.invocation(tool, request, mode: mode)
        } catch {
            return finish(.failed, (error as? ToolFailure)?.message ?? error.localizedDescription)
        }
        call = invocation.transcriptCall

        let permission = Permission(invocation, mode: mode, grants: grants)
        if case .ask(let subject, let grant) = permission {
            show(.awaitingApproval)
            let decision = await approval(ApprovalRequest(
                id: UUID().uuidString, itemID: itemID, subject: subject, sessionGrantLabel: grant?.label
            ))
            if Task.isCancelled { return finish(.cancelled, interrupted, shown: "") }
            switch decision {
            case .allow:
                break
            case .allowForSession:
                if let grant { grants.add(grant) }
            case .deny(let feedback):
                let detail = feedback.flatMap { $0.isEmpty ? nil : " Feedback from the user: \($0)" } ?? ""
                return finish(.declined, "The user declined this action." + detail, shown: feedback ?? "")
            case .answers:
                return finish(.declined, "The user declined this action.", shown: "")
            }
        }

        show(.running)
        var environment: [String: String] = [:]
        if case .command = invocation.action {
            environment = await services.environment()
            environment.merge(["PAGER": "cat", "GIT_PAGER": "cat"]) { _, new in new }
            if permission == .allowedByList { environment.merge(Self.unattendedGit) { _, new in new } }
        }
        let outcome = await invocation.execute(environment: environment)
        if Task.isCancelled {
            let output = [outcome.output, interrupted].filter { !$0.isEmpty }.joined(separator: "\n")
            return finish(.cancelled, output, shown: outcome.output, exitCode: outcome.exitCode)
        }
        return finish(outcome.isError ? .failed : .completed, outcome.output, exitCode: outcome.exitCode)
    }

    /// Keeps repository configuration from starting programs during a command nobody reviewed.
    private static let unattendedGit = [
        "GIT_CONFIG_COUNT": "2",
        "GIT_CONFIG_KEY_0": "core.fsmonitor", "GIT_CONFIG_VALUE_0": "false",
        "GIT_CONFIG_KEY_1": "safe.bareRepository", "GIT_CONFIG_VALUE_1": "explicit",
    ]

    private func approval(_ request: ApprovalRequest) async -> ApprovalDecision {
        if Task.isCancelled { return .deny(feedback: nil) }
        return await withCheckedContinuation { waiter in
            approvals[request.id] = waiter
            emit(.approvalRequested(request))
        }
    }

    // MARK: Private

    private func target(for modelID: String?) async throws -> Target {
        let endpoints = try await services.endpoints.all()
        let endpoint: APIEndpoint
        let model: APIEndpoint.Model
        if let modelID {
            // Model names may contain slashes; endpoint IDs do not.
            let parts = modelID.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, let match = endpoints.first(where: { $0.id == parts[0] }),
                  let found = match.models.first(where: { $0.id == parts[1] })
            else { throw AgentError.requestFailed("这个模型已经不在设置里了，请换一个模型。") }
            (endpoint, model) = (match, found)
        } else {
            guard let match = endpoints.first(where: { !$0.models.isEmpty }), let found = match.models.first
            else { throw AgentError.requestFailed("还没有可用的模型，请先在设置中添加服务和模型。") }
            (endpoint, model) = (match, found)
        }
        return Target(endpoint: endpoint, model: model, key: try services.credentials.key(for: endpoint.id))
    }

    private func emit(_ event: AgentEvent) {
        transcript.apply(event)
        continuation.yield(event)
    }

    private func notice(_ level: Notice.Level, _ text: String) {
        emit(.item(TranscriptItem(
            id: UUID().uuidString, timestamp: .now, content: .notice(Notice(level: level, text: text))
        )))
    }

    private func persist() async {
        guard !isDiscarded else { return }
        record.items = transcript.items
        record.updatedAt = .now
        do {
            try await services.sessions.save(record)
        } catch {
            guard !hasReportedSaveFailure else { return }
            hasReportedSaveFailure = true
            notice(.warning, "会话记录保存失败：\(error.localizedDescription)")
        }
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }
}
