import Foundation

struct SSEEvent: Sendable, Equatable {
    /// The `event:` field, when the service sends one.
    var name: String?
    var data: String
}

/// Incremental parser for server-sent events.
///
/// Works on bytes and decodes only complete lines, so the input may be split anywhere, including
/// inside a UTF-8 sequence or between the CR and LF of a line ending.
struct SSEParser {
    private var line: [UInt8] = []
    private var name: String?
    private var dataLines: [String] = []
    private var followsCarriageReturn = false
    private var isFirstLine = true

    mutating func feed(_ byte: UInt8) -> SSEEvent? {
        defer { followsCarriageReturn = byte == UInt8(ascii: "\r") }
        switch byte {
        case UInt8(ascii: "\n"):
            return followsCarriageReturn ? nil : endLine()
        case UInt8(ascii: "\r"):
            return endLine()
        default:
            line.append(byte)
            return nil
        }
    }

    mutating func feed(_ chunk: some Sequence<UInt8>) -> [SSEEvent] {
        chunk.compactMap { feed($0) }
    }

    /// Some services close the connection without the final blank line.
    mutating func finish() -> SSEEvent? {
        if !line.isEmpty { _ = endLine() }
        return dispatch()
    }

    private mutating func endLine() -> SSEEvent? {
        var text = String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        if isFirstLine {
            isFirstLine = false
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        }
        if text.isEmpty { return dispatch() }
        // A line starting with a colon is a comment, typically a keep-alive.
        if text.hasPrefix(":") { return nil }

        let field: Substring
        var value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            value = text[text.index(after: colon)...]
            if value.first == " " { value = value.dropFirst() }
        } else {
            field = text[...]
            value = ""
        }
        switch field {
        case "data": dataLines.append(String(value))
        case "event": name = String(value)
        default: break
        }
        return nil
    }

    private mutating func dispatch() -> SSEEvent? {
        defer {
            name = nil
            dataLines = []
        }
        guard !dataLines.isEmpty else { return nil }
        return SSEEvent(name: name, data: dataLines.joined(separator: "\n"))
    }
}
