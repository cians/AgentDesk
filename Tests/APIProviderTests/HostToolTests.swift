import AgentCore
import Foundation
import Testing
@testable import APIProvider

struct HostToolTests {
    private let tools = HostTools(
        tools: [
            HostTool(name: "list_sessions", description: "", parameters: ["type": "object"], isReadOnly: true),
            HostTool(name: "send_message", description: "", parameters: ["type": "object"], isReadOnly: false),
        ],
        url: URL(string: "http://127.0.0.1:9/mcp")!, token: "t"
    ) { name, arguments in HostToolResult("\(name) got \(arguments["text"].string ?? "")", isError: name != "send_message") }

    private func offered(_ body: JSON) -> [String] {
        (body["tools"].array ?? []).compactMap { $0["function"]["name"].string }
    }

    /// AgentDesk asks for these itself, so the loop does not, whatever the mode.
    @Test func hostToolsRunWithoutAnApprovalOfTheLoop() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(
            Chat.calls([ScriptedCall("send_message", ["text": "hi"]), ScriptedCall("list_sessions", [:])]), Chat.text("ok")
        )
        let run = try await harness.start(.ask, hostTools: tools)
        #expect(try await run.turn()?.status == .completed)
        #expect(await run.approvalCount == 0)
        #expect(await run.tools.map(\.kind) == [.mcp, .mcp])
        #expect(await run.tools.map(\.status) == [.completed, .failed])
        let bodies = harness.service.requests.map(\.body)
        #expect(offered(bodies[0]).suffix(2) == ["list_sessions", "send_message"])
        #expect(chatToolResults(bodies[1]) == ["send_message got hi", "list_sessions got "])
    }

    @Test func planModeOnlyOffersReading() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        harness.service.enqueue(Chat.calls([ScriptedCall("send_message", ["text": "hi"])]), Chat.text("ok"))
        let run = try await harness.start(.plan, hostTools: tools)
        try await run.turn()
        #expect(await run.tools.map(\.status) == [.failed])
        #expect(offered(harness.service.requests[0].body).contains("list_sessions"))
        #expect(!offered(harness.service.requests[0].body).contains("send_message"))
    }
}
