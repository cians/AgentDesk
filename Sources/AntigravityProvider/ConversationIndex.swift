import AgentCore
import Foundation

/// Lists conversations from the summary databases of both stores. `session/list` would do the same
/// but takes minutes once there are thousands of them.
struct ConversationIndex: Sendable {
    /// Scripted evaluations leave thousands of temp-directory runs behind.
    static let automatedLimit = 200

    let gemini: URL

    private struct Entry {
        var id: String
        var title: String
        var preview: String
        var workspace: String?
        var owner: AntigravityStore?
        /// The database the row came from.
        var source: AntigravityStore
        var updated: Double?
        var isAutomated: Bool
    }

    /// Newest first.
    func sessions() throws -> [SessionSummary] {
        var entries: [String: Entry] = [:]
        var excluded: Set<String> = []
        var failure: (any Error)?
        var readAny = false
        // Each database may also list the other store's conversations.
        for store in AntigravityStore.allCases {
            let url = store.summariesDatabase(in: gemini)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { continue }
            do {
                let (found, hidden) = try read(url, store: store)
                readAny = true
                excluded.formUnion(hidden)
                for entry in found {
                    if let other = entries[entry.id], (other.updated ?? 0) >= (entry.updated ?? 0) { continue }
                    entries[entry.id] = entry
                }
            } catch {
                failure = error
            }
        }
        if !readAny, let failure { throw failure }

        let sorted = entries.values
            .filter { !excluded.contains($0.id) }
            .sorted { ($0.updated ?? 0, $1.id) > ($1.updated ?? 0, $0.id) }
        var automated = 0
        return sorted.compactMap { entry in
            if entry.isAutomated {
                automated += 1
                if automated > Self.automatedLimit { return nil }
            }
            return summary(entry)
        }
    }

    /// The store whose server can open the conversation.
    func store(of id: String) -> AntigravityStore {
        for store in AntigravityStore.allCases {
            let database = try? SQLiteDatabase(readingFrom: store.summariesDatabase(in: gemini))
            let owners = try? database?.rows(
                "SELECT app_data_dir FROM conversation_summaries WHERE conversation_id = ?", [id]
            ) { $0.string(0) }
            if let owner = Self.store(named: owners?.first ?? nil) { return owner }
        }
        return storeHolding(id) ?? .cli
    }

    private func storeHolding(_ id: String) -> AntigravityStore? {
        AntigravityStore.allCases.first {
            FileManager.default.fileExists(atPath: $0.conversationFile(id, in: gemini).path(percentEncoded: false))
        }
    }

    private static func store(named appDataDirectory: String?) -> AntigravityStore? {
        appDataDirectory.flatMap { AntigravityStore(rawValue: URL(filePath: $0).lastPathComponent) }
    }

    private func summary(_ entry: Entry) -> SessionSummary {
        let store = entry.owner ?? storeHolding(entry.id) ?? entry.source
        let title = [entry.title, entry.preview.removingPromptWrappers]
            .lazy
            .map { $0.asSessionTitle() }
            .first { !$0.isEmpty }
        return SessionSummary(
            key: SessionKey(.antigravity, entry.id),
            title: title ?? "未命名会话",
            directory: entry.workspace.flatMap(Self.path),
            updatedAt: entry.updated.map { Date(timeIntervalSince1970: $0) } ?? .distantPast,
            origin: store.origin,
            isAutomated: entry.isAutomated
        )
    }

    private static func path(of workspace: String) -> String? {
        guard let url = URL(string: workspace), url.isFileURL || url.scheme == nil else { return nil }
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.isEmpty ? nil : path
    }

    /// Returns the listable rows and the IDs of sub-agent and killed conversations, which another
    /// database may list without saying so.
    private func read(_ url: URL, store: AntigravityStore) throws -> (entries: [Entry], hidden: [String]) {
        let database = try SQLiteDatabase(readingFrom: url)
        // Older versions of the client lack some columns.
        let columns = Set(try database.rows("PRAGMA table_info(conversation_summaries)") { $0.string(1) ?? "" })
        guard columns.contains("conversation_id") else { return ([], []) }
        func column(_ name: String, or fallback: String) -> String {
            columns.contains(name) ? "coalesce(\(name), \(fallback))" : fallback
        }

        let hidden = """
            (\(column("killed", or: "0")) IN (1, '1', 'true') \
            OR \(column("non_top_level", or: "0")) IN (1, '1', 'true') \
            OR \(column("parent_conversation_id", or: "''")) <> '')
            """
        let workspaces = column("workspace_uris", or: "''")
        let workspace = "CASE WHEN json_valid(\(workspaces)) THEN json_extract(\(workspaces), '$[0]') END"
        let temporary = ["/var/folders", "/private/var/folders", "/tmp", "/private/tmp"]
            .map { "coalesce(\(workspace), '') || '/' GLOB 'file://\($0)/*'" }
            .joined(separator: " OR ")
        let modified = column("last_modified_time", or: "''")
        let listed = """
            SELECT conversation_id,
                   \(column("title", or: "''")),
                   substr(\(column("preview", or: "''")), 1, 500),
                   \(workspace),
                   \(column("app_data_dir", or: "''")),
                   CASE WHEN \(modified) >= '1971' THEN (julianday(\(modified)) - 2440587.5) * 86400.0 END,
                   (\(temporary))
            FROM conversation_summaries
            WHERE conversation_id IS NOT NULL AND \(column("step_count", or: "1")) > 0 AND NOT \(hidden)
            """
        func entry(_ row: SQLiteDatabase.Row) -> Entry {
            Entry(
                id: row.string(0) ?? "", title: row.string(1) ?? "", preview: row.string(2) ?? "",
                workspace: row.string(3), owner: Self.store(named: row.string(4)), source: store,
                updated: row.double(5), isAutomated: row.double(6) == 1
            )
        }

        // Two queries, so that only the newest automated runs leave the database.
        var entries = try database.rows("\(listed) AND NOT (\(temporary))", [], entry)
        let order = columns.contains("last_modified_time") ? "ORDER BY last_modified_time DESC" : ""
        entries += try database.rows(
            "\(listed) AND (\(temporary)) \(order) LIMIT \(Self.automatedLimit)", [], entry
        )
        let hiddenIDs = try database.rows(
            "SELECT conversation_id FROM conversation_summaries WHERE \(hidden)"
        ) { $0.string(0) ?? "" }
        return (entries, hiddenIDs)
    }
}
