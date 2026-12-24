/// A helper agent started by a tool call. The side panel shows its own transcript.
public struct Subagent: Identifiable, Codable, Sendable, Hashable {
    /// Opaque to the app. Unique within the session, and the same in live events and in history.
    public var id: String
    /// One line: what the agent was asked to do.
    public var title: String
    /// Type, role or nickname, e.g. "Explore".
    public var role: String?
    public var modelID: String?
    /// Independent of the tool call's own status: a background agent keeps running after the call
    /// that started it has completed.
    public var status: ToolCall.Status

    public init(
        id: String, title: String, role: String? = nil, modelID: String? = nil, status: ToolCall.Status = .running
    ) {
        self.id = id
        self.title = title
        self.role = role
        self.modelID = modelID
        self.status = status
    }
}
