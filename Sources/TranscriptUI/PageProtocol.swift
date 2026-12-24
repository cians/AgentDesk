import AgentCore
import Foundation

/// A complete transcript, as the page receives it.
struct PageSnapshot: Encodable {
    var generation: Int
    var sessionID: String?
    var workingDirectory: String?
    var home: String
    var runningSince: Date?
    var items: [TranscriptItem]
}

/// Changes to the transcript the page already has.
struct PageUpdate: Encodable {
    struct Running: Encodable {
        var since: Date?
    }

    enum Operation: Encodable {
        case upsert(TranscriptItem)
        case append(id: String, delta: String)

        private enum CodingKeys: String, CodingKey { case op, item, id, delta }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .upsert(let item):
                try container.encode("upsert", forKey: .op)
                try container.encode(item, forKey: .item)
            case .append(let id, let delta):
                try container.encode("append", forKey: .op)
                try container.encode(id, forKey: .id)
                try container.encode(delta, forKey: .delta)
            }
        }
    }

    var generation: Int
    var operations: [Operation]
    /// Present only when the running state changed.
    var running: Running?
}

/// What changed since the last update, one entry per item in the order first touched.
struct PendingChanges {
    private enum Change {
        case replace
        case append(String)
    }

    private var order: [String] = []
    private var changes: [String: Change] = [:]
    var runningChanged = false

    var isEmpty: Bool { order.isEmpty && !runningChanged }

    mutating func replace(_ id: String) {
        if changes.updateValue(.replace, forKey: id) == nil { order.append(id) }
    }

    mutating func append(_ delta: String, to id: String) {
        switch changes[id] {
        case .replace:
            // The whole item is sent anyway, and it already contains the delta.
            break
        case .append(let text):
            changes[id] = .append(text + delta)
        case nil:
            changes[id] = .append(delta)
            order.append(id)
        }
    }

    func operations(in buffer: TranscriptBuffer) -> [PageUpdate.Operation] {
        order.compactMap { id in
            switch changes[id] {
            case .replace: buffer[id].map { .upsert($0) }
            case .append(let delta): .append(id: id, delta: delta)
            case nil: nil
            }
        }
    }
}

/// A message from the page. Everything is validated: the page shows untrusted content.
enum PageMessage: Equatable {
    case ready
    case openURL(URL)
    case openFile(path: String, line: Int?)
    case openSubagent(id: String)
    case copy(String)

    private static let linkSchemes: Set<String> = ["http", "https", "mailto"]
    private static let maximumReferenceLength = 8_192

    init?(body: Any) {
        guard let fields = body as? [String: Any], let type = fields["type"] as? String else { return nil }
        switch type {
        case "ready":
            self = .ready
        case "openURL":
            guard let text = fields["url"] as? String, text.utf8.count <= Self.maximumReferenceLength,
                  let url = URL(string: text), let scheme = url.scheme?.lowercased(),
                  Self.linkSchemes.contains(scheme), scheme == "mailto" || url.host() != nil
            else { return nil }
            self = .openURL(url)
        case "openFile":
            guard let path = fields["path"] as? String, !path.isEmpty, !path.contains("\0"),
                  path.utf8.count <= Self.maximumReferenceLength
            else { return nil }
            let line = (fields["line"] as? NSNumber)?.intValue
            self = .openFile(path: path, line: line.flatMap { $0 > 0 ? $0 : nil })
        case "openSubagent":
            guard let id = fields["id"] as? String, !id.isEmpty, id.utf8.count <= Self.maximumReferenceLength
            else { return nil }
            self = .openSubagent(id: id)
        case "copy":
            guard let text = fields["text"] as? String else { return nil }
            self = .copy(text)
        default:
            return nil
        }
    }

    /// Resolves `~` and paths relative to the session's directory. `nil` when that is unknown.
    static func absolutePath(_ path: String, in directory: String?) -> String? {
        var full = path
        if path == "~" || path.hasPrefix("~/") {
            full = NSHomeDirectory() + path.dropFirst()
        } else if !path.hasPrefix("/") {
            guard let directory else { return nil }
            full = directory + "/" + path
        }
        return URL(filePath: full).standardizedFileURL.path(percentEncoded: false)
    }
}
