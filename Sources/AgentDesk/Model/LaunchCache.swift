import AgentCore
import Foundation

/// The last known sessions and models, shown immediately at launch while the clients are queried.
nonisolated struct LaunchCache: Codable, Sendable {
    var sessions: [ProviderID: [SessionSummary]] = [:]
    var models: [ProviderID: [ModelInfo]] = [:]

    static func load(from file: URL) -> LaunchCache {
        guard let data = try? Data(contentsOf: file),
              let cache = try? JSONDecoder().decode(LaunchCache.self, from: data)
        else { return LaunchCache() }
        return cache
    }

    func save(to file: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: file, options: .atomic)
    }
}
