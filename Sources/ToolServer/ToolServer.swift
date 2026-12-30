import AgentCore
import Foundation
import Network

/// Offers AgentDesk's own tools to the clients: an MCP server (Streamable HTTP, without sessions) that
/// only listens on the loopback interface. Every agent session has a token of its own.
public actor ToolServer {
    public typealias Handler = @Sendable (_ tool: String, _ arguments: JSON) async -> HostToolResult

    struct Client: Sendable {
        var tools: [HostTool]
        var instructions: String
        var handler: Handler
    }

    private var clients: [String: Client] = [:]
    private var listening: Task<(NWListener, URL), any Error>?
    private let progressInterval: Duration
    private let queue = DispatchQueue(label: "AgentDesk.ToolServer")

    /// - Parameter progressInterval: How often a caller hears that its call is still being worked on.
    ///   Claude Code gives up on servers that stay silent for minutes.
    public init(progressInterval: Duration = .seconds(20)) {
        self.progressInterval = progressInterval
    }

    /// Admits a session. The server starts with the first one.
    public func register(
        tools: [HostTool], instructions: String, handler: @escaping Handler
    ) async throws -> HostTools {
        let url = try await start()
        // `SystemRandomNumberGenerator` is cryptographically secure on Apple platforms.
        let token = (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 36) }.joined()
        clients[token] = Client(tools: tools, instructions: instructions, handler: handler)
        return HostTools(tools: tools, url: url, token: token, call: handler)
    }

    /// From now on the token opens nothing.
    public func revoke(_ token: String) { clients[token] = nil }

    public func stop() async {
        clients = [:]
        let task = listening
        listening = nil
        (try? await task?.value)?.0.cancel()
    }

    // MARK: Listening

    private func start() async throws -> URL {
        if let listening, let (listener, url) = try? await listening.value, listener.state == .ready { return url }
        let task = Task { try await listen() }
        listening = task
        return try await task.value.1
    }

    private func listen() async throws -> (NWListener, URL) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self, queue] connection in
            connection.start(queue: queue)
            Task { [weak self] in
                await self?.serve(ToolConnection(connection))
                connection.cancel()
            }
        }
        let states = AsyncStream<NWListener.State> { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
        }
        listener.start(queue: queue)
        for await state in states {
            switch state {
            case .ready:
                guard let port = listener.port?.rawValue, let url = URL(string: "http://127.0.0.1:\(port)/mcp") else { break }
                return (listener, url)
            case .failed(let error):
                throw error
            case .cancelled:
                throw CancellationError()
            default:
                continue
            }
        }
        throw CancellationError()
    }

    // MARK: Requests

    private func serve(_ connection: ToolConnection) async {
        while true {
            do {
                guard let request = try await connection.nextRequest() else { return }
                guard await answer(request, on: connection) else { return }
            } catch let failure as HTTPRequest.Failure {
                let status = switch failure {
                case .malformed: 400
                case .tooLarge: 413
                case .unsupportedEncoding: 411
                }
                return await connection.send(HTTPResponse(status: status, headers: ["Connection": "close"]).data)
            } catch {
                return
            }
        }
    }

    /// - Returns: Whether the connection can take another request.
    private func answer(_ request: HTTPRequest, on connection: ToolConnection) async -> Bool {
        func reply(_ status: Int, _ body: JSON? = nil) async -> Bool {
            var response = HTTPResponse(status: status)
            if let body {
                response.headers["Content-Type"] = "application/json"
                response.body = body.data()
            }
            await connection.send(response.data)
            return request.headers["connection"]?.lowercased() != "close"
        }
        // Web pages can reach the loopback interface, too. No client of ours sends an origin.
        guard request.headers["origin"] == nil else { return await reply(403) }
        guard request.path == "/mcp" else { return await reply(404) }
        let authorization = request.headers["authorization"] ?? ""
        guard authorization.hasPrefix("Bearer "), let client = clients[String(authorization.dropFirst(7))] else {
            return await reply(401)
        }
        // There are no sessions to end and no messages of our own to listen for.
        guard request.method == "POST" else { return await reply(405) }
        guard let message = try? JSON(parsing: request.body), let method = message["method"].string else {
            return await reply(400)
        }
        let id = message["id"]
        guard !id.isNull else { return await reply(202) }

        if method == "tools/call" {
            await run(message, for: client, on: connection)
            return false
        }
        return await reply(200, Self.respond(to: method, message["params"], id: id, client: client))
    }

    private static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static func respond(to method: String, _ params: JSON, id: JSON, client: Client) -> JSON {
        let result: JSON
        switch method {
        case "initialize":
            let requested = params["protocolVersion"].string ?? ""
            result = [
                "protocolVersion": protocolVersions.contains(requested) ? requested : protocolVersions[1],
                "capabilities": ["tools": [:] as JSON] as JSON,
                "serverInfo": ["name": HostTools.serverName, "title": "AgentDesk", "version": "0.1.0"] as JSON,
                "instructions": client.instructions,
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": client.tools.map { tool -> JSON in
                [
                    "name": tool.name, "description": tool.description, "inputSchema": tool.parameters,
                    "annotations": [
                        "readOnlyHint": tool.isReadOnly, "destructiveHint": false, "openWorldHint": false,
                    ] as JSON,
                ]
            }]
        default:
            return [
                "jsonrpc": "2.0", "id": id,
                "error": ["code": -32_601, "message": "Method not found: \(method)"] as JSON,
            ]
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    /// Answers with an event stream, as the call may wait for the user for a long time. When the caller
    /// goes away, the call is cancelled.
    private func run(_ message: JSON, for client: Client, on connection: ToolConnection) async {
        await connection.send(HTTPResponse.eventStreamHead)
        let params = message["params"]
        let name = params["name"].string ?? ""
        let arguments = params["arguments"].object == nil ? [:] : params["arguments"]
        let call = Task {
            guard client.tools.contains(where: { $0.name == name }) else {
                return HostToolResult("There is no tool named \(name).", isError: true)
            }
            return await client.handler(name, arguments)
        }
        let progressToken = params["_meta"]["progressToken"]
        let heartbeat = Task { [progressInterval] in
            var count = 0
            while (try? await Task.sleep(for: progressInterval)) != nil {
                count += 1
                guard !progressToken.isNull else {
                    await connection.send(Data(": waiting\n\n".utf8))
                    continue
                }
                await connection.sendEvent([
                    "jsonrpc": "2.0", "method": "notifications/progress",
                    "params": ["progressToken": progressToken, "progress": count] as JSON,
                ])
            }
        }
        let watchdog = Task {
            await connection.waitUntilClosed()
            call.cancel()
        }
        let result = await call.value
        heartbeat.cancel()
        // An event must not end up inside another one.
        await heartbeat.value
        await connection.sendEvent([
            "jsonrpc": "2.0", "id": message["id"],
            "result": [
                "content": [["type": "text", "text": result.text] as JSON], "isError": result.isError,
            ] as JSON,
        ])
        await connection.finish()
        watchdog.cancel()
    }
}

