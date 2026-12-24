import Foundation

/// Runs one shell command in its own process group, so that interrupting it also stops everything
/// it started. `ProcessKit.CommandRunner` cannot do that, and drops the output on a timeout.
///
/// `@unchecked Sendable`: all mutable state is confined to `queue`.
final class ShellCommand: @unchecked Sendable {
    struct Result: Sendable {
        /// Standard output and standard error, interleaved.
        var output: String
        var exitCode: Int32
        var timedOut: Bool
    }

    /// Bytes kept from the start and from the end of long output.
    private static let keptBytes = 50_000

    private let queue = DispatchQueue(label: "agentdesk.api.command")
    private let group: pid_t
    private var head = Data()
    private var tail = Data()
    private var omitted = 0
    private var exitCode: Int32?
    private var isOutputClosed = false
    private var timedOut = false
    private var reader: (any DispatchSourceRead)?
    private var continuation: CheckedContinuation<Result, Never>?

    static func run(
        _ command: String, directory: String, environment: [String: String], timeout: Duration
    ) async throws -> Result {
        try Task.checkCancellation()
        let (group, output) = try spawn(command, directory: directory, environment: environment)
        let process = ShellCommand(group: group)
        let timer = Task {
            try await Task.sleep(for: timeout)
            process.terminate(becauseOfTimeout: true)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await process.result(reading: output)
        } onCancel: {
            process.terminate(becauseOfTimeout: false)
        }
    }

    private init(group: pid_t) {
        self.group = group
    }

    private func result(reading descriptor: Int32) async -> Result {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                self.continuation = continuation
                read(descriptor)
                Thread.detachNewThread { [self] in
                    var status: Int32 = 0
                    while waitpid(group, &status, 0) == -1, errno == EINTR {}
                    let signal = status & 0x7f
                    let code = signal == 0 ? (status >> 8) & 0xff : 128 + signal
                    queue.async { [self] in
                        exitCode = code
                        finishIfDone()
                        // A background child can keep the pipe open; do not wait for it.
                        queue.asyncAfter(deadline: .now() + 0.5) { [self] in
                            isOutputClosed = true
                            finishIfDone()
                        }
                    }
                }
            }
        }
    }

    private func terminate(becauseOfTimeout: Bool) {
        queue.async { [self] in
            guard exitCode == nil else { return }
            if becauseOfTimeout { timedOut = true }
            killpg(group, SIGTERM)
            queue.asyncAfter(deadline: .now() + 1) { [self] in _ = killpg(group, SIGKILL) }
        }
    }

    private func read(_ descriptor: Int32) {
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                append(Data(buffer[0..<count]))
            } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                isOutputClosed = true
                source.cancel()
                finishIfDone()
            }
        }
        source.setCancelHandler { close(descriptor) }
        reader = source
        source.activate()
    }

    private func append(_ chunk: Data) {
        let room = max(0, Self.keptBytes - head.count)
        head.append(chunk.prefix(room))
        tail.append(chunk.dropFirst(room))
        if tail.count > Self.keptBytes {
            omitted += tail.count - Self.keptBytes
            tail = Data(tail.suffix(Self.keptBytes))
        }
    }

    private func finishIfDone() {
        guard isOutputClosed, let exitCode, let continuation else { return }
        self.continuation = nil
        reader?.cancel()
        reader = nil
        var output = String(decoding: head, as: UTF8.self)
        if omitted > 0 { output += "\n…(\(omitted) bytes omitted)…\n" }
        output += String(decoding: tail, as: UTF8.self)
        continuation.resume(returning: Result(output: output, exitCode: exitCode, timedOut: timedOut))
    }

    private static func spawn(
        _ command: String, directory: String, environment: [String: String]
    ) throws -> (group: pid_t, output: Int32) {
        var descriptors: [Int32] = [0, 0]
        guard pipe(&descriptors) == 0 else { throw ToolFailure("Could not create a pipe.") }
        defer { close(descriptors[1]) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, descriptors[1], 1)
        posix_spawn_file_actions_adddup2(&actions, descriptors[1], 2)
        posix_spawn_file_actions_addchdir(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigfillset(&defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        ))

        // `-f` skips start-up files: the environment already comes from the login shell.
        let words: [String] = ["/bin/zsh", "-f", "-c", command]
        let arguments = words.map { strdup($0) } + [nil]
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }

        var identifier: pid_t = 0
        let status = posix_spawn(&identifier, "/bin/zsh", &actions, &attributes, arguments, variables)
        guard status == 0 else {
            close(descriptors[0])
            throw ToolFailure("Could not start the shell: \(String(cString: strerror(status)))")
        }
        return (identifier, descriptors[0])
    }
}
