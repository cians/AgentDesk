import Foundation

/// Decides which sidebar section a session belongs to, based on its working directory.
public struct ProjectResolver: Sendable {
    /// - Parameter workspacesRoot: Directory in which AgentDesk creates scratch workspaces for
    ///   sessions without a project.
    public init(homeDirectory: String = NSHomeDirectory(), workspacesRoot: String) {}

    /// Absolute path of the project that owns `directory`, or `nil` when the session has no project.
    public func projectPath(for directory: String?) -> String? { directory }
}
