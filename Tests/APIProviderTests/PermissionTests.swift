import AgentCore
import Foundation
import Testing
@testable import APIProvider

struct PermissionTests {
    /// Runs one scripted call and reports what was asked and how it ended. Approvals are denied.
    private func attempt(
        _ name: String, _ arguments: JSON, mode: PermissionMode, prepare: (Harness) throws -> Void = { _ in }
    ) async throws -> (request: ApprovalRequest?, call: ToolCall?, harness: Harness) {
        let harness = try Harness()
        try await harness.addEndpoint()
        try harness.write("inside.txt", "inside\n")
        try prepare(harness)
        harness.service.enqueue(Chat.calls([ScriptedCall(name, arguments)]), Chat.text("ok"))
        let run = try await harness.start(mode)
        try await run.send()
        var request: ApprovalRequest?
        let outcome = await run.events.first {
            switch $0 {
            case .approvalRequested, .turnFinished: true
            default: false
            }
        }
        if case .approvalRequested(let asked) = outcome {
            request = asked
            await run.session.respond(to: asked.id, with: .deny(feedback: nil))
        }
        #expect(await run.events.turnResult()?.status == .completed)
        return (request, await run.tools.first, harness)
    }

    private static let edit: JSON = ["path": "inside.txt", "old_string": "inside", "new_string": "changed"]

    @Test(arguments: PermissionMode.allCases)
    func edits(mode: PermissionMode) async throws {
        let (request, call, harness) = try await attempt("edit_file", Self.edit, mode: mode)
        switch mode {
        case .plan:
            #expect(request == nil)
            #expect(call?.status == .failed)
            #expect(call?.output?.contains("not available") == true)
            #expect(harness.read("inside.txt") == "inside\n")
        case .ask:
            guard case .fileChanges(let changes) = request?.subject else {
                Issue.record("expected a file change approval")
                return
            }
            #expect(changes.first?.additions == 1 && changes.first?.deletions == 1)
            #expect(request?.sessionGrantLabel == "本会话内自动接受编辑")
            #expect(call?.status == .declined)
            #expect(harness.read("inside.txt") == "inside\n")
        case .acceptEdits, .auto, .fullAccess:
            #expect(request == nil)
            #expect(call?.status == .completed)
            #expect(call?.fileChanges.first?.diff.contains("+changed") == true)
            #expect(harness.read("inside.txt") == "changed\n")
        }
    }

    @Test(arguments: PermissionMode.allCases)
    func editsOutsideTheWorkingDirectory(mode: PermissionMode) async throws {
        let (request, call, harness) = try await attempt(
            "write_file", ["path": "../outside.txt", "content": "x"], mode: mode
        )
        let exists = FileManager.default.fileExists(
            atPath: harness.root.appending(path: "outside.txt").path(percentEncoded: false)
        )
        #expect(exists == (mode == .fullAccess))
        #expect((request != nil) == (mode == .ask || mode == .acceptEdits || mode == .auto))
        // A grant for edits would not cover this, so none is offered.
        #expect(request?.sessionGrantLabel == nil)
        #expect(call?.status == (mode == .fullAccess ? .completed : mode == .plan ? .failed : .declined))
    }

