import Foundation

/// Locations AgentDesk writes to.
nonisolated struct AppPaths: Sendable {
    let support: URL
    let caches: URL

    /// - Parameter root: Overrides both locations; used by automated UI checks so that they never
    ///   touch the user's real data.
    init(root: URL? = nil) {
        if let root {
            support = root.appending(path: "Support")
            caches = root.appending(path: "Caches")
        } else {
            support = .applicationSupportDirectory.appending(path: "AgentDesk")
            caches = .cachesDirectory.appending(path: "AgentDesk")
        }
    }

    var library: URL { support.appending(path: "library.json") }
    var api: URL { support.appending(path: "api") }
    var workspaces: URL { support.appending(path: "Workspaces") }
    var pastedImages: URL { caches.appending(path: "Pasted Images") }
    var snapshotCache: URL { caches.appending(path: "snapshot.json") }

    /// Creates a scratch directory for a session without a project.
    func makeWorkspace(now: Date = .now) throws -> URL {
        let day = now.formatted(.iso8601.year().month().day())
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let directory = workspaces.appending(path: "\(day)-\(suffix)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
