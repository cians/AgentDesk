import Foundation

/// A client AgentDesk can drive. Implementations must be safe to call from any task.
public protocol AgentProvider: AnyObject, Sendable {
    var id: ProviderID { get }

    /// Whether the client is installed and signed in. Must not start a model turn.
    func status() async -> ProviderStatus

    /// Models available to the signed-in account. Implementations cache; `refresh` bypasses the cache.
    func models(refresh: Bool) async throws -> [ModelInfo]

    /// Every top-level session in the client's own history, newest first, including sessions made
    /// by other front ends. Sub-agent and archived sessions are excluded.
    func sessions() async throws -> [SessionSummary]

    /// When anything was last added to the session, by whichever front end. Cheap, as it is asked
    /// whenever the user returns to the session. `nil` when the provider cannot tell.
    func lastChange(of session: SessionSummary) async -> Date?

    /// Whether other front ends cannot continue a session while it is open here.
    var locksOpenSessions: Bool { get }

    /// Full history of a session. Read-only: must not modify the client's store.
    func history(of session: SessionSummary) async throws -> SessionHistory

    /// Transcript of a sub-agent of `session`, as far as the client has recorded it; also used while
    /// the sub-agent is still running. Item IDs match those of the live `.subagent` events.
    func subagentHistory(_ id: Subagent.ID, of session: SessionSummary) async throws -> SessionHistory

    /// What the client currently records about sub-agents that the history called running. No live
    /// session reports on those: they may work in another process, or have ended with one. Cheap, as it
    /// is asked again and again. Leaves out agents it cannot tell anything about right now; `nil`
    /// when asking again would not help either.
    func subagentStatuses(
        _ ids: Set<Subagent.ID>, of session: SessionSummary
    ) async -> [Subagent.ID: ToolCall.Status]?

    /// Starts a new session, or continues `configuration.resuming`.
    func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession

    /// Remaining subscription quota. `nil` when the provider has no such concept.
    func usageLimits() async throws -> UsageLimits?

    /// Terminates every child process. Called when the app quits.
    func shutdown() async
}

extension AgentProvider {
    public func lastChange(of session: SessionSummary) async -> Date? { nil }

    public func subagentStatuses(
        _ ids: Set<Subagent.ID>, of session: SessionSummary
    ) async -> [Subagent.ID: ToolCall.Status]? { nil }

    public var locksOpenSessions: Bool { false }

    /// For providers without sub-agents.
    public func subagentHistory(_ id: Subagent.ID, of session: SessionSummary) async throws -> SessionHistory {
        SessionHistory(items: [])
    }
}

public struct SessionConfiguration: Sendable, Hashable {
    /// Existing working directory for the session.
    public var directory: String
    /// Native session ID to continue; `nil` creates a new session.
    public var resuming: String?
    public var settings: TurnSettings
    /// What AgentDesk adds to the client's own tools.
    public var hostTools: HostTools?

    public init(
        directory: String, resuming: String? = nil, settings: TurnSettings, hostTools: HostTools? = nil
    ) {
        self.directory = directory
        self.resuming = resuming
        self.settings = settings
        self.hostTools = hostTools
    }
}

/// A live connection to one session.
///
/// Turn contract: `send` starts a turn and returns once the client accepted it. Exactly one
/// `.turnFinished` follows every successful `send`, whatever happens (completion, interruption,
/// failure, process death). A `send` that throws emits no `.turnFinished`. The app never calls
/// `send` while a turn is running.
///
/// Some clients also start turns on their own, e.g. to react to a background agent that finished.
/// Such a turn begins with `.turnStarted` and ends with its own `.turnFinished`.
public protocol AgentSession: AnyObject, Sendable {
    /// Known as soon as the session exists, before the first turn.
    var key: SessionKey { get }

    /// Everything that happens in the session, in order. Single consumer. Finishes after `close()`
    /// or when the client goes away.
    var events: AsyncStream<AgentEvent> { get }

    /// Applies `settings` (model, effort, permission mode may differ from the previous turn) and
    /// starts a turn.
    func send(_ input: UserInput, settings: TurnSettings) async throws

