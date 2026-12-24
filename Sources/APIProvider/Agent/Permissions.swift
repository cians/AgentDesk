import AgentCore
import Foundation

/// What the user has allowed for the rest of the live session.
struct Grants: Sendable {
    enum Grant: Sendable, Equatable {
        case edits
        case command(String)

        var label: String {
            switch self {
            case .edits: "本会话内自动接受编辑"
            case .command: "本会话内不再询问此命令"
            }
        }
    }

    private var acceptsEdits = false
    private var commands: Set<String> = []

    mutating func add(_ grant: Grant) {
        switch grant {
        case .edits: acceptsEdits = true
        case .command(let command): commands.insert(command)
        }
    }

    func includes(_ grant: Grant) -> Bool {
        switch grant {
        case .edits: acceptsEdits
        case .command(let command): commands.contains(command)
        }
    }
}

enum Permission: Equatable {
    case allowed
    /// Allowed only because the command is on the read-only list.
    case allowedByList
    case ask(ApprovalRequest.Subject, grant: Grants.Grant?)

    init(_ invocation: ToolInvocation, mode: PermissionMode, grants: Grants) {
        guard mode != .fullAccess else {
            self = .allowed
            return
        }
        let directory = invocation.directory
        switch invocation.action {
        case .read(let path, _, _), .list(let path), .search(_, let path, _):
            self = PathResolver.contains(directory, path)
                ? .allowed
                : .ask(.tool(name: invocation.tool.rawValue, input: invocation.input.prettyText), grant: nil)
        case .change(let pending):
            // Git runs programs named in its own directory, so writing there is as strong as a command.
            let isOrdinary = PathResolver.contains(directory, pending.path)
                && !pending.path.dropFirst(directory.count).split(separator: "/")
                    .contains { $0.lowercased() == ".git" }
            if isOrdinary, mode == .acceptEdits || mode == .auto || grants.includes(.edits) {
                self = .allowed
            } else {
                // The session grant only covers ordinary edits, so it is only offered for one.
                self = .ask(.fileChanges([pending.change]), grant: isOrdinary ? .edits : nil)
            }
        case .command(let command, _):
            if grants.includes(.command(command)) {
                self = .allowed
            } else if mode == .auto, CommandAllowList.permits(command, in: directory) {
                self = .allowedByList
            } else {
                self = .ask(.command(command, directory: directory), grant: .command(command))
            }
        }
    }
}
