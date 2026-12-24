import Foundation
import Testing
@testable import APIProvider

struct SSEParserTests {
    private func parse(_ chunks: [Data]) -> [SSEEvent] {
        var parser = SSEParser()
        var events = chunks.flatMap { parser.feed($0) }
        if let last = parser.finish() { events.append(last) }
        return events
    }

    private let stream = Data(
        "\u{FEFF}: keep-alive\r\nevent: note\r\ndata: 第一行 é 🎉\r\ndata:second\r\n\r\ndata: [DONE]\n\n".utf8
    )
    private let expected = [
        SSEEvent(name: "note", data: "第一行 é 🎉\nsecond"),
        SSEEvent(name: nil, data: "[DONE]"),
    ]

    @Test func parsesCommentsMultilineDataAndDone() {
        #expect(parse([stream]) == expected)
    }

    @Test func survivesSplitsAtEveryByte() {
        for split in 0...stream.count {
            #expect(parse([stream.prefix(split), stream.dropFirst(split)]) == expected, "split at \(split)")
        }
        #expect(parse(stream.map { Data([$0]) }) == expected)
    }

    @Test func acceptsBareCarriageReturns() {
        #expect(parse([Data("data: a\r\rdata: b\r\r".utf8)]).map(\.data) == ["a", "b"])
    }

    @Test func keepsAnEventThatLacksTheFinalBlankLine() {
        #expect(parse([Data("data: tail".utf8)]).map(\.data) == ["tail"])
    }

    @Test func ignoresEventsWithoutData() {
        #expect(parse([Data("event: ping\n\nid: 1\nretry: 5\n\n".utf8)]).isEmpty)
    }
}
