import AgentCore
import Foundation
import ProcessKit

struct CommandResult: Sendable {
    var exitCode: Int32
    var output: String
    var errorOutput: String
}

/// Every way this module starts `agy`, so that tests can stand in for the program.
struct AgyLauncher: Sendable {
    var locate: @Sendable () async -> URL?
    /// Runs a short command to completion.
    var run: @Sendable (_ arguments: [String]) async throws -> CommandResult
    /// Starts a long-running server and returns its standard streams.
    var connect: @Sendable (_ arguments: [String]) async throws -> any LineTransport

    static func installed(executablePath: String?) -> AgyLauncher {
        @Sendable func locate() async -> URL? {
            await ExecutableLocator.locate("agy", override: executablePath)
        }
        @Sendable func executable() async throws -> URL {
            guard let url = await locate() else { throw AgentError.notInstalled(.antigravity) }
            return url
        }
        return AgyLauncher(
            locate: locate,
            run: { arguments in
                let output = try await CommandRunner.run(executable(), arguments, timeout: .seconds(60))
                return CommandResult(
                    exitCode: output.exitCode, output: output.text, errorOutput: output.standardError
                )
            },
            connect: { arguments in
                let process = LineProcess(
                    executable: try await executable(),
                    arguments: arguments,
                    environment: await ShellEnvironment.shared.variables(),
                    // Sessions name their own directory; the server itself needs a neutral one.
                    directory: FileManager.default.temporaryDirectory
                )
                try process.start()
                return process
            }
        )
    }
}
