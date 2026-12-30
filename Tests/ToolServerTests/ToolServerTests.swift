import AgentCore
import Foundation
import Synchronization
import Testing
@testable import ToolServer

struct ToolServerTests {
    private let echo = HostTool(
        name: "echo", description: "Says it again.", parameters: ["type": "object"], isReadOnly: true
    )

    private func request(
        _ tools: HostTools, _ message: JSON, token: String? = nil, headers: [String: String] = [:], method: String = "POST"
    ) -> URLRequest {
        var request = URLRequest(url: tools.url)
        request.httpMethod = method
        if method == "POST" { request.httpBody = message.data() }
        request.setValue("Bearer \(token ?? tools.token)", forHTTPHeaderField: "Authorization")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    private func post(
        _ tools: HostTools, _ message: JSON, token: String? = nil, headers: [String: String] = [:], method: String = "POST"
    ) async throws -> (status: Int, body: String) {
        let request = request(tools, message, token: token, headers: headers, method: method)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }

    private func call(_ name: String, _ arguments: JSON, progressToken: String? = nil) -> JSON {
        let meta: JSON = ["progressToken": progressToken]
        return [
            "jsonrpc": "2.0", "id": 7, "method": "tools/call",
            "params": ["name": name, "arguments": arguments, "_meta": meta] as JSON,
        ]
    }

    /// The messages of an event stream.
    private func events(_ body: String) throws -> [JSON] {
        try body.split(separator: "\n").filter { $0.hasPrefix("data: ") }.map { try JSON(parsing: String($0.dropFirst(6))) }
    }

    @Test func handshakeListsTheTools() async throws {
        let server = ToolServer()
        let tools = try await server.register(tools: [echo], instructions: "Be kind.") { _, _ in HostToolResult("") }
        #expect(tools.url.host() == "127.0.0.1")

        let hello = try await post(tools, [
            "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-03-26"] as JSON,
        ])
        let result = try JSON(parsing: hello.body)["result"]
        #expect(result["protocolVersion"].string == "2025-03-26")
        #expect(result["instructions"].string == "Be kind.")
        #expect(try await post(tools, ["jsonrpc": "2.0", "method": "notifications/initialized"]).status == 202)

        let list = try await JSON(parsing: post(tools, ["jsonrpc": "2.0", "id": "a", "method": "tools/list"]).body)
        #expect(list["id"].string == "a")
        #expect(list["result"]["tools"][0]["name"].string == "echo")
        #expect(list["result"]["tools"][0]["annotations"]["readOnlyHint"].bool == true)

        // Claude Code asks for this first and goes on with `initialize`.
        let unknown = try await JSON(parsing: post(tools, ["jsonrpc": "2.0", "id": 2, "method": "server/discover"]).body)
        #expect(unknown["error"]["code"].int == -32_601)
        await server.stop()
    }

    @Test func callsGoToTheHandlerOfTheToken() async throws {
        let server = ToolServer()
        let first = try await server.register(tools: [echo], instructions: "") { name, arguments in
            HostToolResult("first \(name) \(arguments["text"].string ?? "")\n第二行")
        }
        let second = try await server.register(tools: [echo], instructions: "") { _, _ in
            HostToolResult("second", isError: true)
        }
        #expect(first.token != second.token)

        let answer = try await events(post(first, call("echo", ["text": "hi"])).body)
        #expect(answer.count == 1)
        #expect(answer[0]["id"].int == 7)
        #expect(answer[0]["result"]["content"][0]["text"].string == "first echo hi\n第二行")
        #expect(answer[0]["result"]["isError"].bool == false)
        #expect(try await events(post(second, call("echo", [:])).body)[0]["result"]["isError"].bool == true)
        #expect(try await events(post(first, call("other", [:])).body)[0]["result"]["isError"].bool == true)
        await server.stop()
    }

    @Test func onlyAdmitsKnownTokensAndNoWebPages() async throws {
        let server = ToolServer()
        let tools = try await server.register(tools: [echo], instructions: "") { _, _ in HostToolResult("") }
        let ping: JSON = ["jsonrpc": "2.0", "id": 1, "method": "ping"]
        #expect(try await post(tools, ping).status == 200)
        #expect(try await post(tools, ping, token: "guess").status == 401)
        #expect(try await post(tools, ping, headers: ["Origin": "https://example.com"]).status == 403)
        #expect(try await post(tools, ping, method: "GET").status == 405)
        await server.revoke(tools.token)
        #expect(try await post(tools, ping).status == 401)
        await server.stop()
    }

    @Test func reportsProgressWhileACallWaits() async throws {
        let server = ToolServer(progressInterval: .milliseconds(20))
        let tools = try await server.register(tools: [echo], instructions: "") { _, _ in
            try? await Task.sleep(for: .milliseconds(150))
            return HostToolResult("done")
        }
        let answer = try await events(post(tools, call("echo", [:], progressToken: "p")).body)
        #expect(answer.count > 1)
        #expect(answer.dropLast().allSatisfy {
            $0["method"].string == "notifications/progress" && $0["params"]["progressToken"].string == "p"
        })
        #expect(answer.last?["result"]["content"][0]["text"].string == "done")
        await server.stop()
    }

    @Test func callEndsWithTheConnection() async throws {
        let server = ToolServer()
        let (states, continuation) = AsyncStream.makeStream(of: String.self)
        let tools = try await server.register(tools: [echo], instructions: "") { _, _ in
            continuation.yield("started")
            try? await Task.sleep(for: .seconds(20))
            continuation.yield(Task.isCancelled ? "cancelled" : "finished")
            return HostToolResult("")
        }
        let request = request(tools, call("echo", [:]))
        let client = Task { try await URLSession.shared.data(for: request) }
        var iterator = states.makeAsyncIterator()
        #expect(await iterator.next() == "started")
        client.cancel()
        #expect(await iterator.next() == "cancelled")
        await server.stop()
    }
}
