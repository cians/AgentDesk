import AgentCore
import Foundation

enum SystemPrompt {
    static func make(directory: String, date: Date, mode: PermissionMode, tools: [ToolName]) -> String {
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let available = tools.isEmpty
            ? "You have no tools: you cannot read files or run commands."
            : "Tools: \(tools.map(\.rawValue).joined(separator: ", ")). "
                + "Relative paths resolve against the working directory. Read a file before you change it."
        return """
            You are a coding assistant working in AgentDesk, an app on the user's Mac.
            Working directory: \(directory)
            Date: \(day)
            Platform: macOS
            \(available)
            Permission mode: \(describe(mode))
            Reply in the language the user writes in.
            """
    }

    private static func describe(_ mode: PermissionMode) -> String {
        switch mode {
        case .plan: "plan. You can only read. Investigate and propose a plan; do not claim to have changed anything."
        case .ask: "ask. The user approves every file change and command."
        case .acceptEdits: "accept edits. Changes inside the working directory are automatic; commands need approval."
        case .auto: "auto. Changes inside the working directory and simple read-only commands are automatic."
        case .fullAccess: "full access. Nothing needs approval, so be careful with destructive actions."
        }
    }
}
