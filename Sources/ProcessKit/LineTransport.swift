import Foundation

/// A bidirectional stream of newline-delimited messages.
///
/// Providers talk to this protocol rather than to a process so that tests can replay recorded
/// sessions through `ScriptedTransport` (see `Tests/TestSupport`).
public protocol LineTransport: AnyObject, Sendable {
    /// Incoming lines without the newline. Single consumer. Finishes when the peer goes away.
    var lines: AsyncStream<Data> { get }

    /// Enqueues one line; the newline is added. Silently dropped once the peer is gone.
    func send(_ line: Data)

    /// Asks the peer to exit. Safe to call repeatedly.
    func terminate()

    /// Diagnostic text once `lines` has finished, e.g. the last output on standard error.
    func exitDetail() async -> String?
}

/// `LineTransport` over the standard streams of a child process.
public final class LineProcess: LineTransport, @unchecked Sendable {
    public let lines: AsyncStream<Data>

    private let child: ChildProcess
    private let continuation: AsyncStream<Data>.Continuation

    // Confined to the child's serial output queue.
    private var partialLine = Data()

    /// - Parameter environment: Full environment of the child, normally
    ///   `ShellEnvironment.shared.variables()` plus provider-specific additions.
    public init(executable: URL, arguments: [String], environment: [String: String], directory: URL? = nil) {
        (lines, continuation) = AsyncStream.makeStream()
        child = ChildProcess(
            executable: executable, arguments: arguments, environment: environment, directory: directory
        )
    }

    deinit {
        child.terminate(grace: .seconds(2))
    }

    public func start() throws {
        try child.start { [weak self] chunk in self?.receive(chunk) }
        Task { [child, continuation, weak self] in
            await child.waitUntilFinished()
            self?.flushPartialLine()
            continuation.finish()
        }
    }

    public var isRunning: Bool { child.isRunning }

    public func send(_ line: Data) {
        child.write(line + [UInt8(ascii: "\n")])
    }

    public func terminate() {
        child.closeInput()
        child.terminate(grace: .seconds(3))
    }

    public func exitDetail() async -> String? {
        let status = await child.exitStatus()
        let message = child.standardErrorTail
        if !message.isEmpty { return String(message.suffix(2_000)) }
        return status.code == 0 ? nil : "\(status.wasSignalled ? "signal" : "exit code") \(status.code)"
    }

    private func receive(_ chunk: Data) {
        var rest = chunk[...]
        while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
            partialLine.append(rest[rest.startIndex..<newline])
            emitPartialLine()
            rest = rest[rest.index(after: newline)...]
        }
        partialLine.append(rest)
    }

    private func flushPartialLine() {
        // Output has finished, so nothing else touches `partialLine` any more.
        emitPartialLine()
    }

    private func emitPartialLine() {
        guard !partialLine.isEmpty else { return }
        continuation.yield(partialLine)
        partialLine = Data()
    }
}
