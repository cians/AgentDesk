import AgentCore
import Foundation
import ProcessKit

/// Starts one `claude` process; tests substitute a scripted transport.
typealias ClaudeTransportFactory = @Sendable (_ arguments: [String], _ directory: URL) async throws -> any LineTransport

enum ClaudeLaunch {
    private static let streaming = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
    ]

    /// For processes that only answer control requests and must leave no session behind.
    static let probeArguments = streaming + ["--no-session-persistence"]

    static func sessionArguments(id: String, isResuming: Bool, settings: TurnSettings) -> [String] {
        var arguments = streaming + [
            "--include-partial-messages",
            // Without it the text and thinking of sub-agents are missing.
            "--forward-subagent-text",
            // Tells when a message was taken up, see `ClaudeSession.handleResult`.
            "--replay-user-messages",
            "--permission-prompt-tool", "stdio",
            "--permission-mode", nativeMode(settings.permissionMode),
            // Only makes `bypassPermissions` selectable later.
            "--allow-dangerously-skip-permissions",
        ]
        if let model = settings.modelID { arguments += ["--model", model] }
        if let effort = settings.effort { arguments += ["--effort", effort.rawValue] }
        arguments += [isResuming ? "--resume" : "--session-id", id]
        return arguments
    }

    static func nativeMode(_ mode: PermissionMode) -> String {
        switch mode {
        case .plan: "plan"
        case .ask: "default"
        case .acceptEdits: "acceptEdits"
        case .auto: "auto"
        case .fullAccess: "bypassPermissions"
        }
    }

    static func environment() async -> [String: String] {
        var environment = await ShellEnvironment.shared.variables()
        environment["CLAUDE_CODE_ENTRYPOINT"] = "agentdesk"
        // Newer models get no to-do list unless asked for. Of the two kinds, `TodoWrite` repeats the
        // whole list with every change, so a resumed session never lacks the steps from before.
        environment["CLAUDE_CODE_ENABLE_TODO_TOOLS"] = "1"
        environment["CLAUDE_CODE_ENABLE_TASKS"] = "0"
        return environment
    }

    static func processFactory(executablePath: String?) -> ClaudeTransportFactory {
        { arguments, directory in
            guard let executable = await ExecutableLocator.locate("claude", override: executablePath) else {
                throw AgentError.notInstalled(.claude)
            }
            let process = LineProcess(
                executable: executable, arguments: arguments,
                environment: await environment(), directory: directory
            )
            do {
                try process.start()
            } catch {
                throw AgentError.requestFailed("无法启动 Claude Code：\(error.localizedDescription)")
            }
            return process
        }
    }
}
