import AgentCore
import Foundation
import ImageIO
import TestSupport
import Testing
import UniformTypeIdentifiers

@testable import AntigravityProvider

private func transcript(_ updates: [JSON], end: TurnSummary.Status? = .completed) -> [TranscriptItem] {
    var mapper = UpdateMapper(namespace: "test", conversationID: "c", isLive: false)
    var buffer = TranscriptBuffer()
    mapper.beginTurn()
    for update in updates { mapper.apply(update).forEach { buffer.apply($0) } }
    if let end { mapper.endTurn(end).forEach { buffer.apply($0) } }
    return buffer.items
}

private func toolCalls(_ updates: [JSON], end: TurnSummary.Status? = .completed) -> [ToolCall] {
    transcript(updates, end: end).compactMap { if case .tool(let call) = $0.content { call } else { nil } }
}

private func call(_ name: String, kind: String, status: String = "completed", input: JSON, output: JSON? = nil) -> JSON {
    [
        "sessionUpdate": "tool_call", "toolCallId": name, "name": name, "kind": kind, "status": status,
        "title": "Run \(name)", "rawInput": input, "rawOutput": output,
    ]
}

@Suite struct MappingTests {
    @Test func chunksWithoutAnIDGroupByKind() {
        let items = transcript([
            chunk("a", thought: true), chunk("b", thought: true), chunk("c"), chunk("d"),
            commandCall("x", status: "completed"), chunk("e"),
        ])
        #expect(items.map(\.content) == [
            .reasoning(Reasoning(text: "ab")),
            .assistant(AssistantMessage(text: "cd")),
            .tool(toolCalls([commandCall("x", status: "completed")])[0]),
            .assistant(AssistantMessage(text: "e")),
        ])
    }

    @Test func messageIDsJoinInterleavedChunks() {
        let items = transcript([chunk("a", id: "step-1"), chunk("t", id: "step-1", thought: true), chunk("b", id: "step-1")])
        #expect(items.map(\.id) == ["assistant-step-1", "reasoning-step-1"])
        #expect(items.first?.content == .assistant(AssistantMessage(text: "ab")))
    }

    @Test func toolKinds() {
        let calls = toolCalls([
            call("call_mcp_tool", kind: "execute", input: [
                "ServerName": "docs", "ToolName": "search", "Arguments": ["q": "x"] as JSON,
            ], output: "found"),
            call("invoke_subagent", kind: "other", input: ["Role": "Reviewer", "Prompt": "look"]),
            call("search_web", kind: "search", input: ["query": "swift"]),
            call("read_url_content", kind: "fetch", input: ["Url": "https://example.com"]),
            call("manage_task", kind: "other", input: ["Action": "list"]),
        ])
        #expect(calls.map(\.kind) == [.mcp, .agent, .search, .web, .other])
        #expect(calls.map(\.title) == ["docs / search", "Reviewer", "swift", "https://example.com", "manage_task"])
        #expect(calls[0].output == "found")
        #expect(calls[0].input?.contains("\"q\"") == true)
        #expect(calls[4].input?.contains("Action") == true)
    }

    @Test func nonZeroExitCodesFail() {
        let calls = toolCalls([call(
            "run_command", kind: "execute", input: ["CommandLine": "make\nmake test"],
            output: ["output": "Command exited with code 2.\n\nCommand output:\nno rule"]
        )])
        #expect(calls[0].status == .failed)
        #expect(calls[0].exitCode == 2)
        #expect(calls[0].output == "no rule")
        #expect(calls[0].title == "make")
        #expect(calls[0].input == "make\nmake test")
    }

    @Test func editsOfOneFileAreOneChange() {
        let diff: @Sendable (String, String) -> Any = { old, new in
            (["type": "diff", "path": "/a", "oldText": old, "newText": new] as JSON).raw
        }
        let calls = toolCalls([call("edit_file", kind: "edit", input: ["Path": "/a"])
            .setting("content", to: JSON(raw: [diff("one", "uno"), diff("two", "dos")]))])
        #expect(calls[0].title == "/a")
        #expect(calls[0].input == nil)
        #expect(calls[0].fileChanges.count == 1)
        #expect(calls[0].fileChanges.first?.kind == .update)
        #expect(calls[0].fileChanges.first?.additions == 2)
        #expect(calls[0].fileChanges.first?.deletions == 2)
    }

    @Test func openToolsSettleWithTheTurn() {
        let running = commandCall("x", status: "in_progress")
        #expect(toolCalls([running], end: nil)[0].status == .running)
        #expect(toolCalls([running], end: .completed)[0].status == .completed)
        #expect(toolCalls([running], end: .interrupted)[0].status == .cancelled)
        #expect(toolCalls([running], end: .failed)[0].status == .failed)
        // Nothing is waiting for the user unless a request is open.
        #expect(toolCalls([commandCall("x", status: "pending")], end: nil)[0].status == .running)
    }

    @Test func questionsAskedInChatAreNotFailures() {
        let question: JSON = ["question": "Tea or coffee?"]
        let calls = toolCalls([call(
            "ask_question", kind: "other", status: "failed", input: ["questions": JSON(raw: [question.raw])]
        )])
        #expect(calls[0].status == .completed)
        #expect(calls[0].title == "Tea or coffee?")
    }

    @Test func plansReplaceEachOther() {
        func steps(_ status: String) -> JSON {
            ["steps": JSON(raw: [(["title": "one", "status": status] as JSON).raw])]
        }
        let entry: JSON = ["content": "two", "status": "completed"]
        let items = transcript([call("update_steps", kind: "other", input: steps("in_progress"))])
        #expect(items.map(\.content) == [.plan(Plan(steps: [.init(title: "one", status: .inProgress)]))])
        let replaced = transcript([
            call("update_steps", kind: "other", input: steps("pending")),
            ["sessionUpdate": "plan", "entries": JSON(raw: [entry.raw])],
        ])
        #expect(replaced.map(\.content) == [.plan(Plan(steps: [.init(title: "two", status: .completed)]))])
    }

    @Test func historyStripsPromptWrappersAndKeepsImages() {
        var builder = HistoryBuilder(conversationID: "c")
        for content: JSON in [
            ["type": "text", "text": "<ADDITIONAL_METADATA>\nsecret\n</ADDITIONAL_METADATA>\n"],
            ["type": "text", "text": "<USER_REQUEST>\nlook at this\n</USER_REQUEST>"],
            ["type": "image", "data": "AAAA", "mimeType": "image/png"],
        ] {
            builder.apply(["sessionUpdate": "user_message_chunk", "content": content])
        }
        let items = builder.finish()
        #expect(items.map(\.id) == ["user-1", "turn-end-1"])
        #expect(items.first?.content == .user(UserMessage(text: "look at this", attachments: [
            AgentCore.Attachment(id: "image-1-0", kind: .image, name: "图片", dataURL: "data:image/png;base64,AAAA"),
        ])))
    }

    @Test func imagesAreSentInAcceptedFormats() throws {
        func picture(_ type: UTType) throws -> Data {
            let context = try #require(CGContext(
                data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let data = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(destination))
            return data as Data
        }
        func attachment(_ data: Data) -> AgentCore.Attachment {
            AgentCore.Attachment(kind: .image, name: "p", dataURL: "data:image/png;base64,\(data.base64EncodedString())")
        }

        let jpeg = try picture(.jpeg)
        let blocks = try PromptContent.blocks(for: UserInput(
            text: "", attachments: [attachment(jpeg), attachment(try picture(.tiff))]
        ))
        #expect(blocks.map { $0["mimeType"].string } == ["image/jpeg", "image/png"])
        #expect(blocks[0]["data"].string == jpeg.base64EncodedString())
        #expect(throws: AgentError.self) {
            try PromptContent.blocks(for: UserInput(text: "", attachments: [attachment(Data("nope".utf8))]))
        }
    }
}
