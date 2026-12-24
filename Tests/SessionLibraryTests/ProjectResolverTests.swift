import Foundation
import Testing
@testable import SessionLibrary

private struct Case: Sendable, CustomTestStringConvertible {
    let directory: String?
    let project: String?

    init(_ directory: String?, _ project: String?) {
        self.directory = directory
        self.project = project
    }

    var testDescription: String { "\(directory ?? "nil") → \(project ?? "no project")" }
}

private let home = testHome

private func link(_ repository: String, _ name: String) -> GitEntry {
    .file("gitdir: \(repository)/.git/worktrees/\(name)\n")
}

@Suite struct ProjectResolverTests {
    @Test(arguments: [
        Case(nil, nil),
        Case("", nil),
        Case("relative/path", nil),
        Case("/", nil),
        Case(home, nil),
        Case("\(home)/", nil),
        Case("/users/TESTER", nil),
        Case("\(home)/Desktop", nil),
        Case("\(home)/Documents/", nil),
        Case("\(home)/downloads", nil),
        Case("\(home)/Desktop/site", "\(home)/Desktop/site"),
        Case("\(home)/Downloads/a/b", "\(home)/Downloads/a/b"),
        Case(testWorkspaces, nil),
        Case("\(testWorkspaces)/1234/sub", nil),
        Case("\(home)/Documents/Codex/2026-01-31", nil),
        Case("\(home)/Documents/Codex/2026-01-31/chat/sub", nil),
        Case("\(home)/Documents/Codex/notes", "\(home)/Documents/Codex/notes"),
        Case("\(home)/Library/Application Support/Claude/scratch-workspaces/x", nil),
        Case("\(home)/Library/Application Support/Codex/x", nil),
        Case("\(home)/Library/Application Support/ChatGPT/x/y", nil),
        Case("\(home)/Library/Application Support/Other/x", "\(home)/Library/Application Support/Other/x"),
        Case("\(home)/.gemini/antigravity/scratch", nil),
        Case("\(home)/.codex", nil),
        Case("\(home)/.codex/memories", nil),
        Case("\(home)/.codex/worktrees", nil),
        Case("\(home)/.claude/projects/x", nil),
        Case("\(home)/.claude/worktrees", nil),
        Case("\(home)/.t3/worktrees", nil),
        Case("\(home)/.codexical/app", "\(home)/.codexical/app"),
        Case("/tmp", nil),
        Case("/tmp/eval-1", nil),
        Case("/private/tmp/eval-1", nil),
        Case("/var/folders/ab/cd/T/x", nil),
        Case("/private/var/folders/ab/cd/T/x", nil),
        Case("/tmp/repo/.claude/worktrees/w", nil),
        Case("\(home)/code/../../tester", nil),
    ])
    private func pathsWithoutProject(_ example: Case) {
        #expect(makeResolver().projectPath(for: example.directory) == example.project)
    }

    @Test(arguments: [
        Case("\(home)/code/plain", "\(home)/code/plain"),
        Case("\(home)/code/plain///", "\(home)/code/plain"),
        Case("\(home)/code/./x/../plain", "\(home)/code/plain"),
        Case("/private/etc/x", "/private/etc/x"),
        Case("/opt/repo/src/deep", "/opt/repo"),
        // Repositories
        Case("\(home)/code/repo", "\(home)/code/repo"),
        Case("\(home)/code/repo/Sources/App", "\(home)/code/repo"),
        Case("\(home)/code/repo/.git/hooks", "\(home)/code/repo"),
        Case("\(home)/code/repo/vendor/inner/src", "\(home)/code/repo/vendor/inner"),
        Case("\(home)/code/repo/removed/long/ago", "\(home)/code/repo"),
        Case("\(home)/code/gone/sub", "\(home)/code/gone/sub"),
        Case("\(home)/code/submodule/src", "\(home)/code/submodule"),
        // Claude Code worktrees, by path alone
        Case("\(home)/code/repo/.claude/worktrees/fix", "\(home)/code/repo"),
        Case("\(home)/code/repo/.claude/worktrees/fix/Sources", "\(home)/code/repo"),
        Case("\(home)/code/deleted/.claude/worktrees/fix", "\(home)/code/deleted"),
        Case("\(home)/code/repo/.claude/worktrees", "\(home)/code/repo"),
        Case("\(home)/code/external/.claude/worktrees/agent", "\(home)/code/repo"),
        // Linked worktrees
        Case("\(home)/code/external", "\(home)/code/repo"),
        Case("\(home)/code/external/Sources", "\(home)/code/repo"),
        Case("\(home)/code/relative", "\(home)/code/repo"),
        Case("\(home)/.codex/worktrees/1a2b/repo", "\(home)/code/repo"),
        Case("\(home)/.codex/worktrees/1a2b/repo/Sources", "\(home)/code/repo"),
        Case("\(home)/.t3/worktrees/repo/branch", "\(home)/code/repo"),
        Case("\(home)/.claude/worktrees/w", "\(home)/code/repo"),
        Case("\(home)/.codex/worktrees/dead/repo", nil),
        Case("\(home)/.codex/worktrees/dead/repo/Sources", nil),
        Case("\(home)/.t3/worktrees/repo/removed", nil),
        Case("\(home)/.t3/worktrees/repo", nil),
        Case("\(home)/.claude/worktrees/removed", nil),
        Case("\(home)/.t3/worktrees/repo/removed/.claude/worktrees/agent", nil),
        Case("\(home)/code/scratch-link", nil),
    ])
    private func repositoriesAndWorktrees(_ example: Case) {
        let repository = "\(home)/code/repo"
        let fileSystem = FakeFileSystem([
            "/opt/repo": .directory,
            repository: .directory,
            "\(repository)/vendor/inner": .directory,
            "\(home)/code/submodule": .file("gitdir: ../repo/.git/modules/submodule\n"),
            "\(home)/code/external": link(repository, "external"),
            "\(home)/code/relative": .file("gitdir: ../repo/.git/worktrees/relative"),
            "\(home)/.codex/worktrees/1a2b/repo": link(repository, "repo"),
            "\(home)/.t3/worktrees/repo/branch": link(repository, "branch"),
            "\(home)/.claude/worktrees/w": link(repository, "w"),
            "\(home)/code/scratch-link": link("/private/tmp/throwaway", "scratch-link"),
        ])
        #expect(makeResolver(fileSystem).projectPath(for: example.directory) == example.project)
    }

