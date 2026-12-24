import AgentCore
import Foundation

public struct RPCError: LocalizedError, Sendable, Hashable {
    public var code: Int
    public var message: String
    public var data: JSON

    public init(code: Int, message: String, data: JSON = .null) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var errorDescription: String? { message }

    // Local failures. The codes lie outside the range JSON-RPC reserves, so that they cannot be
    // mistaken for an answer; ACP, for one, uses -32000 for "authentication required".
    public static let connectionClosed = RPCError(code: 1, message: "连接已关闭")
    public static let timedOut = RPCError(code: 2, message: "请求超时")
    public static let cancelled = RPCError(code: 3, message: "已取消")
}

/// Bidirectional JSON-RPC 2.0 over a `LineTransport`.
public actor JSONRPCPeer {
    public enum Incoming: Sendable {
        case notification(method: String, params: JSON)
        /// The peer expects `reply(to:...)` with this `id` (a string or a number).
        case request(id: JSON, method: String, params: JSON)
        /// Outcome of `submit(_:_:tag:)`, delivered in order with the messages around it.
        case response(tag: String, Result<JSON, RPCError>)
    }

    /// Notifications, peer requests and submitted responses in arrival order.
    /// Single consumer. Finishes when the connection closes.
    public nonisolated let incoming: AsyncStream<Incoming>
    public nonisolated let transport: any LineTransport

    private enum Pending {
        case call(CheckedContinuation<JSON, any Error>)
        case submission(tag: String)
    }

    private let continuation: AsyncStream<Incoming>.Continuation
    private var pending: [Int: Pending] = [:]
    private var lastID = 0
    private var isClosed = false

    /// Starts reading immediately.
    public init(transport: any LineTransport) {
        self.transport = transport
        (incoming, continuation) = AsyncStream.makeStream()
        Task { [weak self] in
            for await line in transport.lines {
                guard let self else { return }
                await self.receive(line)
            }
            await self?.close()
        }
    }

    /// Sends a request and waits for its result. Throws `RPCError`.
    public func call(_ method: String, _ params: JSON = [:], timeout: Duration? = .seconds(60)) async throws -> JSON {
        guard !isClosed else { throw RPCError.connectionClosed }
        let id = nextID()
        let timer = timeout.map { timeout in
            Task { [weak self] in
                try await Task.sleep(for: timeout)
                await self?.fail(id, with: .timedOut)
            }
        }
        defer { timer?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = .call(continuation)
                write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            }
        } onCancel: {
            Task { [weak self] in await self?.fail(id, with: .cancelled) }
        }
    }

    /// Sends a request whose response is delivered through `incoming`, after every message the
    /// peer sent before it. Use this when the response marks the end of a series of notifications.
    public func submit(_ method: String, _ params: JSON, tag: String) {
        let id = nextID()
        guard !isClosed else {
            continuation.yield(.response(tag: tag, .failure(.connectionClosed)))
            return
        }
        pending[id] = .submission(tag: tag)
        write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    /// Sent right away, so it may overtake a `submit` that has not returned yet.
    public nonisolated func notify(_ method: String, _ params: JSON? = nil) {
        write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    public nonisolated func reply(to id: JSON, result: JSON) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    public nonisolated func reply(to id: JSON, error: RPCError) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": error.code, "message": error.message] as JSON])
    }

    // MARK: Private

    private func nextID() -> Int {
        lastID += 1
        return lastID
    }

    private nonisolated func write(_ message: JSON) {
        transport.send(message.data())
    }

    private func receive(_ line: Data) {
        // Tolerate stray non-JSON output such as warnings printed to stdout.
        guard let message = try? JSON(parsing: line) else { return }
        if let method = message["method"].string {
            let id = message["id"]
            continuation.yield(
                id.isNull
                    ? .notification(method: method, params: message["params"])
                    : .request(id: id, method: method, params: message["params"])
            )
        } else if let id = message["id"].int {
            let error = message["error"]
            let result: Result<JSON, RPCError> = error.isNull
                ? .success(message["result"])
                : .failure(RPCError(
                    code: error["code"].int ?? 0,
                    message: error["message"].string ?? error.text,
                    data: error["data"]
                ))
            finish(id, with: result)
        }
    }

    private func fail(_ id: Int, with error: RPCError) {
        finish(id, with: .failure(error))
    }

    private func finish(_ id: Int, with result: Result<JSON, RPCError>) {
        switch pending.removeValue(forKey: id) {
        case .call(let waiter): waiter.resume(with: result.mapError { $0 as any Error })
        case .submission(let tag): continuation.yield(.response(tag: tag, result))
        case nil: break
        }
    }

    private func close() {
        isClosed = true
        for id in pending.keys.sorted() { fail(id, with: .connectionClosed) }
        continuation.finish()
    }
}
