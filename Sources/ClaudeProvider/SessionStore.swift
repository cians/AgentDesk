import AgentCore
import Foundation

/// Read-only view of `~/.claude/projects`.
actor SessionStore {
    nonisolated let projectsDirectory: URL

    private struct Stamp: Equatable, Sendable {
        var modified: Date
        var size: Int
    }

    private struct File: Sendable {
        var url: URL
        var stamp: Stamp
    }

    private struct Entry: Sendable {
        var stamp: Stamp
        var summary: SessionSummary?
    }

    private var cache: [String: Entry] = [:]
    /// Files read rather than answered from the cache.
    private(set) var scanCount = 0

    init(projectsDirectory: URL) {
        self.projectsDirectory = projectsDirectory
    }

    func sessions() async -> [SessionSummary] {
        let files = sessionFiles()
        let stale = files.filter { cache[$0.url.path]?.stamp != $0.stamp }
        scanCount += stale.count

        let scanned = await withTaskGroup(of: (String, Entry).self) { group in
            var pending = stale.makeIterator()
            func addNext() {
                guard let file = pending.next() else { return }
                group.addTask {
                    let summary = SessionScanner.summary(
                        of: file.url, size: file.stamp.size, modified: file.stamp.modified
                    )
                    return (file.url.path, Entry(stamp: file.stamp, summary: summary))
                }
            }
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount { addNext() }
            var results: [String: Entry] = [:]
            for await (path, entry) in group {
                results[path] = entry
                addNext()
            }
            return results
        }
        cache.merge(scanned) { _, new in new }
        let paths = Set(files.map(\.url.path))
        cache = cache.filter { paths.contains($0.key) }

        // The same ID can exist under two projects; the most recently used one wins.
        var seen = Set<SessionKey>()
        return cache.values.compactMap(\.summary)
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { seen.insert($0.key).inserted }
    }

    /// The transcript file of a session, wherever it was started.
    nonisolated func file(of sessionID: String) -> URL? {
        projectDirectories()
            .map { $0.appending(path: "\(sessionID).jsonl") }
            .compactMap { url in modificationDate(url).map { (url, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    private nonisolated func projectDirectories() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
    }

    private nonisolated func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// One level only: sub-directories hold sub-agent transcripts.
    private func sessionFiles() -> [File] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        return projectDirectories().flatMap { directory in
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys
            )) ?? []
            return contents.compactMap { url -> File? in
                guard url.pathExtension == "jsonl", !url.lastPathComponent.hasPrefix("agent-"),
                      let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                      let modified = values.contentModificationDate, let size = values.fileSize
                else { return nil }
                return File(url: url, stamp: Stamp(modified: modified, size: size))
            }
        }
    }
}
