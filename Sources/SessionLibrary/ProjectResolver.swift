import Foundation
import Synchronization

/// Decides which sidebar section a session belongs to, based on its working directory.
public struct ProjectResolver: Sendable {
    private let home: DirectoryPath
    private let workspacesRoot: DirectoryPath?
    private let fileSystem: any ProjectFileSystem
    private let cache = ResolutionCache()

    /// - Parameter workspacesRoot: Directory in which AgentDesk creates scratch workspaces for
    ///   sessions without a project.
    public init(homeDirectory: String = NSHomeDirectory(), workspacesRoot: String) {
        self.init(homeDirectory: homeDirectory, workspacesRoot: workspacesRoot, fileSystem: LocalFileSystem())
    }

    init(homeDirectory: String, workspacesRoot: String, fileSystem: any ProjectFileSystem) {
        home = DirectoryPath(homeDirectory) ?? DirectoryPath(components: [])
        self.workspacesRoot = DirectoryPath(workspacesRoot)
        self.fileSystem = fileSystem
    }

    /// Absolute path of the project that owns `directory`, or `nil` when the session has no project.
    ///
    /// Answers are cached for the lifetime of the resolver.
    public func projectPath(for directory: String?) -> String? {
        guard let directory, !directory.isEmpty else { return nil }
        if let known = cache.answer(for: directory) { return known }
        let project = DirectoryPath(directory).flatMap(resolve)
        return cache.record(project?.string, for: directory)
    }

    /// Whether the directory itself is the root of a Git checkout.
    func isRepository(_ path: String) -> Bool {
        guard let path = DirectoryPath(path), !needsPermission(path) else { return false }
        return fileSystem.gitEntry(in: path.string) != nil
    }

    /// Whether the directory is a checkout of `project`, or lies in one, rather than a part of it.
    func isWorktree(_ path: DirectoryPath, of project: DirectoryPath) -> Bool {
        path != project && (claudeWorktreeOwner(of: path) != nil || isRepository(path.string))
    }

    private func resolve(_ path: DirectoryPath) -> DirectoryPath? {
        if hasNoProject(path) { return nil }
        if let repository = claudeWorktreeOwner(of: path) { return resolve(repository) }
        if needsPermission(path) { return path }

        // Inside these the clients create disposable checkouts, so a directory without a
        // repository is a removed checkout and not a project of its own.
        let worktreeArea = [".codex", ".claude", ".t3"]
            .map { home.appending($0, "worktrees") }
            .first(where: path.isWithin)

        var candidate = path
        // Stops at the home directory: a repository there (dotfiles) would swallow everything.
        while candidate != worktreeArea, !home.isWithin(candidate) {
            if let entry = fileSystem.gitEntry(in: candidate.string) {
                guard case .file(let contents) = entry,
                      let main = mainRepository(gitFile: contents, checkout: candidate)
                else { return candidate }
                return hasNoProject(main) ? nil : main
            }
            candidate = candidate.parent
        }
        return worktreeArea == nil ? path : nil
    }

    /// The pure path rules for directories which only hold scratch or client data.
    private func hasNoProject(_ path: DirectoryPath) -> Bool {
        let documents = home.appending("Documents")
        if path.components.isEmpty || path == home || path == documents
            || path == home.appending("Desktop") || path == home.appending("Downloads") {
            return true
        }

        var scratch = [
            DirectoryPath(components: ["tmp"]),
            DirectoryPath(components: ["var", "folders"]),
            home.appending(".gemini"),
        ]
        scratch += ["Claude", "Codex", "ChatGPT"].map { home.appending("Library", "Application Support", $0) }
        if let workspacesRoot { scratch.append(workspacesRoot) }
        if scratch.contains(where: path.isWithin) { return true }

        for client in [".codex", ".claude"] {
            let data = home.appending(client)
            let worktrees = data.appending("worktrees")
            if path.isWithin(data), path == worktrees || !path.isWithin(worktrees) { return true }
        }

        // Codex Desktop creates `~/Documents/Codex/<date>/…` for chats without a folder.
        let codexChats = documents.appending("Codex")
        return path.isWithin(codexChats)
            && path.components.dropFirst(codexChats.components.count).first?
                .wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil
    }