    /// A dotfiles repository in the home directory must not swallow every session.
    @Test(arguments: ["\(home)/code/plain", "/Users/other/x"])
    func homeAndAboveAreNeverRepositories(directory: String) {
        let fileSystem = FakeFileSystem([home: .directory, "/Users": .directory, "/": .directory])
        #expect(makeResolver(fileSystem).projectPath(for: directory) == directory)
        #expect(!fileSystem.queried.contains { [home, "/Users", "/"].contains($0) })
    }

    @Test(arguments: [
        "\(home)/Desktop/repo/src",
        "\(home)/Documents/repo/src",
        "\(home)/documents/repo",
        "\(home)/Downloads/repo",
        "\(home)/Library/Mobile Documents/iCloud~x/repo",
        "\(home)/Library/Mobile Documents",
        "/Volumes/disk/repo/src",
    ])
    func protectedFoldersAreNeverRead(directory: String) {
        let fileSystem = FakeFileSystem([directory: .directory])
        #expect(makeResolver(fileSystem).projectPath(for: directory) == directory)
        #expect(fileSystem.queried.isEmpty)
    }

    @Test func claudeWorktreesInProtectedFoldersMapWithoutReading() {
        let fileSystem = FakeFileSystem()
        let resolver = makeResolver(fileSystem)
        let project = resolver.projectPath(for: "\(home)/Documents/repo/.claude/worktrees/w/src")
        #expect(project == "\(home)/Documents/repo")
        #expect(fileSystem.queried.isEmpty)
    }

    @Test func followingAWorktreeLinkDoesNotReadTheProtectedRepository() {
        let fileSystem = FakeFileSystem([
            "\(home)/.codex/worktrees/1/repo": link("\(home)/Documents/repo", "repo")
        ])
        let project = makeResolver(fileSystem).projectPath(for: "\(home)/.codex/worktrees/1/repo")
        #expect(project == "\(home)/Documents/repo")
        #expect(fileSystem.queried == ["\(home)/.codex/worktrees/1/repo"])
    }

    @Test func pathsDifferingInCaseShareTheSpellingSeenFirst() {
        let resolver = makeResolver()
        #expect(resolver.projectPath(for: "\(home)/Code/App") == "\(home)/Code/App")
        #expect(resolver.projectPath(for: "\(home)/code/app") == "\(home)/Code/App")
        #expect(resolver.projectPath(for: "\(home)/CODE/APP/") == "\(home)/Code/App")
    }

    @Test func answersAreCached() {
        let fileSystem = FakeFileSystem(["\(home)/code/repo": .directory])
        let resolver = makeResolver(fileSystem)
        func resolveBoth() {
            #expect(resolver.projectPath(for: "\(home)/code/repo/src") == "\(home)/code/repo")
            #expect(resolver.projectPath(for: "\(home)/.codex/worktrees/1/gone") == nil)
        }
        resolveBoth()
        let firstRound = fileSystem.queried
        resolveBoth()
        #expect(!firstRound.isEmpty)
        #expect(fileSystem.queried == firstRound)
    }

    @Test func homeBelowALinkedPrivateDirectoryIsRecognised() {
        let resolver = ProjectResolver(
            homeDirectory: "/private/var/home", workspacesRoot: "/var/home/w", fileSystem: FakeFileSystem())
        #expect(resolver.projectPath(for: "/var/home") == nil)
        #expect(resolver.projectPath(for: "/private/var/home/w/1") == nil)
    }

    @Test func localFileSystemTellsRepositoriesFromLinks() throws {
        let root = try TemporaryDirectory()
        let manager = FileManager.default
        let repository = root.url.appending(path: "repository")
        let checkout = root.url.appending(path: "checkout")
        try manager.createDirectory(at: repository.appending(path: ".git"), withIntermediateDirectories: true)
        try manager.createDirectory(at: checkout, withIntermediateDirectories: true)
        try Data("gitdir: /x/.git/worktrees/checkout\n".utf8).write(to: checkout.appending(path: ".git"))

        let fileSystem = LocalFileSystem()
        #expect(fileSystem.gitEntry(in: repository.path) == .directory)
        #expect(fileSystem.gitEntry(in: checkout.path) == .file("gitdir: /x/.git/worktrees/checkout\n"))
        #expect(fileSystem.gitEntry(in: root.url.path) == nil)
        #expect(fileSystem.gitEntry(in: root.url.appending(path: "missing").path) == nil)
    }
}
