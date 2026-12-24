import AgentCore
import Foundation
import ProcessKit
import Synchronization
import TestSupport
import Testing

@testable import CodexProvider

/// Plays the server side of a recording: whatever the provider sends releases what the server said
/// after the matching message of the recording.
private final class Recording: Sendable {
    private struct Step {
        /// The method, or "reply:<id>" for an answer to a server request.
        var key: String
        var recorded: JSON
        var answers: [JSON] = []
    }

    private let steps: Mutex<[Step]>

    init(_ log: String) throws {
        var steps: [Step] = []
        for line in log.split(separator: "\n") {
            let message = try JSON(parsing: String(line.dropFirst(3)))
            if line.hasPrefix(">>") {
                steps.append(Step(key: Self.key(message), recorded: message))
            } else {
                steps[steps.count - 1].answers.append(message)
            }
        }
        self.steps = Mutex(steps)
    }

    func answer(_ message: JSON, on transport: ScriptedTransport) {
        let step: Step? = steps.withLock { steps in
            guard let index = steps.firstIndex(where: { $0.key == Self.key(message) }) else { return nil }
            return steps.remove(at: index)
        }
        guard let step else {
            // Requests the recording never made, such as unsubscribing, simply succeed.
            if !message["id"].isNull, !message["method"].isNull {
                transport.emit(["id": message["id"], "result": [:] as JSON])
            }
            return
        }
        for answer in step.answers {
            // Responses carry the recording's request IDs.
            let isResponse = answer["method"].isNull && answer["id"] == step.recorded["id"]
            transport.emit(isResponse ? answer.setting("id", to: message["id"]) : answer)
        }
    }

    private static func key(_ message: JSON) -> String {
        message["method"].string ?? "reply:\(message["id"].int ?? -1)"
    }
}

@Suite struct ReplayTests {
    private static let threadID = "01a2a6d0-5da6-7db2-982d-02664a3ffd0b"
    private static let secondTurnID = "01a2a6d0-8322-7f30-9e5f-5485f1b0f01f"

