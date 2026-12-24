import Foundation
import ProcessKit
import Testing
@testable import ProcessKit

private let shell = URL(filePath: "/bin/sh")

struct LineProcessTests {
    private func makeProcess(_ script: String) -> LineProcess {
        LineProcess(executable: shell, arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin"])
    }

    @Test func echoesLinesInOrderAndDeliversUnterminatedTail() async throws {
        let process = makeProcess("while read -r line; do echo \"got $line\"; [ \"$line\" = end ] && break; done; printf tail")
        try process.start()
        process.send(Data("one".utf8))
        process.send(Data("end".utf8))
        var received: [String] = []
        for await line in process.lines { received.append(String(decoding: line, as: UTF8.self)) }
        #expect(received == ["got one", "got end", "tail"])
        #expect(await process.exitDetail() == nil)
    }

    @Test func handlesLinesLargerThanThePipeBuffer() async throws {
        let process = makeProcess("cat")
        try process.start()
        let big = Data(repeating: UInt8(ascii: "x"), count: 3_000_000)
        process.send(big)
        process.send(Data("done".utf8))
        var iterator = process.lines.makeAsyncIterator()
        #expect(await iterator.next()?.count == big.count)
        #expect(await iterator.next() == Data("done".utf8))
        process.terminate()
        #expect(await iterator.next() == nil)
    }

    @Test func reportsStandardErrorOnFailure() async throws {
        let process = makeProcess("echo broken >&2; exit 3")
        try process.start()
        for await _ in process.lines {}
        #expect(await process.exitDetail() == "broken")
    }

    @Test func writingToDeadProcessIsHarmless() async throws {
        let process = makeProcess("exit 0")
        try process.start()
        for await _ in process.lines {}
        process.send(Data(repeating: 0, count: 200_000))
        process.terminate()
    }

    @Test func finishesEvenIfGrandchildKeepsOutputOpen() async throws {
        let process = makeProcess("sleep 20 & echo hi")
        try process.start()
        let start = ContinuousClock.now
        for await _ in process.lines {}
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func launchFailureThrows() {
        let process = LineProcess(executable: URL(filePath: "/nonexistent"), arguments: [], environment: [:])
        #expect(throws: (any Error).self) { try process.start() }
    }
}

struct CommandRunnerTests {
    @Test func collectsOutput() async throws {
        let output = try await CommandRunner.run(shell, ["-c", "echo out; echo err >&2; exit 4"], environment: [:])
        #expect(output.text == "out\n")
        #expect(output.standardError == "err")
        #expect(output.exitCode == 4)
    }

    @Test func timesOut() async {
        let start = ContinuousClock.now
        await #expect(throws: CommandRunner.TimedOut.self) {
            try await CommandRunner.run(shell, ["-c", "sleep 30"], environment: ["PATH": "/bin"], timeout: .milliseconds(200))
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}

struct ShellEnvironmentTests {
    @Test func parsesBetweenMarkersOnly() {
        let marker = "__AGENTDESK_ENV__"
        let raw = "motd noise\n\(marker)\0A=1\0MULTI=x\ny=z\0\(marker)\0bye"
        #expect(ShellEnvironment.parse(Data(raw.utf8)) == ["A": "1", "MULTI": "x\ny=z"])
        #expect(ShellEnvironment.parse(Data("nothing".utf8)) == nil)
    }

    @Test func mergesWellKnownDirectoriesWithoutDuplicates() {
        let path = ShellEnvironment.mergedPath("/custom:/usr/bin", home: "/Users/me")
        let parts = path.split(separator: ":").map(String.init)
        #expect(parts.prefix(3) == ["/custom", "/usr/bin", "/Users/me/.local/bin"])
        #expect(Set(parts).count == parts.count)
    }

    @Test func findsShellInCapturedPath() async {
        #expect(await ExecutableLocator.locate("sh") != nil)
        #expect(await ExecutableLocator.locate("definitely-not-a-command") == nil)
        #expect(await ExecutableLocator.locate("sh", override: "/nonexistent/sh") == nil)
    }
}
