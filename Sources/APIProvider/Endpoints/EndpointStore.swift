import AgentCore
import Foundation

/// `endpoints.json`. Keys are not part of it.
actor EndpointStore {
    private let file: URL

    init(directory: URL) {
        file = directory.appending(path: "endpoints.json")
    }

    func all() throws -> [APIEndpoint] {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        do {
            return try JSONDecoder().decode([APIEndpoint].self, from: data)
        } catch {
            // Keep the unreadable file for the user instead of overwriting it with the next save.
            let stamp = Int(Date.now.timeIntervalSince1970 * 1_000)
            try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("damaged-\(stamp)"))
            return []
        }
    }

    func upsert(_ endpoint: APIEndpoint) throws {
        var endpoints = try all()
        if let index = endpoints.firstIndex(where: { $0.id == endpoint.id }) {
            endpoints[index] = endpoint
        } else {
            endpoints.append(endpoint)
        }
        try write(endpoints)
    }

    func remove(id: String) throws {
        try write(try all().filter { $0.id != id })
    }

    private func write(_ endpoints: [APIEndpoint]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try encoder.encode(endpoints).write(to: file, options: .atomic)
    }
}
