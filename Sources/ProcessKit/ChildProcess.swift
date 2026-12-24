import Foundation

/// A child process with piped standard streams.
///
/// `Foundation.Process` supplies spawning and reaping. Pipe I/O is done with plain `read`/`write`
/// because `FileHandle` raises Objective-C exceptions when the peer goes away.
final class ChildProcess: @unchecked Sendable {
    struct ExitStatus: Sendable {
        var code: Int32
        var wasSignalled: Bool
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let error = Pipe()
    private let writer = DispatchQueue(label: "agentdesk.child.stdin")
    private let reader = DispatchQueue(label: "agentdesk.child.stdout")
    private let errorReader = DispatchQueue(label: "agentdesk.child.stderr", qos: .utility)

    // Guarded by `lock`.
    private let lock = NSLock()
    private var errorTail = Data()
    private var exit: ExitStatus?
    private var isOutputFinished = false
    private var isErrorFinished = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []

    // Confined to `writer`.
    private var isInputClosed = false

    init(executable: URL, arguments: [String], environment: [String: String], directory: URL?) {
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = error
    }

    var isRunning: Bool { process.isRunning }

    var standardErrorTail: String {
        String(decoding: lock.withLock { errorTail }, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// - Parameter onOutput: Receives chunks of standard output in order, on a private serial queue.
    func start(onOutput: @escaping @Sendable (Data) -> Void) throws {
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.terminationHandler = { [weak self] process in
            self?.processDidExit(ExitStatus(
                code: process.terminationStatus, wasSignalled: process.terminationReason == .uncaughtSignal
            ))
        }
        try process.run()
        read(output.fileHandleForReading, on: reader, handler: onOutput) { [weak self] in
            self?.streamDidFinish(\.isOutputFinished)
        }
        read(error.fileHandleForReading, on: errorReader, handler: { [weak self] in self?.appendError($0) }) {
            [weak self] in self?.streamDidFinish(\.isErrorFinished)
        }
    }

    func write(_ data: Data) {
        writer.async { [self] in
            guard !isInputClosed else { return }
            let descriptor = input.fileHandleForWriting.fileDescriptor
            let succeeded = data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                    if count > 0 {
                        offset += count
                    } else if errno != EINTR {
                        return false
                    }
                }
                return true
            }
            if !succeeded { closeInputNow() }
        }
    }

    func closeInput() {
        writer.async { [self] in closeInputNow() }
    }

    private func closeInputNow() {
        guard !isInputClosed else { return }
        isInputClosed = true
        try? input.fileHandleForWriting.close()
    }

    /// SIGTERM, then SIGKILL if the process is still alive after `grace`.
    func terminate(grace: Duration) {
        guard process.isRunning else { return }
        process.terminate()
        let identifier = process.processIdentifier
        let delay = Double(grace.components.seconds) + Double(grace.components.attoseconds) / 1e18
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [process] in
            if process.isRunning { kill(identifier, SIGKILL) }
        }
    }

    /// Returns once the process has exited and both of its output streams have been delivered.
    func waitUntilFinished() async {
        await withCheckedContinuation { continuation in
            let isDone = lock.withLock {
                if isFinished { return true }
                finishWaiters.append(continuation)
                return false
            }
            if isDone { continuation.resume() }
        }
    }

    func exitStatus() async -> ExitStatus {
        await waitUntilFinished()
        return lock.withLock { exit } ?? ExitStatus(code: -1, wasSignalled: false)
    }

    // MARK: Private

    private func read(
        _ handle: FileHandle,
        on queue: DispatchQueue,
        handler: @escaping @Sendable (Data) -> Void,
        completion: @escaping @Sendable () -> Void
    ) {
        let descriptor = handle.fileDescriptor
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                handler(Data(buffer[0..<count]))
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                source.cancel()
            }
        }
        source.setCancelHandler {
            try? handle.close()
            completion()
        }
        source.activate()
    }

    private func appendError(_ chunk: Data) {
        lock.withLock {
            errorTail.append(chunk)
            if errorTail.count > 16_384 { errorTail = Data(errorTail.suffix(8_192)) }
        }
    }

    private func processDidExit(_ status: ExitStatus) {
        lock.withLock { exit = status }
        resumeWaitersIfFinished()
        // A surviving grandchild can keep the pipes open; do not wait for it forever.
        reader.asyncAfter(deadline: .now() + 1) { [self] in
            streamDidFinish(\.isOutputFinished)
            streamDidFinish(\.isErrorFinished)
        }
    }

    private func streamDidFinish(_ flag: ReferenceWritableKeyPath<ChildProcess, Bool>) {
        lock.withLock { self[keyPath: flag] = true }
        resumeWaitersIfFinished()
    }

    /// Call with `lock` held.
    private var isFinished: Bool { exit != nil && isOutputFinished && isErrorFinished }

    private func resumeWaitersIfFinished() {
        let waiters = lock.withLock {
            guard isFinished else { return [CheckedContinuation<Void, Never>]() }
            defer { finishWaiters = [] }
            return finishWaiters
        }
        waiters.forEach { $0.resume() }
    }
}
