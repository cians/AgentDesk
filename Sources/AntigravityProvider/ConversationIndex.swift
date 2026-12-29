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
        var project: String?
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

    /// The sub-conversations of a conversation, which live in the same store.
    func subagents(of conversationID: String, in store: AntigravityStore) -> [SubagentRecord] {
        // Best effort: without the index, sub-agents are just not resolved yet.
        (try? rows(
            in: store, where: "parent_conversation_id", equals: conversationID,
            select: { columns in
                [
                    "conversation_id",
                    columns.contains("raw_summary") ? "raw_summary" : "NULL",
                    Self.running(columns),
                    columns.contains("killed") ? "coalesce(killed, 0) IN (1, '1', 'true')" : "0",
                ]
            },
            transform: { row in
                let summary = row.data(1) ?? Data()
                let seconds = Protobuf.field([17, 2, 1], in: summary)?.number ?? 0
                let nanoseconds = Protobuf.field([17, 2, 2], in: summary)?.number ?? 0
                return SubagentRecord(
                    conversationID: row.string(0) ?? "",
                    role: Protobuf.field([17, 8, 2], in: summary)?.string ?? "",
                    created: Double(seconds) + Double(nanoseconds) / 1e9,
                    isRunning: row.double(2) == 1,
                    isKilled: row.double(3) == 1
                )
            }
        )) ?? []
    }

    /// Whether the client is working on the conversation; `nil` when the index cannot tell.
    func isRunning(_ conversationID: String, in store: AntigravityStore) -> Bool? {
        let found = try? rows(
            in: store, where: "conversation_id", equals: conversationID,
            select: { [Self.running($0)] },
            transform: { $0.double(0) == 1 }
        )
        return found?.first
    }

    /// When the conversation was last changed, by whichever process.
    func lastChange(of conversationID: String, in store: AntigravityStore) -> Date? {
        let found = try? rows(
            in: store, where: "conversation_id", equals: conversationID,
            select: { [$0.contains("last_modified_time") ? Self.seconds("last_modified_time") : "NULL"] },
            transform: { $0.double(0) }
        )
        return found?.first.flatMap(\.self).map { Date(timeIntervalSince1970: $0) }
    }

    private static func seconds(_ column: String) -> String {
        "CASE WHEN \(column) >= '1971' THEN (julianday(\(column)) - 2440587.5) * 86400.0 END"
    }

    private static func running(_ columns: Set<String>) -> String {
        let status = columns.contains("status")
            ? "coalesce(status, '') IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_BUSY', "
                + "'CASCADE_RUN_STATUS_CANCELING')"
            : "0"
        // Set while background work, such as a sub-agent, is outstanding.
        let busy = columns.contains("not_fully_idle") ? "coalesce(not_fully_idle, 0) IN (1, '1', 'true')" : "0"
        return "(\(status) OR \(busy))"
    }

    private func rows<Value>(
        in store: AntigravityStore,
        where column: String,
        equals value: String,
        select: (Set<String>) -> [String],
        transform: (SQLiteDatabase.Row) -> Value
    ) throws -> [Value] {
        let database = try SQLiteDatabase(readingFrom: store.summariesDatabase(in: gemini))
        let columns = try Self.columns(of: database)
        guard columns.contains(column) else { return [] }
        return try database.rows(
            "SELECT \(select(columns).joined(separator: ", ")) FROM conversation_summaries WHERE \(column) = ?",
            [value], transform
        )
    }

    private static func columns(of database: SQLiteDatabase) throws -> Set<String> {
        Set(try database.rows("PRAGMA table_info(conversation_summaries)") { $0.string(1) ?? "" })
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
            isAutomated: entry.isAutomated,
            // Projects the user created have a UUID. Everything else shares `default-cli-project` or
            // `outside-of-project`.
            isInOwnProject: entry.project.flatMap(UUID.init(uuidString:)) != nil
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
        let columns = try Self.columns(of: database)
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
                   \(Self.seconds(modified)),
                   \(temporary),
                   \(hidden),
                   \(steps),
                   \(column("project_id", or: "''"))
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
                        updated: row.double(5), isAutomated: row.double(6) == 1, project: row.string(9)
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
