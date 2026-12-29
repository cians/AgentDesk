import AgentCore
import Foundation

/// Byte-level access to JSONL files, so lines that cannot matter are never parsed.
extension Data {
    /// The lines of the data, without their newlines, as slices that share its storage.
    var jsonLines: some Sequence<Data> {
        sequence(state: startIndex) { [data = self] start -> Data? in
            guard start < data.endIndex else { return nil }
            let end = data.withUnsafeBytes { buffer in
                let offset = start - data.startIndex
                let found = memchr(buffer.baseAddress! + offset, 0x0A, buffer.count - offset)
                return found.map { data.startIndex + (UnsafeRawPointer($0) - buffer.baseAddress!) } ?? data.endIndex
            }
            defer { start = end + 1 }
            return data[start..<end]
        }
    }

    func containsBytes(_ needle: StaticString) -> Bool {
        withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            return memmem(base, buffer.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
        }
    }

    func containsBytes(of text: String) -> Bool {
        range(of: Data(text.utf8)) != nil
    }

    /// Whether the line can be a `user`, `assistant` or `system` record, or something that arrived
    /// during a turn: the end of a background task or a message of the user.
    var mayBeMessageRecord: Bool {
        // Message records open with `parentUuid`; a line that opens with its type can be judged at once.
        if starts(with: Array(#"{"type":""#.utf8)) {
            let type = dropFirst(9)
            if type.starts(with: Array("attachment\"".utf8)) { return containsBytes("\"queued_command\"") }
            return ["user\"", "assistant\"", "system\""].contains { type.starts(with: Array($0.utf8)) }
        }
        return containsBytes(#""type":"user""#)
            || containsBytes(#""type":"assistant""#)
            || containsBytes(#""type":"system""#)
            || containsBytes("<task-notification>")
            || containsBytes("\"queued_command\"")
    }
}

enum ClaudeTimestamp {
    static func date(_ value: JSON) -> Date? {
        guard let text = value.string else { return nil }
        // Records carry milliseconds, quota reset times do not.
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: Date.ISO8601FormatStyle()))
    }
}
