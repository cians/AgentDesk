import AgentCore
import Foundation
import Testing
@testable import APIProvider

/// Retries, adjustments and error wording, seen through a whole turn.
struct ServiceTests {
    @Test func retriesTransientFailuresBeforeAnyOutput() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(.failure(503, "busy"), .disconnect(), Chat.text("done"))
        let run = try await harness.start()
        #expect(try await run.turn()?.status == .completed)
        #expect(harness.service.requests.count == 3)
        #expect(await run.notices.map(\.level) == [.warning, .warning])
        #expect(await run.replies == ["done"])
    }

    @Test func givesUpAfterTwoRetries() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(.failure(429, "slow down"), .failure(429, "slow down"), .failure(429, "slow down"))
        let run = try await harness.start()
        let result = try #require(try await run.turn())
        #expect(result.status == .failed)
        guard case .usageLimit(let message) = result.error else {
            Issue.record("expected a usage limit, got \(String(describing: result.error))")
            return
        }
        #expect(message.contains("slow down"))
        #expect(harness.service.requests.count == 3)
    }

    @Test func doesNotRetryOnceOutputHasArrived() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(.stream([Chat.chunk(["content": "half"])]))
        let run = try await harness.start()
        let result = try #require(try await run.turn())
        #expect(result.status == .failed)
        #expect(result.error?.errorDescription?.contains("中断") == true)
        #expect(harness.service.requests.count == 1)
        #expect(await run.replies == ["half"])
    }

    @Test(arguments: [
        (401, "密钥"), (403, "密钥"), (404, "Base URL"), (500, "暂时不可用"), (400, "拒绝了请求"),
    ])
    func explainsErrors(status: Int, expected: String) async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(
            .failure(status, "原文 \(status)"), .failure(status, "原文 \(status)"), .failure(status, "原文 \(status)")
        )
        let run = try await harness.start()
        let message = try #require(try await run.turn()?.error?.errorDescription)
        #expect(message.contains(expected))
        #expect(message.contains("原文 \(status)"))
    }

    @Test func explainsContextOverflowAndMakesRoomNextTime() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        try harness.write("big.txt", String(repeating: "data line\n", count: 400))
        harness.service.enqueue(
            Chat.calls([ScriptedCall("read_file", ["path": "big.txt"])]), Chat.text("read it"),
            .failure(400, "This model's maximum context length is 4000 tokens."),
            Chat.text("fits now")
        )
        let run = try await harness.start()
        try await run.turn(1)
        let overflow = try await run.turn(2, String(repeating: "word ", count: 2_000))
        #expect(overflow?.error?.errorDescription?.contains("上下文长度") == true)
        try await run.turn(3)
        #expect(chatToolResults(harness.service.bodies[3]) == [ContextWindow.removedOutput])
    }

    @Test func dropsStreamOptionsWhenRejected() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(
            .failure(400, "Unrecognized request argument: stream_options"), Chat.text("a"), Chat.text("b")
        )
        let run = try await harness.start()
        try await run.turn(1)
        try await run.turn(2)
        let bodies = harness.service.bodies
        #expect(bodies.map { !$0["stream_options"].isNull } == [true, false, false])
        #expect(await run.replies == ["a", "b"])
    }

    @Test func reportsErrorsInsideAStream() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(format: .anthropicMessages)
        let overloaded = Reply.stream([
            Messages.event("error", ["error": ["type": "overloaded_error", "message": "Overloaded"] as JSON]),
        ])
        harness.service.enqueue(overloaded, Messages.reply(text: "recovered"))
        let run = try await harness.start()
        #expect(try await run.turn()?.status == .completed)
        #expect(await run.replies == ["recovered"])
    }

    @Test func rejectsAnAnswerThatIsNotAStream() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(.json(["error": ["message": "no such route"] as JSON]))
        let run = try await harness.start()
        let message = try await run.turn()?.error?.errorDescription
        #expect(message?.contains("no such route") == true)
    }

    @Test(arguments: [
        ("https://api.example.com/v2/messages", true),
        ("https://elsewhere.example.com/v1/messages", false),
        ("http://api.example.com/v1/messages", false),
        ("https://api.example.com:8443/v1/messages", false),
    ])
    func followsRedirectsOnlyWithinTheOrigin(target: String, followed: Bool) async throws {
        let session = URLSession(configuration: .ephemeral)
        let original = URL(string: "https://api.example.com/v1/messages")!
        let response = try #require(HTTPURLResponse(url: original, statusCode: 307, httpVersion: nil, headerFields: nil))
        let redirected = await SameOriginRedirects().urlSession(
            session, task: session.dataTask(with: original), willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: try #require(URL(string: target)))
        )
        #expect((redirected != nil) == followed)
    }

    @Test func makesRoomForALongInputAsOftenAsNeeded() {
        let error = ServiceError(
            cause: .http(status: 400),
            serviceMessage: "input length and `max_tokens` exceed context limit: 30000 + 8000 > 32768"
        )
        #expect(AnthropicFormat.smallerOutputLimit(in: error, current: 8_000) == 2_768)
    }

    @Test func readsRetryAfter() {
        #expect(ServiceClient.retryAfter("7") == 7)
        #expect(ServiceClient.retryAfter(
            "Thu, 24 Dec 2026 10:00:10 GMT", now: Date(timeIntervalSince1970: 1_798_106_400)
        ) == 10)
        #expect(ServiceClient.retryAfter("soon") == nil)
        #expect(ServiceClient.delay(attempt: 1, retryAfter: 3_600, base: .seconds(1)) == .seconds(20))
        #expect(ServiceClient.delay(attempt: 2, retryAfter: nil, base: .seconds(1)) == .seconds(2))
    }
}