    @Test func replaysTurnsWithApprovalsAndInterruption() async throws {
        let recording = try Recording(fixture("turn-approvals-interrupt"))
        let transport = ScriptedTransport(onSend: recording.answer)
        let provider = CodexProvider { transport }

        let session = try await provider.startSession(configuration())
        #expect(session.key == SessionKey(.codex, Self.threadID))
        let events = EventCollector(session.events)

        let settings = TurnSettings(modelID: "gpt-6.2-sol", effort: "low", permissionMode: .ask)
        let prompt = "Create a file named hello.txt and print it in upper case."
        try await session.send(UserInput(text: prompt), settings: settings)

        let fileApproval = try #require(await events.approval(1))
        guard case .fileChanges(let changes) = fileApproval.subject else {
            Issue.record("expected a file change approval")
            return
        }
        #expect(changes.map(\.path) == ["/Users/me/demo/hello.txt"])
        #expect(changes.first?.kind == .add)
        #expect(changes.first?.additions == 1)
        #expect(fileApproval.sessionGrantLabel == "本会话内不再询问")
        #expect(await events.transcript.tools.last?.status == .awaitingApproval)
        await session.respond(to: fileApproval.id, with: .allow)

        let commandApproval = try #require(await events.approval(2))
        let command = "perl -pi -e 'chomp' hello.txt && cat hello.txt | tr a-z A-Z > up.txt && cat up.txt"
        #expect(commandApproval.subject == .command(command, directory: "/Users/me/demo"))
        // The server offers neither "acceptForSession" nor "decline" here.
        #expect(commandApproval.sessionGrantLabel == nil)
        await session.respond(to: commandApproval.id, with: .allow)

        let first = try #require(await events.turnResult(1))
        #expect(first == TurnResult(status: .completed, durationMs: 9547))
        #expect(await events.resolvedApprovals == [fileApproval.id, commandApproval.id])

        let replies = transport.sent.filter { $0["method"].isNull }
        #expect(replies.map { $0["id"].int } == [0, 1])
        #expect(replies.map { $0["result"] } == [["decision": "accept"], ["decision": "accept"]])

        var items = await events.transcript
        #expect(items.assistantTexts == [
            "I’ll apply the patch, then run the command you provided.",
            "Patched `hello.txt`, removed the trailing newline, and verified `up.txt` contains `HI THERE`.",
        ])
        #expect(items.tools.map(\.kind) == [.edit, .command])
        #expect(items.tools.map(\.status) == [.completed, .completed])
        #expect(items.tools.last?.title == command)
        #expect(items.tools.last?.output == "HI THERE")
        #expect(items.tools.last?.exitCode == 0)
        #expect(items.turnEnds == [TurnSummary(status: .completed, durationMs: 9547)])
        // The empty reasoning item is dropped and the user's message is not echoed.
        #expect(items.count == 5)

        let usage = try #require(await session.contextUsage())
        #expect(usage.usedTokens == 17_634)
        #expect(usage.windowTokens == 380_000)
        #expect(usage.tokens(of: .instructions) == 17_414 - prompt.estimatedTokenCount)
        #expect(usage.isBreakdownEstimated)

        try await session.send(UserInput(text: "Write the numbers 1 to 300, one per line."), settings: settings)
        _ = await events.first { event in
            if case .textDelta(_, "7") = event { true } else { false }
        }
        await session.interrupt()
        let interrupt = try #require(await transport.waitForSent { $0["method"].string == "turn/interrupt" })
        #expect(interrupt["params"] == ["threadId": Self.threadID, "turnId": Self.secondTurnID])
        // The recording stops at the reply to `turn/interrupt`; the server's notification follows.
        let turn: JSON = ["id": Self.secondTurnID, "status": "interrupted", "durationMs": 2000]
        transport.emit(["method": "turn/completed", "params": ["threadId": Self.threadID, "turn": turn] as JSON])

        let second = try #require(await events.turnResult(2))
        #expect(second == TurnResult(status: .interrupted, durationMs: 2000))
        items = await events.transcript
        let partial = try #require(items.dropLast().last)
        #expect(partial.content == .assistant(AssistantMessage(text: "```text\n1\n2\n3\n4\n5\n6\n7\n")))
        #expect(items.turnEnds.map(\.status) == [.completed, .interrupted])

        let turnStarts = transport.sent.filter { $0["method"].string == "turn/start" }.map { $0["params"] }
        #expect(turnStarts.count == 2)
        for params in turnStarts {
            #expect(params["model"] == "gpt-6.2-sol")
            #expect(params["effort"] == "low")
            #expect(params["approvalPolicy"] == "untrusted")
            #expect(params["approvalsReviewer"] == "user")
            #expect(params["sandboxPolicy"]["type"] == "workspaceWrite")
        }

        await provider.shutdown()
        #expect(await events.waitUntilFinished())
        #expect(transport.wasTerminated)
    }

    @Test func mapsTheRecordedModelList() async throws {
        let response = try JSON(parsing: String(fixture("model-list").dropFirst(3)))["result"]
        let fake = FakeCodex(["model/list": { _ in response }])
        let provider = fake.provider()

        let models = try await provider.models(refresh: false)
        #expect(models.map(\.id).prefix(3) == ["gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol"])
        #expect(models.count == 9)
        #expect(models.filter(\.isDefault).map(\.id) == ["gpt-6.3-astra"])
        #expect(models.filter(\.isLegacy).map(\.id) == [
            "gpt-6.2-astra", "gpt-6.1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-5.6-luna",
        ])
        let first = try #require(models.first)
        #expect(first.displayName == "GPT-6.3-Astra")
        #expect(first.efforts == ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"])
        #expect(first.defaultEffort == "low")
        #expect(first.supportsImages)
        #expect(first.family == .gpt)

        _ = try await provider.models(refresh: false)
        #expect(fake.sent("model/list").count == 1)
        _ = try await provider.models(refresh: true)
        #expect(fake.sent("model/list").count == 2)
        await provider.shutdown()
    }
}
