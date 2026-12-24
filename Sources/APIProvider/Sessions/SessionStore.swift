import AgentCore
import Foundation

/// Everything about one session. AgentDesk is the harness here, so this is the only copy.
struct SessionRecord: Codable, Sendable {
    var id: String
    var title = ""
    var directory: String
    var createdAt: Date
    var updatedAt: Date
    var modelID: String?
    var effort: ReasoningEffort?
    var items: [TranscriptItem] = []
    var conversation: [ConversationMessage] = []
    var usage: ContextUsage?

    var indexEntry: SessionIndexEntry {
        SessionIndexEntry(
            id: id, title: title, directory: directory, createdAt: createdAt, updatedAt: updatedAt,
            modelID: modelID, effort: effort
        )
    }

    /// A record written in the middle of a turn may describe work that no longer runs.
    func settled() -> SessionRecord {
        var record = self
        record.conversation = conversation.completingToolCalls()
        record.items = items.map { item in
            var item = item
            switch item.content {
            case .assistant(var message):
                message.isStreaming = false
                item.content = .assistant(message)
            case .reasoning(var reasoning):
                reasoning.isStreaming = false
                item.content = .reasoning(reasoning)
            case .tool(var call) where !call.status.isFinished:
                call.status = .cancelled
                item.content = .tool(call)
            default:
                break
            }
            return item
        }
        return record
    }
}

struct SessionIndexEntry: Codable, Sendable {
    var id: String
    var title: String
    var directory: String
    var createdAt: Date
    var updatedAt: Date
    var modelID: String?
    var effort: ReasoningEffort?

    var summary: SessionSummary {
        SessionSummary(
            key: SessionKey(.api, id), title: title, directory: directory, createdAt: createdAt,
            updatedAt: updatedAt, modelID: modelID, effort: effort, origin: "agentdesk"
        )
    }
}

/// `sessions/<id>.json` plus `sessions/index.json`, which lets the list be read without decoding
/// every conversation.
actor SessionStore {
    private let directory: URL
    private let indexFile: URL

    init(directory: URL) {
        self.directory = directory.appending(path: "sessions")
        indexFile = self.directory.appending(path: "index.json")
    }

    func save(_ record: SessionRecord) throws {
        let file = try file(for: record.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try TranscriptItem.makeEncoder().encode(record).write(to: file, options: .atomic)
        var index = readIndex() ?? [:]
        index[record.id] = record.indexEntry
        try writeIndex(index)
    }

    func load(id: String) throws -> SessionRecord {
        guard let data = try? Data(contentsOf: try file(for: id)),
              let record = try? TranscriptItem.makeDecoder().decode(SessionRecord.self, from: data)
        else { throw AgentError.requestFailed("找不到这个会话的记录，或记录已损坏。") }
        return record.settled()
    }

    func delete(id: String) throws {
        do {
            try FileManager.default.removeItem(at: try file(for: id))
        } catch CocoaError.fileNoSuchFile {
            // Sessions that never had a turn are not on disk.
        }
        if var index = readIndex(), index.removeValue(forKey: id) != nil { try writeIndex(index) }
    }

    /// Newest first. The index is brought in line with the files, so a damaged or missing index,
    /// or a crash between the two writes, costs only the time to decode the affected sessions.
    func list() throws -> [SessionIndexEntry] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let ids = Set(
            names.filter { $0.hasSuffix(".json") && $0 != indexFile.lastPathComponent }
                .map { String($0.dropLast(5)) }
        )
        let stored = readIndex()
        var index = stored?.filter { ids.contains($0.key) } ?? [:]
        for id in ids where index[id] == nil {
            index[id] = (try? load(id: id))?.indexEntry
        }
        if stored.map({ Set($0.keys) }) != Set(index.keys) { try writeIndex(index) }
        return index.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func file(for id: String) throws -> URL {
        // IDs come from outside; one with a path separator would escape the directory.
        guard !id.isEmpty, id != "index",
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { throw AgentError.requestFailed("会话 ID 无效。") }
        return directory.appending(path: "\(id).json")
    }

    private func readIndex() -> [String: SessionIndexEntry]? {
        guard let data = try? Data(contentsOf: indexFile) else { return nil }
        return try? TranscriptItem.makeDecoder().decode([String: SessionIndexEntry].self, from: data)
    }

    private func writeIndex(_ index: [String: SessionIndexEntry]) throws {
        try TranscriptItem.makeEncoder().encode(index).write(to: indexFile, options: .atomic)
    }
}