/// `async` access to one connection. The methods are never called concurrently, except that
/// `waitUntilClosed` runs beside `send`.
private actor ToolConnection {
    private let connection: NWConnection
    private var buffer = Data()

    init(_ connection: NWConnection) { self.connection = connection }

    /// `nil` when the client has closed the connection.
    func nextRequest() async throws -> HTTPRequest? {
        while true {
            if let request = try HTTPRequest.take(from: &buffer) { return request }
            guard let data = try await receive() else { return nil }
            buffer += data
        }
    }

    func waitUntilClosed() async {
        while let data = try? await receive() { buffer += data }
    }

    func sendEvent(_ message: JSON) async {
        // JSON text has no raw line breaks, so one `data` line is enough.
        await send(Data("event: message\ndata: \(message.text)\n\n".utf8))
    }

    /// A connection that fails shows when reading from it.
    func send(_ data: Data) async {
        await withCheckedContinuation { waiter in
            connection.send(content: data, completion: .contentProcessed { _ in waiter.resume() })
        }
    }

    func finish() async {
        await withCheckedContinuation { waiter in
            connection.send(
                content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in waiter.resume() }
            )
        }
    }

    private func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { waiter in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    waiter.resume(returning: data)
                } else if let error {
                    waiter.resume(throwing: error)
                } else {
                    // Neither data nor an error means that the client is done.
                    waiter.resume(returning: nil)
                }
            }
        }
    }
}