    /// Hands the running turn a message, which the model sees with its next request. `.steered(id)`
    /// reports that the turn has taken it in. If that has not happened by `.turnFinished`, the
    /// client will not act on the message any more and it is the app's again. Throws when there is
    /// no turn to steer.
    func steer(_ input: UserInput, id: String) async throws

    /// Stops the running turn. The turn still ends with `.turnFinished`. No-op when idle.
    func interrupt() async

    /// Answers an outstanding `.approvalRequested`. Unknown IDs are ignored.
    func respond(to requestID: String, with decision: ApprovalDecision) async

    /// The most detailed context breakdown available right now. May query the client, but must
    /// not start a model turn. `nil` when nothing is known yet.
    func contextUsage() async -> ContextUsage?

    /// Releases the session's resources. Idempotent.
    func close() async
}

public struct UserInput: Sendable, Hashable {
    /// Who wrote a message. Clients cannot tell; the text says so where it was not the user.
    public enum Author: Sendable, Hashable {
        case user
        /// The agent of another session.
        case session(SessionKey)
        /// AgentDesk, to report on a session that is being watched.
        case watch(SessionKey)
    }

    public var text: String
    public var attachments: [Attachment]
    public var author: Author

    public init(text: String, attachments: [Attachment] = [], author: Author = .user) {
        self.text = text
        self.attachments = attachments
        self.author = author
    }

    public var images: [Attachment] { attachments.filter { $0.kind == .image } }

    /// The prompt with non-image attachments referenced by absolute path, which every client
    /// can open with its own file tools.
    public var promptText: String {
        let paths = attachments.filter { $0.kind == .file }.compactMap(\.path)
        guard !paths.isEmpty else { return text }
        let references = paths.map { "- \($0)" }.joined(separator: "\n")
        let block = "附件文件：\n\(references)"
        return text.isEmpty ? block : "\(text)\n\n\(block)"
    }
}

public enum AgentEvent: Sendable, Hashable {
    /// Inserts the item, or replaces the item with the same ID in place.
    /// Sessions never emit the user's own input; the app adds it when sending.
    case item(TranscriptItem)
    /// Appends to the text of an existing `assistant` or `reasoning` item, or to the output of a `tool` item.
    case textDelta(itemID: String, delta: String)
    /// The running turn has taken in the message given to `steer` under this ID.
    case steered(id: String)
    case approvalRequested(ApprovalRequest)
    /// The request no longer needs an answer (answered, or withdrawn by the client).
    case approvalResolved(id: String)
    case titleChanged(String)
    case contextUsage(ContextUsage)
    case commandsChanged([SlashCommand])
    /// The client started a turn that was not requested through `send`.
    case turnStarted
    case turnFinished(TurnResult)
    /// Something happened inside a sub-agent; `event` is `.item` or `.textDelta`. May arrive between
    /// turns. Approvals a sub-agent needs are reported as ordinary `.approvalRequested`.
    indirect case subagent(id: Subagent.ID, event: AgentEvent)
}

public struct TurnResult: Sendable, Hashable {
    public var status: TurnSummary.Status
    /// Set when `status` is `.failed`.
    public var error: AgentError?
    public var durationMs: Int?

    public init(status: TurnSummary.Status, error: AgentError? = nil, durationMs: Int? = nil) {
        self.status = status
        self.error = error
        self.durationMs = durationMs
    }
}


public struct SlashCommand: Identifiable, Sendable, Hashable, Codable {
    /// Without the leading slash.
    public var name: String
    public var detail: String
    public var argumentHint: String?

    public var id: String { name }

    public init(name: String, detail: String, argumentHint: String? = nil) {
        self.name = name
        self.detail = detail
        self.argumentHint = argumentHint
    }
}

public struct ProviderStatus: Sendable, Hashable {
    public enum State: Sendable, Hashable {
        case ready
        case notInstalled
        case notSignedIn
        /// Installed, but unusable for the given reason.
        case unavailable(String)
    }

    public var state: State
    public var version: String?
    public var executablePath: String?
    /// Plan or account label, e.g. "Max" or "Google AI Pro". Never an email address.
    public var accountLabel: String?

    public init(state: State, version: String? = nil, executablePath: String? = nil, accountLabel: String? = nil) {
        self.state = state
        self.version = version
        self.executablePath = executablePath
        self.accountLabel = accountLabel
    }
}