    /// `<repo>` for `<repo>/.claude/worktrees/<name>/…`. Works for checkouts that are gone.
    private func claudeWorktreeOwner(of path: DirectoryPath) -> DirectoryPath? {
        let names = path.folded
        guard names.count > 2 else { return nil }
        for index in 0..<(names.count - 2) where names[index] == ".claude" && names[index + 1] == "worktrees" {
            let repository = DirectoryPath(components: Array(path.components[..<index]))
            // `~/.claude/worktrees` is Claude's own data, not a checkout of the home directory.
            if repository != home { return repository }
        }
        return nil
    }

    /// Looking below these folders makes macOS ask the user for access.
    private func needsPermission(_ path: DirectoryPath) -> Bool {
        let guarded = [
            home.appending("Desktop"),
            home.appending("Documents"),
            home.appending("Downloads"),
            home.appending("Library", "Mobile Documents"),
            home.appending("Library", "CloudStorage"),
            DirectoryPath(components: ["Volumes"]),
        ]
        return guarded.contains(where: path.isWithin)
    }

    /// A linked worktree has a `.git` file reading `gitdir: <main>/.git/worktrees/<name>`.
    /// Submodules also use such a file but are repositories of their own, so they yield `nil`.
    private func mainRepository(gitFile: String, checkout: DirectoryPath) -> DirectoryPath? {
        let prefix = "gitdir:"
        guard gitFile.hasPrefix(prefix) else { return nil }
        let target = gitFile.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        // Git can be configured to write the link relative to the checkout.
        let absolute = target.hasPrefix("/") ? target : "\(checkout.string)/\(target)"
        guard let gitDirectory = DirectoryPath(absolute) else { return nil }
        let names = gitDirectory.folded
        guard names.count >= 3, names[names.count - 3] == ".git", names[names.count - 2] == "worktrees" else {
            return nil
        }
        return DirectoryPath(components: Array(gitDirectory.components.dropLast(3)))
    }
}

/// An absolute path, normalised without touching the file system. Comparisons ignore case like the
/// default macOS volume format, while `string` keeps the original spelling.
struct DirectoryPath: Equatable {
    let components: [String]
    let folded: [String]

    init(components: [String]) {
        self.components = components
        folded = components.map { $0.lowercased() }
    }

    /// `nil` for relative paths.
    init?(_ path: String) {
        guard path.hasPrefix("/") else { return nil }
        var parts: [String] = []
        for part in path.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(String(part))
            }
        }
        // `/tmp` and `/var` are links into `/private`; clients record either spelling.
        if parts.count > 1, parts[0].lowercased() == "private", ["tmp", "var"].contains(parts[1].lowercased()) {
            parts.removeFirst()
        }
        self.init(components: parts)
    }

    var string: String { "/" + components.joined(separator: "/") }

    var parent: DirectoryPath { DirectoryPath(components: Array(components.dropLast())) }

    func appending(_ names: String...) -> DirectoryPath { DirectoryPath(components: components + names) }

    /// Whether this is `other` or lies below it.
    func isWithin(_ other: DirectoryPath) -> Bool { folded.starts(with: other.folded) }

    static func == (lhs: DirectoryPath, rhs: DirectoryPath) -> Bool { lhs.folded == rhs.folded }
}

private final class ResolutionCache: Sendable {
    private struct State {
        var answers: [String: String?] = [:]
        /// First spelling of each project, so that paths differing in case share one section.
        var spellings: [String: String] = [:]
    }

    private let state = Mutex(State())

    func answer(for directory: String) -> String?? {
        state.withLock { $0.answers[directory] }
    }

    func record(_ project: String?, for directory: String) -> String? {
        state.withLock { state in
            let spelled = project.map { path in
                let key = path.lowercased()
                let first = state.spellings[key] ?? path
                state.spellings[key] = first
                return first
            }
            state.answers.updateValue(spelled, forKey: directory)
            return spelled
        }
    }
}
