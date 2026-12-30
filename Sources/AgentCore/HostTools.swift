import Foundation

/// A tool that AgentDesk itself offers to the agent of a session.
public struct HostTool: Sendable, Hashable {
    public var name: String
    /// For the model, in English.
    public var description: String
    /// JSON Schema of the arguments, an object.
    public var parameters: JSON
    public var isReadOnly: Bool

    public init(name: String, description: String, parameters: JSON, isReadOnly: Bool) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.isReadOnly = isReadOnly
    }
}

public struct HostToolResult: Sendable, Hashable {
    /// For the model, in English.
    public var text: String
    public var isError: Bool

    public init(_ text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }
}

/// AgentDesk's own tools as one session gets them.
///
/// Clients reach them as an MCP server on this Mac. The built-in agent loop calls them directly.
/// They ask the user themselves where that is necessary, so clients should let every call through.
public struct HostTools: Sendable, Hashable {
    /// The name clients know the MCP server by. They derive the names of the tools from it.
    public static let serverName = "agentdesk"

    public var tools: [HostTool]
    /// The MCP server (Streamable HTTP).
    public var url: URL
    /// Bearer token. Tells the server which session is calling, so it must not reach any other.
    public var token: String
    public var call: @Sendable (_ tool: String, _ arguments: JSON) async -> HostToolResult

    public init(
        tools: [HostTool], url: URL, token: String,
        call: @escaping @Sendable (_ tool: String, _ arguments: JSON) async -> HostToolResult
    ) {
        self.tools = tools
        self.url = url
        self.token = token
        self.call = call
    }

    /// How long a client should wait for an answer. A call may have to wait for the user.
    public static let timeout = Duration.seconds(3_600)

    public static func == (lhs: HostTools, rhs: HostTools) -> Bool {
        lhs.token == rhs.token && lhs.url == rhs.url && lhs.tools == rhs.tools
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(token) }
}
