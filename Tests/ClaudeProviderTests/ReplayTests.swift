import AgentCore
import Foundation
import TestSupport
import Testing
@testable import ClaudeProvider

/// Plays the CLI's side of a recording, pausing wherever AgentDesk spoke.
private struct Recording: Sendable {
    let lines: [(isOutgoing: Bool, message: JSON)]

    init(_ name: String) throws {
        lines = try String(decoding: fixture(name), as: UTF8.self).split(separator: "\n").map {
            ($0.hasPrefix(">>"), try JSON(parsing: String($0.dropFirst(3))))
        }
    }

    var initialization: JSON {
        lines.first { $0.message["response"]["request_id"].string == "init" }!.message["response"]["response"]
    }

    /// The answers AgentDesk gave to permission prompts.
    var decisions: [JSON] {
        lines.filter { $0.isOutgoing && $0.message["type"].string == "control_response" }
            .map { $0.message["response"] }
    }

    func play(on transport: ScriptedTransport) async {
        var cursor = 0
        func waitForNext(_ matches: (JSON) -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                let sent = transport.sent
                while cursor < sent.count {
                    cursor += 1
                    if matches(sent[cursor - 1]) { return true }
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        for (isOutgoing, message) in lines {
            let type = message["type"].string
            if !isOutgoing {
                // Answers to our own requests come from the harness, with our request IDs.
                if type != "control_response" { transport.emit(message) }
                continue
            }
            let subtype = message["request"]["subtype"].string
            let isSyncPoint = type == "user" || type == "control_response" || subtype == "interrupt"
            guard isSyncPoint else { continue }
            let arrived = await waitForNext {
                $0["type"].string == type && $0["request"]["subtype"].string == subtype
            }
            guard arrived else { return }
        }
    }
}

struct ReplayTests {
    private let settings = TurnSettings(modelID: "claude-haiku-5-5", permissionMode: .ask)

    private func sentDecisions(_ transport: ScriptedTransport) -> [JSON] {
        transport.sent.filter { $0["type"].string == "control_response" }.map { $0["response"] }
    }

    @Test func approvalThenInterrupt() async throws {
        let recording = try Recording("turn-approval-interrupt.log")
        let harness = try Harness(initialization: recording.initialization)
        let (session, events) = try await harness.start(settings: settings)
        let transport = harness.transport
        let player = Task { await recording.play(on: transport) }
        defer { player.cancel() }

        let commands = await events.first { if case .commandsChanged = $0 { true } else { false } }
        guard case .commandsChanged(let list) = commands else { Issue.record("no commands"); return }
        #expect(list.map(\.name) == ["compact", "review"])
        #expect(list[0].argumentHint == "<optional instructions>")
        #expect(list[1].argumentHint == nil)

        try await session.send(UserInput(text: "create hello.txt"), settings: settings)
        let request = try #require(await events.approval())
        #expect(request.itemID == "toolu_01RzwuryJWvQxY6reswAs2Jk")
        #expect(request.sessionGrantLabel == "本会话内自动接受编辑")
        guard case .fileChanges(let changes) = request.subject else { Issue.record("not a file change"); return }
        #expect(changes.map(\.kind) == [.add])
        #expect(changes[0].additions == 1)
        #expect(await events.transcript.calls.first?.status == .awaitingApproval)
        await session.respond(to: request.id, with: .allow)

        let first = try #require(await events.turnResult())
        #expect(first.status == .completed)
        #expect(first.durationMs == 3653)
        #expect(sentDecisions(transport) == recording.decisions)

        var transcript = await events.transcript
        #expect(transcript.calls.map(\.name) == ["Write", "Bash"])
        #expect(transcript.calls.map(\.status) == [.completed, .completed])
        #expect(transcript.calls[1].title == "cat hello.txt")
        #expect(transcript.calls[1].detail == "Print contents of hello.txt")
        #expect(transcript.calls[1].output == "hi there")
        #expect(transcript.texts == [
            "Created `hello.txt` with \"hi there\", and `cat hello.txt` confirmed that exact content.",
        ])

        try await session.send(
            UserInput(text: "count"), settings: TurnSettings(modelID: "sonnet", permissionMode: .ask)
        )
        #expect(transport.sent.contains { $0["request"]["model"].string == "sonnet" })
        _ = await events.first { event in
            if case .textDelta(let id, _) = event { id == "msg_011CiL5s33VWR753n6Q8BVog:0" } else { false }
        }
        await session.interrupt()

        let second = try #require(await events.turnResult(2))
        #expect(second.status == .interrupted)
        #expect(second.error == nil)
        transcript = await events.transcript
        #expect(transcript.turnStatuses == [.completed, .interrupted])
        #expect(transcript.texts.last?.hasPrefix("1\n2\n3") == true)
        #expect(transcript.allSatisfy { item in
            if case .assistant(let message) = item.content { !message.isStreaming } else { true }
        })
        await session.close()
    }

    /// Replays both turns of the second recording.
    private func toolsSession() async throws -> (events: EventCollector, requests: [ApprovalRequest]) {
        let recording = try Recording("turn-tools-question-denial.log")
        let harness = try Harness(initialization: recording.initialization)
        let (session, events) = try await harness.start(settings: settings)
        let transport = harness.transport
        let player = Task { await recording.play(on: transport) }
        defer { player.cancel() }

        try await session.send(UserInput(text: "steps"), settings: settings)
        var requests: [ApprovalRequest] = []
        for number in 1...2 {
            let request = try #require(await events.approval(number))
            requests.append(request)
            await session.respond(to: request.id, with: .allow)
        }
        #expect(await events.turnResult()?.status == .completed)

        try await session.send(UserInput(text: "ask me"), settings: settings)
        let question = try #require(await events.approval(3))
        requests.append(question)
        await session.respond(to: question.id, with: .answers(["Which color do you prefer?": ["Red"]]))
        let removal = try #require(await events.approval(4))
        requests.append(removal)
        await session.respond(to: removal.id, with: .deny(feedback: "用户拒绝了这条命令，不要删除文件。"))
        #expect(await events.turnResult(2)?.status == .completed)

        #expect(sentDecisions(transport) == recording.decisions)
        await session.close()
        return (events, requests)
    }

    @Test func toolsQuestionAndDenial() async throws {
        let (events, requests) = try await toolsSession()
        let transcript = await events.transcript

        #expect(transcript.calls.map(\.name) == ["Read", "Edit", "Bash", "Bash", "AskUserQuestion", "Bash"])
        #expect(transcript.calls.map(\.status) == [
            .completed, .completed, .completed, .failed, .completed, .declined,
        ])
        #expect(transcript.calls[1].fileChanges.map(\.diff) == ["@@ -1,4 +1,4 @@\n alpha\n-beta\n+BETA\n gamma\n delta"])
        #expect(transcript.calls[3].exitCode == 1)
        #expect(transcript.calls[3].output == "ls: /nonexistent-dir: No such file or directory")
        // Hidden thinking leaves no entry behind.
        #expect(!transcript.contains { if case .reasoning = $0.content { true } else { false } })

        #expect(requests[1].sessionGrantLabel == nil)
        #expect(requests[1].subject == .command("ls /nonexistent-dir", directory: requests[1].directoryOfCommand))
        guard case .questions(let questions) = requests[2].subject else { Issue.record("no question"); return }
        #expect(questions.first?.options.map(\.label) == ["Red", "Blue"])
        #expect(questions.first?.allowsMultiple == false)
        #expect(requests[3].sessionGrantLabel == "本会话内不再询问：Bash(rm notes.txt)，允许访问 /Users/me/demo")

        let resolved = await events.events.compactMap { event in
            if case .approvalResolved(let id) = event { id } else { nil }
        }
        #expect(resolved == requests.map(\.id))
    }

    @Test func liveAndHistoryUseTheSameIDs() async throws {
        let (events, _) = try await toolsSession()
        let history = HistoryParser.parse(try fixture("history.jsonl"), windows: ContextWindows())
        let live = await events.transcript
        #expect(!history.items.replyIDs.isEmpty)
        #expect(live.replyIDs == history.items.replyIDs)
        #expect(live.calls.map(\.title) == history.items.calls.map(\.title))
        #expect(live.calls.map(\.status) == history.items.calls.map(\.status))
    }
}

private extension ApprovalRequest {
    var directoryOfCommand: String? {
        if case .command(_, let directory) = subject { directory } else { nil }
    }
}
