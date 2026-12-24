import Foundation

/// Antigravity keeps the CLI's and the desktop app's conversations apart, and an `agy acp` server
/// can only open conversations of its own store.
enum AntigravityStore: String, CaseIterable, Sendable {
    case cli = "antigravity-cli"
    case desktop = "antigravity"

    var serverArguments: [String] {
        switch self {
        case .cli: ["acp"]
        case .desktop: ["acp", "--app-data-dir", rawValue]
        }
    }

    /// The front end that owns the store, shown next to a session.
    var origin: String {
        switch self {
        case .cli: "agy"
        case .desktop: "Antigravity"
        }
    }

    func summariesDatabase(in gemini: URL) -> URL {
        gemini.appending(path: "\(rawValue)/conversation_summaries.db")
    }

    func conversationFile(_ id: String, in gemini: URL) -> URL {
        gemini.appending(path: "\(rawValue)/conversations/\(id).db")
    }

    /// Undocumented; only used to estimate the context breakdown.
    func transcriptLog(_ id: String, in gemini: URL) -> URL {
        gemini.appending(path: "\(rawValue)/brain/\(id)/.system_generated/logs/transcript.jsonl")
    }
}
