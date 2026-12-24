import AgentCore
import Foundation
import ProcessKit

/// In-memory `LineTransport` for tests: records what the provider sends and lets the test
/// play the client's side of the conversation.
public final class ScriptedTransport: LineTransport, @unchecked Sendable {
    public let lines: AsyncStream<Data>

    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var sentMessages: [JSON] = []
    private var isTerminated = false
    private var detail: String?
    private var responder: (@Sendable (JSON, ScriptedTransport) -> Void)?

    /// - Parameter onSend: Called for every message the provider sends, typically to `emit` a reply.
    public init(onSend: (@Sendable (JSON, ScriptedTransport) -> Void)? = nil) {
        (lines, continuation) = AsyncStream.makeStream()
        responder = onSend
    }

    // MARK: Test side

    public func emit(_ message: JSON) {
        continuation.yield(message.data())
    }

    /// Emits every non-empty line of a JSONL fixture.
    public func emit(jsonLines: String) {
        for line in jsonLines.split(separator: "\n") { continuation.yield(Data(line.utf8)) }
    }

    /// Simulates the peer exiting.
    public func finish(detail: String? = nil) {
        lock.withLock { self.detail = detail }
        continuation.finish()
    }

    public var sent: [JSON] { lock.withLock { sentMessages } }
    public var wasTerminated: Bool { lock.withLock { isTerminated } }

    /// Waits until a sent message satisfies `predicate`; returns `nil` after `timeout`.
    public func waitForSent(
        timeout: Duration = .seconds(5), where predicate: @Sendable (JSON) -> Bool
    ) async -> JSON? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let match = sent.first(where: predicate) { return match }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    // MARK: LineTransport

    public func send(_ line: Data) {
        guard let message = try? JSON(parsing: line) else { return }
        let responder = lock.withLock {
            sentMessages.append(message)
            return self.responder
        }
        responder?(message, self)
    }

    public func terminate() {
        lock.withLock { isTerminated = true }
        continuation.finish()
    }

    public func exitDetail() async -> String? { lock.withLock { detail } }
}
