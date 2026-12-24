import Foundation

/// Runs short-lived commands to completion.
public enum CommandRunner {
    public struct Output: Sendable {
        public var exitCode: Int32
        public var standardOutput: Data
        public var standardError: String

        public var text: String { String(decoding: standardOutput, as: UTF8.self) }
    }

    public struct TimedOut: LocalizedError {
        public let command: String
        public var errorDescription: String? { "命令超时：\(command)" }
    }

    /// Standard input is empty. On timeout the process is killed and `TimedOut` is thrown.
    /// - Parameter environment: Defaults to the login shell's environment.
    public static func run(
        _ executable: URL,
        _ arguments: [String],
        environment: [String: String]? = nil,
        directory: URL? = nil,
        timeout: Duration = .seconds(30)
    ) async throws -> Output {
        let variables = if let environment { environment } else { await ShellEnvironment.shared.variables() }
        let process = ChildProcess(
            executable: executable, arguments: arguments, environment: variables, directory: directory
        )
        let collected = DataBox()
        try process.start(onOutput: collected.append)
        process.closeInput()

        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await process.waitUntilFinished(); return false }
            group.addTask { ((try? await Task.sleep(for: timeout)) != nil) }
            let first = await group.next() ?? false
            if first || Task.isCancelled { process.terminate(grace: .zero) }
            group.cancelAll()
            return first
        }
        try Task.checkCancellation()
        if timedOut { throw TimedOut(command: executable.lastPathComponent) }
        return Output(
            exitCode: await process.exitStatus().code,
            standardOutput: collected.data,
            standardError: process.standardErrorTail
        )
    }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ chunk: Data) { lock.withLock { storage.append(chunk) } }
    var data: Data { lock.withLock { storage } }
}