    @Test(arguments: PermissionMode.allCases)
    func commands(mode: PermissionMode) async throws {
        let (request, call, harness) = try await attempt("run_command", ["command": "touch made"], mode: mode)
        #expect(FileManager.default.fileExists(atPath: harness.url("made").path(percentEncoded: false))
            == (mode == .fullAccess))
        if mode == .ask || mode == .acceptEdits || mode == .auto {
            guard case .command(let command, let directory) = request?.subject else {
                Issue.record("expected a command approval")
                return
            }
            #expect(command == "touch made")
            #expect(directory?.hasSuffix("/work") == true)
            #expect(request?.sessionGrantLabel == "本会话内不再询问此命令")
        } else {
            #expect(request == nil)
        }
        #expect(call?.kind == (mode == .plan ? .other : .command))
    }

    @Test(arguments: PermissionMode.allCases)
    func readsOutsideTheWorkingDirectory(mode: PermissionMode) async throws {
        let (request, call, _) = try await attempt("read_file", ["path": "../secret"], mode: mode) {
            try Data("secret".utf8).write(to: $0.root.appending(path: "secret"))
        }
        if mode == .fullAccess {
            #expect(request == nil)
            #expect(call?.output == "1\tsecret\n")
        } else {
            guard case .tool(let name, let input) = request?.subject else {
                Issue.record("expected a tool approval")
                return
            }
            #expect(name == "read_file")
            #expect(input.contains("../secret"))
            #expect(call?.status == .declined)
            #expect(call?.output?.contains("secret\n") != true)
        }
    }

    @Test func autoModeRunsReadOnlyCommands() async throws {
        let (request, call, _) = try await attempt("run_command", ["command": "cat inside.txt"], mode: .auto)
        #expect(request == nil)
        #expect(call?.output == "inside\n")
        #expect(call?.exitCode == 0)
    }

    @Test(arguments: ["read_file", "search_files", "list_directory"])
    func symbolicLinksDoNotEscape(tool: String) async throws {
        let (request, _, _) = try await attempt(
            tool, ["path": "link", "pattern": "secret"], mode: .acceptEdits
        ) { harness in
            try FileManager.default.createDirectory(
                at: harness.root.appending(path: "elsewhere"), withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(
                at: harness.url("link"), withDestinationURL: harness.root.appending(path: "elsewhere")
            )
        }
        #expect(request != nil)
    }

    @Test func writingThroughADanglingLinkNeedsApproval() async throws {
        let (request, _, harness) = try await attempt(
            "write_file", ["path": "dangling", "content": "x"], mode: .acceptEdits
        ) {
            try FileManager.default.createSymbolicLink(
                atPath: $0.url("dangling").path(percentEncoded: false), withDestinationPath: "../created-outside"
            )
        }
        #expect(request != nil)
        #expect(!FileManager.default.fileExists(
            atPath: harness.root.appending(path: "created-outside").path(percentEncoded: false)
        ))
    }

    @Test func writingInTheGitDirectoryNeedsApproval() async throws {
        let (request, _, _) = try await attempt(
            "write_file", ["path": ".git/config", "content": "x"], mode: .acceptEdits
        )
        #expect(request != nil)
        #expect(request?.sessionGrantLabel == nil)
    }

    @Test func failedEditsOutsideRevealNothing() async throws {
        let (request, call, _) = try await attempt(
            "edit_file", ["path": "../secret", "old_string": "guess", "new_string": "x"], mode: .ask
        ) {
            try Data("guess guess".utf8).write(to: $0.root.appending(path: "secret"))
        }
        #expect(request == nil)
        #expect(call?.status == .failed)
        #expect(call?.output?.contains("occurs") == false)
    }

    @Test func resolvesPathsLikeTheKernel() throws {
        let harness = try Harness()
        let base = try PathResolver.resolve(harness.path, relativeTo: "/")
        try FileManager.default.createDirectory(
            at: harness.root.appending(path: "other/deep"), withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: harness.url("jump"), withDestinationURL: harness.root.appending(path: "other/deep")
        )
        // `..` applies to the link's target, not to the directory holding the link.
        let resolved = try PathResolver.resolve("jump/../file", relativeTo: base)
        #expect(resolved.hasSuffix("/other/file"))
        #expect(!PathResolver.contains(base, resolved))
        #expect(try PathResolver.resolve("a/../../x", relativeTo: base) == (base as NSString)
            .deletingLastPathComponent + "/x")
        #expect(!PathResolver.contains(base, base + "-sibling/x"))
        try FileManager.default.createSymbolicLink(
            atPath: harness.url("loop").path(percentEncoded: false), withDestinationPath: "loop"
        )
        #expect(throws: ToolFailure.self) { try PathResolver.resolve("loop", relativeTo: base) }
    }

    @Test(arguments: [
        "ls", "ls -la src", "cat a.txt b.txt", "rg -n 'foo|bar' src", "grep -rn \"a b\" .", "git status",
        "git diff HEAD~2..HEAD -- src", "git log --oneline -n 5", "git show HEAD^", "pwd", "wc -l a.txt",
        "head -n 3 a.txt", "tail -5 a.txt",
    ])
    func allowsReadOnlyCommands(command: String) throws {
        let harness = try Harness()
        let directory = try PathResolver.resolve(harness.path, relativeTo: "/")
        #expect(CommandAllowList.permits(command, in: directory))
    }

    @Test(arguments: [
        "rm a", "ls; rm a", "ls && rm a", "ls | sh", "cat a > b", "cat < a", "cat $(echo a)", "cat `echo a`",
        "cat \"$HOME/.ssh/id\"", "ls\nrm a", "ls &", "cat /etc/passwd", "cat ../x", "cat ~/x", "cat *",
        "cat {..,.}/x", "cat =ls", "grep -f/etc/passwd x", "rg --pre=sh x", "rg --pre sh x", "rg -z x",
        "rg -L x", "git push", "git -c core.pager=sh log", "git diff --output=x", "git diff --ou=x",
        "git diff --ext-diff", "git diff --no-index /etc/passwd a", "git branch -D main", "/bin/ls",
        "FOO=1 ls", "ls -L", "find . -delete", "cat 'unterminated",
    ])
    func refusesEverythingElse(command: String) throws {
        let harness = try Harness()
        let directory = try PathResolver.resolve(harness.path, relativeTo: "/")
        #expect(!CommandAllowList.permits(command, in: directory))
    }

    @Test func denialReachesTheModelWithFeedback() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(
            Chat.calls([ScriptedCall("run_command", ["command": "touch made"])]), Chat.text("understood")
        )
        let run = try await harness.start(.ask)
        try await run.send()
        let request = try #require(await run.approval())
        #expect(await run.tools.first?.status == .awaitingApproval)
        await run.session.respond(to: request.id, with: .deny(feedback: "use make instead"))
        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await run.tools.first?.status == .declined)
        #expect(await run.tools.first?.output == "use make instead")
        let result = try #require(chatToolResults(harness.service.bodies[1]).first)
        #expect(result.contains("declined") && result.contains("use make instead"))
        #expect(await run.events.events.contains(.approvalResolved(id: request.id)))
    }

    @Test func sessionGrantsLastForTheSession() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        try harness.write("a.txt", "1\n")
        func edit(_ from: String, _ to: String) -> Reply {
            Chat.calls([ScriptedCall("edit_file", ["path": "a.txt", "old_string": from, "new_string": to])])
        }
        let command = Chat.calls([ScriptedCall("run_command", ["command": "echo hi"])])
        harness.service.enqueue(edit("1", "2"), command, edit("2", "3"), command, Chat.text("done"))
        let run = try await harness.start(.ask)
        try await run.send()
        let first = try #require(await run.approval())
        await run.session.respond(to: first.id, with: .allowForSession)
        let second = await run.events.first {
            if case .approvalRequested(let request) = $0 { request.id != first.id } else { false }
        }
        guard case .approvalRequested(let asked) = second else {
            Issue.record("the command should have asked")
            return
        }
        await run.session.respond(to: asked.id, with: .allowForSession)
        #expect(await run.events.turnResult()?.status == .completed)
        #expect(await run.approvalCount == 2)
        #expect(harness.read("a.txt") == "3\n")
    }
}
