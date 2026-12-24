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

    private struct Listing: Sendable {
        var entries: [Entry] = []
        /// Sub-agent and killed conversations, which the other database may list without saying so.
        var hidden: [String] = []
    }

    /// Newest first.
    func sessions() async throws -> [SessionSummary] {
        // The databases are tens of megabytes; read them side by side.
        async let cli = listing(of: .cli)
        async let desktop = listing(of: .desktop)
        var entries: [String: Entry] = [:]
        var excluded: Set<String> = []
        var failure: (any Error)?
        var readAny = false
        for result in await [cli, desktop] {
            switch result {
            case .success(let listing?):
                readAny = true
                excluded.formUnion(listing.hidden)
                // Each database may also list the other store's conversations.
                for entry in listing.entries {
                    if let other = entries[entry.id], (other.updated ?? 0) >= (entry.updated ?? 0) { continue }
                    entries[entry.id] = entry
                }
            case .success(nil): break
            case .failure(let error): failure = error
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

    /// `nil` when the store has no database.
    private func listing(of store: AntigravityStore) async -> Result<Listing?, any Error> {
        let url = store.summariesDatabase(in: gemini)
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return .success(nil) }
        return Result { try read(url, store: store) }
    }

    private func read(_ url: URL, store: AntigravityStore) throws -> Listing {
        let database = try SQLiteDatabase(readingFrom: url)
        // Older versions of the client lack some columns.
        let columns = Set(try database.rows("PRAGMA table_info(conversation_summaries)") { $0.string(1) ?? "" })
        guard columns.contains("conversation_id") else { return Listing() }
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
        let temporary = "(" + ["/var/folders", "/private/var/folders", "/tmp", "/private/tmp"]
            .map { "coalesce(\(workspace), '') || '/' GLOB 'file://\($0)/*'" }
            .joined(separator: " OR ") + ")"
        let steps = column("step_count", or: "1")
        let modified = column("last_modified_time", or: "''")
        let select = """
            SELECT conversation_id,
                   \(column("title", or: "''")),
                   substr(\(column("preview", or: "''")), 1, 500),
                   \(workspace),
                   \(column("app_data_dir", or: "''")),
                   CASE WHEN \(modified) >= '1971' THEN (julianday(\(modified)) - 2440587.5) * 86400.0 END,
                   \(temporary),
                   \(hidden),
                   \(steps)
            FROM conversation_summaries
            WHERE conversation_id IS NOT NULL
            """

        var listing = Listing()
        func collect(_ condition: String) throws {
            _ = try database.rows("\(select) AND \(condition)") { row in
                let id = row.string(0) ?? ""
                if row.double(7) == 1 {
                    listing.hidden.append(id)
                } else if (row.double(8) ?? 0) > 0 {
                    listing.entries.append(Entry(
                        id: id, title: row.string(1) ?? "", preview: row.string(2) ?? "",
                        workspace: row.string(3), owner: Self.store(named: row.string(4)), source: store,
                        updated: row.double(5), isAutomated: row.double(6) == 1
                    ))
                }
            }
        }
        // Two queries, so that only the newest automated runs leave the database.
        try collect("(NOT \(temporary) OR \(hidden))")
        let order = columns.contains("last_modified_time") ? "ORDER BY last_modified_time DESC" : ""
        try collect("\(temporary) AND NOT \(hidden) AND \(steps) > 0 \(order) LIMIT \(Self.automatedLimit)")
        return listing
    }
}
