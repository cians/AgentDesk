import AgentCore
import Foundation

struct ToolOutcome: Sendable {
    var output: String
    var exitCode: Int32?
    var isError = false
}

/// One tool call with its arguments checked, paths resolved and changes computed, ready to be
/// judged by the permission rules and then executed.
struct ToolInvocation: Sendable {
    enum Action: Sendable {
        case read(path: String, offset: Int?, limit: Int?)
        case list(path: String)
        case search(pattern: String, path: String, glob: String?)
        case change(FileTools.PendingChange)
        case command(String, timeout: Duration)
    }

    static let defaultTimeout = 120
    static let longestTimeout = 600

    let tool: ToolName
    let action: Action
    let input: JSON
    /// The resolved working directory.
    let directory: String

    /// - Parameter mayReadAnywhere: Whether files outside `directory` may be read without approval.
    init(_ tool: ToolName, request: ToolRequest, directory: String, mayReadAnywhere: Bool = false) throws {
        guard let input = request.input else {
            throw ToolFailure("The arguments are not a valid JSON object.")
        }
        func required(_ key: String) throws -> String {
            guard let value = input[key].string else { throw ToolFailure("Missing string argument: \(key)") }
            return value
        }
        func resolved(_ path: String) throws -> String {
            guard !path.isEmpty else { throw ToolFailure("The path is empty.") }
            return try PathResolver.resolve(path, relativeTo: directory)
        }
        /// Preparing an edit reads the file. Outside the working directory the reason for a failure
        /// would tell the model about its content before the user approved anything.
        func edit(_ path: String) throws -> FileTools.PendingChange {
            let old = try required("old_string")
            let new = try required("new_string")
            do {
                return try FileTools.edit(path, old: old, new: new, replaceAll: input["replace_all"].bool ?? false)
            } catch is ToolFailure where !mayReadAnywhere && !PathResolver.contains(directory, path) {
                throw ToolFailure("The edit cannot be applied. Read the file first and copy old_string exactly.")
            }
        }
        /// Some models write numbers as strings.
        func number(_ key: String) -> Int? { input[key].int ?? input[key].string.flatMap { Int($0) } }

        self.tool = tool
        self.input = input
        self.directory = directory
        action = switch tool {
        case .readFile:
            .read(path: try resolved(try required("path")), offset: number("offset"), limit: number("limit"))
        case .listDirectory:
            .list(path: try resolved(input["path"].string ?? "."))
        case .searchFiles:
            .search(
                pattern: try required("pattern"), path: try resolved(input["path"].string ?? "."),
                glob: input["glob"].string.flatMap { $0.isEmpty ? nil : $0 }
            )
        case .writeFile:
            .change(try FileTools.write(try resolved(try required("path")), content: try required("content")))
        case .editFile:
            .change(try edit(try resolved(try required("path"))))
        case .runCommand:
            .command(
                try required("command"),
                timeout: .seconds(min(Self.longestTimeout, max(1, number("timeout") ?? Self.defaultTimeout)))
            )
        }
    }

    /// The transcript entry for this call.
    var transcriptCall: ToolCall {
        switch action {
        case .read(let path, _, _):
            return ToolCall(kind: .read, name: tool.rawValue, title: display(path))
        case .list(let path):
            return ToolCall(kind: .read, name: tool.rawValue, title: display(path))
        case .search(let pattern, let path, _):
            return ToolCall(
                kind: .search, name: tool.rawValue,
                title: path == directory ? pattern : "\(pattern) · \(display(path))", input: input.prettyText
            )
        case .change(let pending):
            return ToolCall(
                kind: .edit, name: tool.rawValue, title: display(pending.path), fileChanges: [pending.change]
            )
        case .command(let command, _):
            let lines = command.split(whereSeparator: \.isNewline)
            return ToolCall(
                kind: .command, name: tool.rawValue, title: String(lines.first ?? ""),
                input: lines.count > 1 ? command : nil
            )
        }
    }

    /// - Parameter environment: Variables for `run_command`.
    @concurrent
    func execute(environment: [String: String]) async -> ToolOutcome {
        do {
            switch action {
            case .read(let path, let offset, let limit):
                return ToolOutcome(output: try FileTools.read(path, offset: offset, limit: limit))
            case .list(let path):
                return ToolOutcome(output: try FileTools.list(path))
            case .search(let pattern, let path, let glob):
                return ToolOutcome(output: try SearchTool.search(pattern, in: path, glob: glob, display: display))
            case .change(let pending):
                try pending.apply()
                let verb = pending.original == nil ? "Created" : "Updated"
                return ToolOutcome(output: "\(verb) \(display(pending.path)) "
                    + "(+\(pending.change.additions) -\(pending.change.deletions) lines).")
            case .command(let command, let timeout):
                let result = try await ShellCommand.run(
                    command, directory: directory, environment: environment, timeout: timeout
                )
                var output = result.output
                if result.timedOut {
                    output += "\n(The command was stopped after \(timeout.components.seconds) seconds.)"
                }
                return ToolOutcome(
                    output: output, exitCode: result.exitCode, isError: result.exitCode != 0 || result.timedOut
                )
            }
        } catch is CancellationError {
            return ToolOutcome(output: "", isError: true)
        } catch let failure as ToolFailure {
            return ToolOutcome(output: failure.message, isError: true)
        } catch {
            return ToolOutcome(output: error.localizedDescription, isError: true)
        }
    }

    private func display(_ path: String) -> String { PathResolver.display(path, in: directory) }
}
