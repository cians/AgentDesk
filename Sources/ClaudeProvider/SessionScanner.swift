import AgentCore
import Foundation

/// Reads the sidebar fields of one session file from its two ends; files can be hundreds of MB.
enum SessionScanner {
    static let chunkSize = 128 * 1024
    /// How far either end is read when the first chunk lacks the prompt or the last reply.
    static let extendedSize = 2 * 1024 * 1024

    private struct Head {
        var directory: String?
        var relocatedDirectory: String?
        var createdAt: Date?
        var origin: String?
        var customTitle: String?
        var aiTitle: String?
        var prompt: TypedPrompt?
        var command: TypedPrompt?
        var hasReply = false
    }

    struct Tail {
        var customTitle: String?
        var aiTitle: String?
        var relocatedDirectory: String?
        var lastPrompt: String?
        var updatedAt: Date?
        var modelID: String?
        var effort: String?
    }

    /// `nil` for files without a typed prompt, which the clients do not list either.
    static func summary(of url: URL, size: Int, modified: Date) -> SessionSummary? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }

        var length = chunkSize
        var data = (try? file.read(upToCount: length)) ?? Data()
        var head = scanHead(data)
        if head.prompt == nil, size > length {
            length = extendedSize
            try? file.seek(toOffset: 0)
            data = (try? file.read(upToCount: length)) ?? data
            head = scanHead(data)
        }
        var tail = size > chunkSize ? readTail(file, size: size, length: chunkSize) : scanTail(data)
        // Bookkeeping records appended after the last reply can fill the whole chunk.
        if tail.modelID == nil, size > chunkSize {
            tail = readTail(file, size: size, length: extendedSize)
        }

        // A first prompt beyond the head, e.g. after a huge attachment, still leaves `last-prompt`.
        let prompt = head.prompt?.text
            ?? (head.hasReply ? head.command?.text : nil)
            ?? (size > length ? tail.lastPrompt : nil)
        guard let prompt else { return nil }
        let title = [tail.customTitle, head.customTitle, tail.aiTitle, head.aiTitle, prompt]
            .lazy.compactMap { $0?.asSessionTitle() }.first { !$0.isEmpty }

        return SessionSummary(
            key: SessionKey(.claude, url.deletingPathExtension().lastPathComponent),
            title: title ?? "图片对话",
            directory: tail.relocatedDirectory ?? head.relocatedDirectory ?? head.directory,
            createdAt: head.createdAt,
            updatedAt: tail.updatedAt ?? modified,
            modelID: tail.modelID,
            effort: tail.effort.map { ReasoningEffort(rawValue: $0) },
            origin: head.origin,
            isAutomated: head.origin?.hasPrefix("sdk") == true
        )
    }

    /// The title the client currently stores for a session, if it named it at all.
    static func storedTitle(of url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return nil }
        let tail = readTail(file, size: Int(size), length: chunkSize)
        return (tail.customTitle ?? tail.aiTitle)?.asSessionTitle()
    }

    /// The time of the newest message. The file's own date also moves with bookkeeping records.
    static func lastMessageDate(of url: URL) -> Date? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let size = (try? file.seekToEnd()).map({ Int($0) }) else { return nil }
        return readTail(file, size: size, length: chunkSize).updatedAt
            ?? (size > chunkSize ? readTail(file, size: size, length: extendedSize).updatedAt : nil)
    }

    private static func readTail(_ file: FileHandle, size: Int, length: Int) -> Tail {
        let offset = max(0, size - length)
        try? file.seek(toOffset: UInt64(offset))
        var data = (try? file.read(upToCount: length)) ?? Data()
        if offset > 0, let newline = data.firstIndex(of: 0x0A) { data = data[(newline + 1)...] }
        return scanTail(data)
    }

    private static func scanHead(_ data: Data) -> Head {
        var head = Head()
        var promptParent: String?
        for line in data.jsonLines {
            let isUser = line.containsBytes(#""type":"user""#)
            let wanted = isUser
                || head.directory == nil && line.containsBytes(#""cwd""#)
                || !head.hasReply && line.containsBytes(#""type":"assistant""#)
                || line.containsBytes(#""custom-title""#)
                || line.containsBytes(#""ai-title""#)
                || line.containsBytes(#""relocated""#)
            guard wanted, let record = try? JSON(parsing: line) else { continue }

            head.directory = head.directory ?? record["cwd"].string
            head.createdAt = head.createdAt ?? ClaudeTimestamp.date(record["timestamp"])
            head.origin = head.origin ?? record["entrypoint"].string
            switch record["type"].string {
            case "custom-title": head.customTitle = record["customTitle"].string
            case "ai-title": head.aiTitle = record["aiTitle"].string
            case "relocated": head.relocatedDirectory = record["relocatedCwd"].string
            case "assistant":
                if record["message"]["model"].string != "<synthetic>" { head.hasReply = true }
            case "user":
                guard let prompt = TypedPrompt(record: record) else { continue }
                if prompt.isCommand {
                    head.command = head.command ?? prompt
                } else if head.prompt == nil || record["parentUuid"].string == promptParent {
                    // A later prompt after the same record replaces a rewound one.
                    head.prompt = prompt
                    promptParent = record["parentUuid"].string
                }
            default: break
            }
        }
        return head
    }

    private static func scanTail(_ data: Data) -> Tail {
        var tail = Tail()
        for line in Array(data.jsonLines).reversed() {
            let wanted = tail.customTitle == nil && line.containsBytes(#""custom-title""#)
                || tail.aiTitle == nil && line.containsBytes(#""ai-title""#)
                || tail.relocatedDirectory == nil && line.containsBytes(#""relocated""#)
                || tail.lastPrompt == nil && line.containsBytes(#""last-prompt""#)
                || tail.modelID == nil && line.containsBytes(#""type":"assistant""#)
                || tail.updatedAt == nil
                    && (line.containsBytes(#""type":"user""#) || line.containsBytes(#""type":"assistant""#))
            guard wanted, let record = try? JSON(parsing: line) else { continue }

            switch record["type"].string {
            case "custom-title": tail.customTitle = tail.customTitle ?? record["customTitle"].string
            case "ai-title": tail.aiTitle = tail.aiTitle ?? record["aiTitle"].string
            case "relocated": tail.relocatedDirectory = tail.relocatedDirectory ?? record["relocatedCwd"].string
            case "last-prompt": tail.lastPrompt = tail.lastPrompt ?? record["lastPrompt"].string
            case "user":
                tail.updatedAt = tail.updatedAt ?? ClaudeTimestamp.date(record["timestamp"])
            case "assistant":
                tail.updatedAt = tail.updatedAt ?? ClaudeTimestamp.date(record["timestamp"])
                let model = record["message"]["model"].string
                if tail.modelID == nil, model != "<synthetic>", record["isSidechain"].bool != true {
                    tail.modelID = model
                    tail.effort = record["effort"].string
                }
            default: break
            }
        }
        return tail
    }
}
