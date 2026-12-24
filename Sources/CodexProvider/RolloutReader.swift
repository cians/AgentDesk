import AgentCore
import Foundation

/// Reads the token counts Codex records in a thread's rollout file (JSON Lines). The files can be
/// hundreds of MB, so only as much of either end is read as it takes to find one.
enum RolloutReader {
    struct TokenCount: Equatable {
        /// Context used after the request.
        var usedTokens: Int
        /// Size of the request itself.
        var inputTokens: Int
        var windowTokens: Int
    }

    private enum End { case head, tail }

    static func tokenCounts(
        atPath path: String, chunk: Int = 256 * 1_024, limit: Int = 64 * 1_024 * 1_024
    ) -> (first: TokenCount, last: TokenCount)? {
        guard let file = FileHandle(forReadingAtPath: path), let size = try? file.seekToEnd() else { return nil }
        defer { try? file.close() }
        guard let last = find(.tail, in: file, size: size, chunk: chunk, limit: limit),
              let first = find(.head, in: file, size: size, chunk: chunk, limit: limit)
        else { return nil }
        return (first, last)
    }

    /// The record closest to `end`, looking through ever larger pieces up to `limit` bytes.
    private static func find(_ end: End, in file: FileHandle, size: UInt64, chunk: Int, limit: Int) -> TokenCount? {
        var length = chunk
        while true {
            let count = Int(min(UInt64(length), size))
            let isWhole = UInt64(count) == size
            guard (try? file.seek(toOffset: end == .head ? 0 : size - UInt64(count))) != nil,
                  let data = try? file.read(upToCount: count)
            else { return nil }
            var lines = data.split(separator: UInt8(ascii: "\n"))[...]
            // The line at the cut edge is most likely incomplete.
            if !isWhole, !lines.isEmpty { lines = end == .head ? lines.dropLast() : lines.dropFirst() }
            let found = end == .head
                ? lines.lazy.compactMap(tokenCount).first
                : lines.reversed().lazy.compactMap(tokenCount).first
            if let found { return found }
            if isWhole || length >= limit { return nil }
            length *= 4
        }
    }

    private static let marker = Data(#""token_count""#.utf8)

    private static func tokenCount(_ line: Data) -> TokenCount? {
        // Cheap rejection before parsing: most lines are large and irrelevant.
        guard line.range(of: marker) != nil, let record = try? JSON(parsing: line),
              record["type"].string == "event_msg", record["payload"]["type"].string == "token_count"
        else { return nil }
        let info = record["payload"]["info"]
        guard let used = info["last_token_usage"]["total_tokens"].int,
              let window = info["model_context_window"].int
        else { return nil }
        return TokenCount(
            usedTokens: used,
            inputTokens: info["last_token_usage"]["input_tokens"].int ?? used,
            windowTokens: window
        )
    }
}
