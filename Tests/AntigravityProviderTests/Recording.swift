import AgentCore
import Foundation
import Synchronization
import TestSupport
import Testing

/// Plays the client's side of a recorded session: each message the provider sends is matched
/// against the next recorded one with the same method, and what `agy` said after it is replayed.
/// Request IDs in the log are from the recording, so responses are renumbered.
final class Recording: Sendable {
    private struct Line: Sendable {
        var isFromUs: Bool
        var message: JSON
    }

    private struct Position {
        var next = 0
        var requestIDs: [Int: JSON] = [:]
    }

    private let lines: [Line]
    private let position = Mutex(Position())

    init(_ name: String) throws {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "log", subdirectory: "Fixtures"))
        lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
            Line(isFromUs: line.hasPrefix(">>"), message: try JSON(parsing: String(line.dropFirst(3))))
        }
    }

    func respond(to message: JSON, through transport: ScriptedTransport) {
        let replies: [JSON] = position.withLock { position in
            let method = message["method"].string
            let match = lines.indices.dropFirst(position.next).first { index in
                let line = lines[index]
                return line.isFromUs && line.message["method"].string == method
                    && (method != nil || line.message["id"] == message["id"])
            }
            guard let match else {
                // Requests the recording lacks, such as `session/close`, simply succeed.
                return method != nil && !message["id"].isNull ? [response(message, [:])] : []
            }
            if method != nil, let recorded = lines[match].message["id"].int {
                position.requestIDs[recorded] = message["id"]
            }
            position.next = match + 1
            return lines[position.next...].prefix { !$0.isFromUs }.map { line in
                guard line.message["method"].isNull, let recorded = line.message["id"].int,
                      let actual = position.requestIDs[recorded]
                else { return line.message }
                return line.message.setting("id", to: actual)
            }
        }
        replies.forEach(transport.emit)
    }
}
