import AgentCore
import Foundation
import Testing
@testable import APIProvider

/// Each wire format through a turn that uses tools and reasoning.
struct WireFormatTests {
    private let image = InlineImage(mediaType: "image/png", base64: "iVBOR")

    @Test func chatCompletionsMultiStep() async throws {
        let harness = try Harness()
        try await harness.addEndpoint()
        try harness.write("a.txt", "alpha\n")
        try harness.write("b.txt", "beta\n")
        let first = ScriptedCall("read_file", ["path": "a.txt"], id: "call_a")
        let second = ScriptedCall("read_file", ["path": "b.txt"], id: "call_b")
        harness.service.enqueue(
            Chat.calls([first, second], reasoning: "need both", usage: (200, 30)),
            Chat.text("Alpha and ", "beta.", usage: (300, 7))
        )
        let run = try await harness.start(.plan)
        var settings = run.settings
        settings.effort = "high"
        #expect(try await run.turn(1, "read", settings)?.status == .completed)

        let request = try #require(harness.service.requests.first)
        #expect(request.url.path() == "/v1/chat/completions")
        #expect(request.headers["Authorization"] == "Bearer \(Harness.key)")
        #expect(request.body["model"].string == "model-a")
        #expect(request.body["reasoning_effort"].string == "high")
        #expect(request.body["stream_options"]["include_usage"].bool == true)
        #expect(request.body["messages"][0]["content"].string?.contains(harness.workspace.lastPathComponent) == true)
        let offered = request.body["tools"].array?.compactMap { $0["function"]["name"].string }
        #expect(offered == ["read_file", "list_directory", "search_files"])

        let history = harness.service.bodies[1]["messages"]
        #expect(history[2]["reasoning_content"].string == "need both")
        #expect(history[2]["content"].isNull)
        #expect(history[2]["tool_calls"].array?.map { $0["id"].string } == ["call_a", "call_b"])
        #expect(history[3]["tool_call_id"].string == "call_a")
        #expect(history[3]["content"].string == "1\talpha\n")
        #expect(history[4]["tool_call_id"].string == "call_b")

        #expect(await run.replies == ["Alpha and beta."])
        #expect(await run.tools.map(\.status) == [.completed, .completed])
        let reasoning = await run.events.transcript.compactMap {
            if case .reasoning(let value) = $0.content { value } else { nil }
        }
        #expect(reasoning == [Reasoning(text: "need both")])
        let usage = await run.session.contextUsage()
        #expect(usage?.usedTokens == 307)
        #expect(usage?.windowTokens == 128_000)
        #expect(usage?.segments.map(\.name) == ["系统提示", "工具", "对话"])
        #expect(usage?.segments.map(\.tokens).reduce(0, +) == 307)
    }

