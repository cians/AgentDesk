import AgentCore
import Foundation

/// The built-in tools.
enum ToolName: String, CaseIterable, Sendable {
    case readFile = "read_file"
    case listDirectory = "list_directory"
    case searchFiles = "search_files"
    case writeFile = "write_file"
    case editFile = "edit_file"
    case runCommand = "run_command"

    var isReadOnly: Bool {
        switch self {
        case .readFile, .listDirectory, .searchFiles: true
        case .writeFile, .editFile, .runCommand: false
        }
    }

    /// Plan mode only looks, so it is not even told about the other tools.
    static func offered(in mode: PermissionMode) -> [ToolName] {
        mode == .plan ? allCases.filter(\.isReadOnly) : allCases
    }

    var definition: ToolDefinition {
        switch self {
        case .readFile:
            tool(
                "Read a text file. Returns numbered lines, at most 2000 lines or 100 KB per call.",
                [
                    "path": text("File path, absolute or relative to the working directory."),
                    "offset": integer("First line to read, starting at 1."),
                    "limit": integer("Number of lines to read."),
                ],
                required: ["path"]
            )
        case .listDirectory:
            tool(
                "List the entries of a directory. Directories end with /, symbolic links with @.",
                ["path": text("Directory path. Defaults to the working directory.")],
                required: []
            )
        case .searchFiles:
            tool(
                "Search file contents with a regular expression. Returns up to 200 matches as path:line: text. "
                    + "Skips .git, node_modules, .build, binary files and symbolic links.",
                [
                    "pattern": text("Regular expression."),
                    "path": text("File or directory to search. Defaults to the working directory."),
                    "glob": text("Only search files matching this pattern, e.g. *.swift or src/**/*.ts."),
                ],
                required: ["pattern"]
            )
        case .writeFile:
            tool(
                "Create a file or replace its whole content. Missing parent directories are created.",
                ["path": text("File path."), "content": text("The complete new content.")],
                required: ["path", "content"]
            )
        case .editFile:
            tool(
                "Replace exact text in a file. old_string must match exactly and occur only once, "
                    + "unless replace_all is true.",
                [
                    "path": text("File path."),
                    "old_string": text("Text to replace, including indentation."),
                    "new_string": text("Replacement text."),
                    "replace_all": ["type": "boolean", "description": "Replace every occurrence."],
                ],
                required: ["path", "old_string", "new_string"]
            )
        case .runCommand:
            tool(
                "Run a zsh command in the working directory and return its combined output. "
                    + "Each call starts a new shell. Standard input is empty.",
                [
                    "command": text("The command line."),
                    "timeout": integer("Seconds before the command is stopped. Default 120, at most 600."),
                ],
                required: ["command"]
            )
        }
    }

    private func tool(_ description: String, _ properties: [String: JSON], required: [String]) -> ToolDefinition {
        ToolDefinition(
            name: rawValue,
            description: description,
            parameters: ["type": "object", "properties": properties, "required": required]
        )
    }

    private func text(_ description: String) -> JSON { ["type": "string", "description": description] }
    private func integer(_ description: String) -> JSON { ["type": "integer", "description": description] }
}
