import AgentCore
import Foundation
import ProcessKit

/// The control protocol over one `claude` process: correlates our requests with their responses
/// and passes everything else on in arrival order.
actor ClaudeConnection {
    /// Single consumer. Finishes when the process goes away.
    nonisolated let messages: AsyncStream<JSON>
    nonisolated let transport: any LineTransport

    private let continuation: AsyncStream<JSON>.Continuation
    private var pending: [String: CheckedContinuation<JSON, any Error>] = [:]
    private var isClosed = false

    init(transport: any LineTransport) {
        self.transport = transport
        (messages, continuation) = AsyncStream.makeStream()
        Task { [weak self] in
            for await line in transport.lines {
                guard let self else { return }
                await self.receive(line)
            }
            await self?.close()
        }
    }

    /// Sends a control request and returns the `response` payload.
    func request(_ request: JSON, timeout: Duration = .seconds(30)) async throws -> JSON {
        guard !isClosed else { throw await exitError() }
        let id = UUID().uuidString
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            let subtype = request["subtype"].string ?? ""
            await self?.fail(id, with: .requestFailed("Claude Code 没有响应（\(subtype)）。"))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            send(Self.envelope(id: id, request: request))
        }
    }

    /// Sends a control request whose answer does not matter.
    nonisolated func post(_ request: JSON) {
        send(Self.envelope(id: UUID().uuidString, request: request))
    }

    nonisolated func send(_ message: JSON) {
        transport.send(message.data())
    }

    nonisolated func terminate() {
        transport.terminate()
    }

    /// Ends the process and returns once it is gone.
    func shutdown() async {
        transport.terminate()
        _ = await transport.exitDetail()
    }

    func exitError() async -> AgentError {
        .processExited(.claude, detail: await transport.exitDetail())
    }

    private static func envelope(id: String, request: JSON) -> JSON {
        ["type": "control_request", "request_id": id, "request": request]
    }

    private func receive(_ line: Data) {
        // Tolerate stray non-JSON output such as warnings printed to stdout.
        guard let message = try? JSON(parsing: line) else { return }
        guard message["type"].string == "control_response" else {
            continuation.yield(message)
            return
        }
        let response = message["response"]
        guard let id = response["request_id"].string, let waiter = pending.removeValue(forKey: id) else { return }
        if response["subtype"].string == "error" {
            waiter.resume(throwing: AgentError.requestFailed(response["error"].string ?? "Claude Code 拒绝了请求。"))
        } else {
            waiter.resume(returning: response["response"])
        }
    }

    private func fail(_ id: String, with error: AgentError) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func close() async {
        isClosed = true
        let error = await exitError()
        for waiter in pending.values { waiter.resume(throwing: error) }
        pending = [:]
        continuation.finish()
    }
}
