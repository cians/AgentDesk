import AgentCore
import Foundation
import Testing
@testable import APIProvider

struct ToolTests {
    private func run(_ tool: ToolName, _ arguments: JSON, in harness: Harness) async throws -> ToolOutcome {
        let request = ToolRequest(id: "1", name: tool.rawValue, arguments: arguments.text)
        let invocation = try ToolInvocation(
            tool, request: request, directory: try PathResolver.resolve(harness.path, relativeTo: "/")
        )
        return await invocation.execute(environment: ["PATH": "/usr/bin:/bin"])
    }

    @Test func readsPagesAndRefusesBinaries() async throws {
        let harness = try Harness()
        try harness.write("lines.txt", (1...3_000).map { "line \($0)" }.joined(separator: "\r\n"))
        let page = try await run(.readFile, ["path": "lines.txt", "offset": 2, "limit": 2], in: harness)
        #expect(page.output == "2\tline 2\n3\tline 3\n(more lines follow; continue with offset 4)\n")
        let whole = try await run(.readFile, ["path": "lines.txt"], in: harness)
        #expect(whole.output.hasSuffix("(more lines follow; continue with offset 2001)\n"))
        try harness.write("long.txt", String(repeating: String(repeating: "x", count: 999) + "\n", count: 500))
        let long = try await run(.readFile, ["path": "long.txt"], in: harness)
        #expect(long.output.utf8.count < 102_000)

        try Data([0x89, 0x00, 0x01]).write(to: harness.url("blob"))
        let blob = try await run(.readFile, ["path": "blob"], in: harness)
        #expect(blob.isError && blob.output.contains("binary"))
        #expect(try await run(.readFile, ["path": "/dev/null"], in: harness).isError)
    }

    @Test func listsDirectories() async throws {
        let harness = try Harness()
        try harness.write("sub/a", "")
        try harness.write(".hidden", "")
        #expect(try await run(.listDirectory, [:], in: harness).output == ".hidden\nsub/")
    }

    @Test func searchesWithGlobsAndSkipsGeneratedDirectories() async throws {
        let harness = try Harness()
        try harness.write("src/a.swift", "let needle = 1\n")
        try harness.write("src/deep/b.swift", "// needle\n")
        try harness.write("top.swift", "needle()\n")
        try harness.write("notes.md", "needle\n")
        for skipped in [".git/x", "node_modules/x", ".build/x"] { try harness.write(skipped, "needle\n") }
        let outside = harness.root.appending(path: "outside.swift")
        try Data("needle secret\n".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: harness.url("link.swift"), withDestinationURL: outside)

        let all = try await run(.searchFiles, ["pattern": "nee+dle"], in: harness)
        #expect(all.output.split(separator: "\n").count == 4)
        #expect(!all.output.contains("secret"))
        let swift = try await run(.searchFiles, ["pattern": "needle", "glob": "*.swift"], in: harness)
        #expect(swift.output.split(separator: "\n").map { $0.split(separator: ":")[0] }
            == ["src/a.swift", "src/deep/b.swift", "top.swift"])
        let nested = try await run(.searchFiles, ["pattern": "needle", "glob": "src/**/*.{swift,md}"], in: harness)
        #expect(nested.output.split(separator: "\n").count == 2)
        #expect(try await run(.searchFiles, ["pattern": "("], in: harness).isError)

        try harness.write("many.txt", String(repeating: "needle\n", count: 300))
        let many = try await run(.searchFiles, ["pattern": "needle", "path": "many.txt"], in: harness)
        #expect(many.output.split(separator: "\n").count == 201)
    }

    @Test func editsOnlyUniqueTextUnlessAskedTo() async throws {
        let harness = try Harness()
        try harness.write("a.txt", "x\nx\n")
        await #expect(throws: ToolFailure.self) {
            try await run(.editFile, ["path": "a.txt", "old_string": "x", "new_string": "y"], in: harness)
        }
        await #expect(throws: ToolFailure.self) {
            try await run(.editFile, ["path": "a.txt", "old_string": "z", "new_string": "y"], in: harness)
        }
        _ = try await run(
            .editFile, ["path": "a.txt", "old_string": "x", "new_string": "y", "replace_all": true], in: harness
        )
        #expect(harness.read("a.txt") == "y\ny\n")
    }

    @Test func keepsLineEndingsAndPermissions() async throws {
        let harness = try Harness()
        let file = try harness.write("run.sh", "one\r\ntwo\r\n")
        let path = file.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        _ = try await run(
            .editFile, ["path": "run.sh", "old_string": "one\ntwo", "new_string": "1\n2"], in: harness
        )
        #expect(harness.read("run.sh") == "1\r\n2\r\n")
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o755)
    }

    @Test func refusesToOverwriteWhatChangedMeanwhile() throws {
        let harness = try Harness()
        let path = try harness.write("a.txt", "old").path(percentEncoded: false)
        let pending = try FileTools.write(path, content: "new")
        try harness.write("a.txt", "someone else")
        #expect(throws: ToolFailure.self) { try pending.apply() }
        #expect(harness.read("a.txt") == "someone else")
    }

    @Test func runsCommands() async throws {
        let harness = try Harness()
        let mixed = try await run(.runCommand, ["command": "echo out; echo err >&2; exit 3"], in: harness)
        #expect(mixed.output == "out\nerr\n")
        #expect(mixed.exitCode == 3 && mixed.isError)
        let location = try await run(.runCommand, ["command": "pwd -P; cat"], in: harness)
        #expect(location.output == (try PathResolver.resolve(harness.path, relativeTo: "/")) + "\n")
        let long = try await run(.runCommand, ["command": "seq 100000"], in: harness)
        #expect(long.output.hasPrefix("1\n2\n") && long.output.hasSuffix("100000\n"))
        #expect(long.output.contains("bytes omitted"))
    }

    @Test func stopsCommandsThatTakeTooLong() async throws {
        let harness = try Harness()
        let start = ContinuousClock.now
        let result = try await run(
            .runCommand, ["command": "echo begun; sleep 30", "timeout": 1], in: harness
        )
        #expect(result.isError)
        #expect(result.output.hasPrefix("begun\n") && result.output.contains("stopped after 1 seconds"))
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func doesNotWaitForBackgroundChildren() async throws {
        let harness = try Harness()
        let start = ContinuousClock.now
        let result = try await run(.runCommand, ["command": "sleep 20 & echo $!"], in: harness)
        #expect(!result.isError)
        #expect(ContinuousClock.now - start < .seconds(10))
        if let child = pid_t(result.output.trimmingCharacters(in: .whitespacesAndNewlines)) { kill(child, SIGKILL) }
    }
}
