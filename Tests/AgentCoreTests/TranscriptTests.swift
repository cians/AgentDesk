import AgentCore
import Foundation
import Testing

struct TranscriptTests {
    @Test func encodingIsFlatAndRoundTrips() throws {
        let item = TranscriptItem(
            id: "t1",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            content: .tool(ToolCall(kind: .command, name: "Bash", title: "ls", exitCode: 0, status: .completed))
        )
        let data = try TranscriptItem.makeEncoder().encode(item)
        let json = try JSON(parsing: data)
        #expect(json["type"].string == "tool")
        #expect(json["timestamp"].double == 1_700_000_000_000)
        #expect(json["data"]["kind"].string == "command")
        #expect(try TranscriptItem.makeDecoder().decode(TranscriptItem.self, from: data) == item)
    }

    @Test func bufferUpsertsInPlaceAndAppliesDeltas() {
        var buffer = TranscriptBuffer()
        buffer.apply(.item(.init(id: "a", content: .assistant(.init(text: "", isStreaming: true)))))
        buffer.apply(.item(.init(id: "b", content: .notice(.init(level: .info, text: "hi")))))
        buffer.apply(.textDelta(itemID: "a", delta: "Hel"))
        buffer.apply(.textDelta(itemID: "a", delta: "lo"))
        buffer.apply(.textDelta(itemID: "unknown", delta: "ignored"))
        #expect(buffer.items.map(\.id) == ["a", "b"])
        #expect(buffer["a"]?.content == .assistant(.init(text: "Hello", isStreaming: true)))
    }

    @Test func promptTextListsFilesButNotImages() {
        let input = UserInput(text: "看看", attachments: [
            .init(kind: .file, name: "a.md", path: "/x/a.md"),
            .init(kind: .image, name: "b.png", path: "/x/b.png"),
        ])
        #expect(input.promptText == "看看\n\n附件文件：\n- /x/a.md")
        #expect(input.images.map(\.name) == ["b.png"])
    }

    @Test func sessionTitleUsesFirstNonEmptyLine() {
        #expect("\n  \n 标题 \n正文".asSessionTitle() == "标题")
        #expect(String(repeating: "长", count: 80).asSessionTitle(limit: 10) == String(repeating: "长", count: 10) + "…")
    }

    @Test func clippingKeepsHeadAndTail() {
        let text = String(repeating: "a", count: 100) + "END"
        let clipped = text.clippedForDisplay(limit: 40)
        #expect(clipped.hasPrefix("aaa"))
        #expect(clipped.hasSuffix("END"))
        #expect(clipped.contains("已省略 63 个字符"))
        #expect("short".clippedForDisplay() == "short")
    }

    @Test func modelFamilyInference() {
        #expect(ModelFamily.infer(from: "claude-opus-5-6") == .claude)
        #expect(ModelFamily.infer(from: "sonnet") == .claude)
        #expect(ModelFamily.infer(from: "gpt-6.3-astra") == .gpt)
        #expect(ModelFamily.infer(from: "gemini-4-neon") == .gemini)
        #expect(ModelFamily.infer(from: "deepseek-v4") == .other)
        #expect(ModelFamily.infer(from: "moonshot-o-large") == .other)
    }
}