    @Test func mergesFragmentedParallelCalls() throws {
        var decoder = OpenAIChatFormat.Decoder(binding: "b")
        func fragment(_ index: Int, id: String? = nil, name: String? = nil, arguments: String) throws {
            let call: JSON = [
                "index": index, "id": id,
                "function": ["name": name, "arguments": arguments] as JSON,
            ]
            let data: JSON = ["choices": [["delta": ["tool_calls": [call] as JSON] as JSON] as JSON] as JSON]
            _ = try decoder.decode(SSEEvent(data: data.text))
        }
        try fragment(0, id: "one", name: "read_file", arguments: "{\"pa")
        try fragment(1, id: "two", name: "list_directory", arguments: "")
        // Some services repeat the name in later fragments.
        try fragment(0, name: "read_file", arguments: "th\":\"x\"}")
        try fragment(1, arguments: "{}")
        _ = try decoder.decode(SSEEvent(data: "[DONE]"))
        #expect(decoder.response()?.toolCalls == [
            ToolRequest(id: "one", name: "read_file", arguments: "{\"path\":\"x\"}"),
            ToolRequest(id: "two", name: "list_directory", arguments: "{}"),
        ])
    }

    @Test func separatesCallsThatShareAnIndex() throws {
        var decoder = OpenAIChatFormat.Decoder(binding: "b")
        for id in ["one", "two"] {
            let call: JSON = [
                "index": 0, "id": id, "function": ["name": "list_directory", "arguments": "{}"] as JSON,
            ]
            let data: JSON = ["choices": [["delta": ["tool_calls": [call] as JSON] as JSON] as JSON] as JSON]
            _ = try decoder.decode(SSEEvent(data: data.text))
        }
        _ = try decoder.decode(SSEEvent(data: "[DONE]"))
        #expect(decoder.response()?.toolCalls.map(\.id) == ["one", "two"])
        #expect(decoder.response()?.toolCalls.map(\.arguments) == ["{}", "{}"])
    }

    @Test func toleratesMissingIndexAndIDs() throws {
        var decoder = OpenAIChatFormat.Decoder(binding: "b")
        for arguments in ["{\"path\":", "\"x\"}"] {
            let call: JSON = ["function": ["name": "read_file", "arguments": arguments] as JSON]
            let data: JSON = ["choices": [["delta": ["tool_calls": [call] as JSON] as JSON] as JSON] as JSON]
            _ = try decoder.decode(SSEEvent(data: data.text))
        }
        _ = try decoder.decode(SSEEvent(data: "[DONE]"))
        let calls = try #require(decoder.response()?.toolCalls)
        #expect(calls.map(\.arguments) == ["{\"path\":\"x\"}"])
        #expect(calls[0].id.hasPrefix("call_"))
    }

    @Test func messagesMultiStepKeepsThinking() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(format: .anthropicMessages)
        try harness.write("a.txt", "alpha\n")
        let call = ScriptedCall("read_file", ["path": "a.txt"], id: "toolu_1")
        harness.service.enqueue(
            Messages.reply(thinking: "look first", text: "Reading.", calls: [call]),
            Messages.reply(text: "It says alpha."),
            Messages.reply(text: "Still alpha.")
        )
        let run = try await harness.start()
        try await run.turn(1)
        try await run.turn(2)

        let request = try #require(harness.service.requests.first)
        #expect(request.url.path() == "/v1/messages")
        #expect(request.headers["x-api-key"] == Harness.key)
        #expect(request.headers["anthropic-version"] == "2023-06-01")
        #expect(request.body["max_tokens"].int == 32_000)
        #expect(request.body["system"][0]["cache_control"]["type"].string == "ephemeral")
        #expect(request.body["tools"].array?.count == 6)

        for body in harness.service.bodies.dropFirst() {
            let blocks = body["messages"][1]["content"]
            #expect(blocks[0]["type"].string == "thinking")
            #expect(blocks[0]["thinking"].string == "look first")
            #expect(blocks[0]["signature"].string == "sig-10")
            #expect(blocks[1]["text"].string == "Reading.")
            #expect(blocks[2]["input"]["path"].string == "a.txt")
        }
        let results = harness.service.bodies[1]["messages"][2]
        #expect(results["content"][0]["tool_use_id"].string == "toolu_1")
        #expect(results["content"][0]["cache_control"]["type"].string == "ephemeral")
        // Only the last user message carries the marker.
        let later = harness.service.bodies[2]["messages"]
        #expect(later[2]["content"][0]["cache_control"].isNull)
        #expect(later[4]["content"][0]["cache_control"]["type"].string == "ephemeral")
        #expect(await run.session.contextUsage()?.usedTokens == 60)
    }

    @Test func messagesDropsThinkingOnceTheHistoryBeforeItChanges() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(format: .anthropicMessages)
        harness.service.enqueue(
            Messages.reply(thinking: "one", text: "first"), Messages.reply(text: "second"),
            Messages.reply(text: "third")
        )
        let run = try await harness.start(.ask)
        try await run.turn(1)
        // Another mode changes the system prompt, which signed thinking does not survive.
        try await run.turn(2, "go", TurnSettings(modelID: "ep/model-a", permissionMode: .plan))
        try await run.turn(3, "go", TurnSettings(modelID: "ep/model-a", permissionMode: .ask))
        let types = harness.service.bodies.map { body in
            body["messages"][1]["content"].array?.compactMap { $0["type"].string } ?? []
        }
        #expect(types[1] == ["text"])
        // The message produced in plan mode breaks the chain for the older one.
        #expect(types[2] == ["text"])
    }

    @Test func messagesLowersAnOversizedOutputLimit() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(format: .anthropicMessages)
        harness.service.enqueue(
            .failure(400, "max_tokens: 32000 > 8192, which is the maximum for claude-3-5-haiku-20241022"),
            Messages.reply(text: "a"), Messages.reply(text: "b")
        )
        let run = try await harness.start()
        try await run.turn(1)
        try await run.turn(2)
        #expect(harness.service.bodies.map { $0["max_tokens"].int } == [32_000, 8_192, 8_192])
    }

    @Test func messagesFallsBackFromAdaptiveThinking() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(format: .anthropicMessages)
        harness.service.enqueue(
            .failure(400, "adaptive thinking is not supported on this model"), Messages.reply(text: "a")
        )
        let run = try await harness.start()
        var settings = run.settings
        settings.effort = "low"
        try await run.turn(1, "go", settings)
        let bodies = harness.service.bodies
        #expect(bodies[0]["thinking"]["type"].string == "adaptive")
        #expect(bodies[0]["output_config"]["effort"].string == "low")
        #expect(bodies[1]["thinking"]["type"].string == "enabled")
        #expect(bodies[1]["thinking"]["budget_tokens"].int == 2_048)
        #expect(bodies[1]["output_config"].isNull)
    }

    @Test func messagesRepairsForeignCallIDs() {
        let request = GenerationRequest(
            endpointID: "ep", model: "m", system: "s",
            messages: [
                .user(UserTurn(text: "go", images: [image])),
                .assistant(AssistantTurn(text: "", toolCalls: [
                    ToolRequest(id: "functions.read_file:0", name: "read_file", arguments: "{oops"),
                ])),
                .toolResult(ToolResult(callID: "functions.read_file:0", name: "read_file", content: "")),
                .assistant(AssistantTurn(text: "", toolCalls: [
                    ToolRequest(id: "functions.read_file:0", name: "read_file", arguments: "{}"),
                ])),
                .toolResult(ToolResult(callID: "functions.read_file:0", name: "read_file", content: "x")),
                .user(UserTurn(text: "and now")),
            ]
        )
        let messages = AnthropicFormat().body(for: request)["messages"]
        #expect(messages[0]["content"][0]["source"]["media_type"].string == "image/png")
        #expect(messages[1]["content"][0]["id"].string == "functions_read_file_0")
        #expect(messages[1]["content"][0]["input"] == [:] as JSON)
        #expect(messages[2]["content"][0]["tool_use_id"].string == "functions_read_file_0")
        #expect(messages[3]["content"][0]["id"].string == "functions_read_file_0_2")
        // The result and the next prompt share a user message.
        #expect(messages[4]["content"].array?.map { $0["type"].string } == ["tool_result", "text"])
        #expect(messages[4]["content"][0]["tool_use_id"].string == "functions_read_file_0_2")
    }

    @Test func responsesMultiStepReturnsEncryptedReasoning() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(format: .openAIResponses)
        try harness.write("a.txt", "alpha\n")
        let call = ScriptedCall("read_file", ["path": "a.txt"], id: "call_1")
        harness.service.enqueue(
            Responses.reply(reasoning: "think", calls: [call]), Responses.reply(text: "alpha")
        )
        let run = try await harness.start()
        var settings = run.settings
        settings.effort = "medium"
        #expect(try await run.turn(1, "go", settings)?.status == .completed)

        let first = try #require(harness.service.requests.first)
        #expect(first.url.path() == "/v1/responses")
        #expect(first.body["store"].bool == false)
        #expect(first.body["include"][0].string == "reasoning.encrypted_content")
        #expect(first.body["reasoning"]["effort"].string == "medium")
        #expect(first.body["tools"][0]["name"].string == "read_file")

        let input = harness.service.bodies[1]["input"]
        #expect(input.array?.map { $0["type"].string } == [nil, "reasoning", "function_call", "function_call_output"])
        #expect(input[1]["encrypted_content"].string == "sealed")
        #expect(input[3]["output"].string == "1\talpha\n")
        #expect(await run.replies == ["alpha"])
        #expect(await run.session.contextUsage()?.usedTokens == 100)
    }

    @Test func keepsReplayDataToTheModelThatMadeIt() {
        let turn = AssistantTurn(
            text: "answer",
            replay: ReplayData(binding: "responses|ep|other", value: [["type": "reasoning"] as JSON] as JSON)
        )
        let request = GenerationRequest(endpointID: "ep", model: "m", system: "s", messages: [.assistant(turn)])
        #expect(OpenAIResponsesFormat().body(for: request)["input"][0]["content"].string == "answer")
    }

    @Test func leavesImagesOutForTextOnlyModels() {
        var request = GenerationRequest(
            endpointID: "ep", model: "m", system: "s",
            messages: [.user(UserTurn(text: "see", images: [image]))]
        )
        let with = OpenAIChatFormat().body(for: request)["messages"][1]["content"]
        #expect(with[1]["image_url"]["url"].string == "data:image/png;base64,iVBOR")
        request.supportsImages = false
        let without = OpenAIChatFormat().body(for: request)["messages"][1]["content"].string
        #expect(without?.contains("omitted") == true)
    }
}
