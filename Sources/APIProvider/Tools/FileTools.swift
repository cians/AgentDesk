import AgentCore
import Foundation

enum FileTools {
    static let lineLimit = 2_000
    static let byteLimit = 100_000
    private static let entryLimit = 1_000
    private static let editableSizeLimit = 10_000_000

    // MARK: Reading

    static func read(_ path: String, offset: Int?, limit: Int?) throws -> String {
        let data = try contents(of: path, options: .mappedIfSafe)
        guard !isBinary(data) else { throw ToolFailure("This is a binary file and cannot be shown as text.") }
        guard !data.isEmpty else { return "(empty file)" }

        let first = max(1, offset ?? 1)
        let count = min(lineLimit, max(1, limit ?? lineLimit))
        var output = ""
        var number = 0
        var shown = 0
        var rest = data[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: UInt8(ascii: "\n")) ?? rest.endIndex
            var line = rest[rest.startIndex..<end]
            rest = end < rest.endIndex ? rest[(end + 1)...] : rest[end...]
            number += 1
            guard number >= first else { continue }
            if shown == count || output.utf8.count >= byteLimit {
                return output + "(more lines follow; continue with offset \(number))\n"
            }
            if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
            var text = String(decoding: line.prefix(byteLimit), as: UTF8.self)
            if line.count > byteLimit { text += " …(line truncated)" }
            output += "\(number)\t\(text)\n"
            shown += 1
        }
        return shown > 0 ? output : "(the file has only \(number) lines)"
    }

    static func list(_ path: String) throws -> String {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw ToolFailure("No such directory.")
        }
        guard isDirectory.boolValue else { throw ToolFailure("This is a file, not a directory.") }
        let entries = try FileManager.default.contentsOfDirectory(
            at: URL(filePath: path), includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )
        let names = entries.map { entry in
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let suffix = values?.isSymbolicLink == true ? "@" : values?.isDirectory == true ? "/" : ""
            return entry.lastPathComponent + suffix
        }.sorted()
        guard !names.isEmpty else { return "(empty directory)" }
        var output = names.prefix(entryLimit).joined(separator: "\n")
        if names.count > entryLimit { output += "\n(\(names.count - entryLimit) more entries not shown)" }
        return output
    }

    // MARK: Changing

    /// A change that has been computed but not made, so the user can see it first.
    struct PendingChange: Sendable {
        var path: String
        /// `nil` when the file is created.
        var original: Data?
        var updated: Data
        var change: FileChange

        func apply() throws {
            let current = FileManager.default.fileExists(atPath: path)
                ? try FileTools.contents(of: path) : nil
            guard current == original else {
                throw ToolFailure("The file changed in the meantime. Read it again before editing.")
            }
            let url = URL(filePath: path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            // An atomic write creates a new file, which would lose the executable bit.
            let permissions = try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]
            try updated.write(to: url, options: .atomic)
            if let permissions {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
            }
        }
    }

    static func write(_ path: String, content: String) throws -> PendingChange {
        let original = FileManager.default.fileExists(atPath: path) ? try contents(of: path) : nil
        return pendingChange(path, original: original, updated: content)
    }

    static func edit(_ path: String, old: String, new: String, replaceAll: Bool) throws -> PendingChange {
        let data = try contents(of: path)
        guard data.count <= editableSizeLimit, !isBinary(data),
              let text = String(data: data, encoding: .utf8)
        else { throw ToolFailure("Only UTF-8 text files up to 10 MB can be edited.") }
        guard !old.isEmpty else { throw ToolFailure("old_string must not be empty.") }
        guard old != new else { throw ToolFailure("old_string and new_string are identical.") }

        var old = old
        var new = new
        var count = occurrences(of: old, in: text)
        // Models write "\n" even when the file uses Windows line endings.
        if count == 0, data.contains(UInt8(ascii: "\r")) {
            old = windowsLineEndings(old)
            new = windowsLineEndings(new)
            count = occurrences(of: old, in: text)
        }
        guard count > 0 else {
            throw ToolFailure("old_string was not found. It must match the file exactly, including indentation.")
        }
        guard count == 1 || replaceAll else {
            throw ToolFailure("old_string occurs \(count) times. Add context to make it unique, or set replace_all.")
        }
        return pendingChange(
            path, original: data,
            updated: text.replacingOccurrences(of: old, with: new, options: .literal)
        )
    }

    private static func pendingChange(_ path: String, original: Data?, updated: String) -> PendingChange {
        // The diff splits on "\n", and Swift treats "\r\n" as a single character.
        func normalized(_ text: String) -> String {
            text.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
        }
        return PendingChange(
            path: path,
            original: original,
            updated: Data(updated.utf8),
            change: .comparing(
                path: path, old: original.map { normalized(String(decoding: $0, as: UTF8.self)) },
                new: normalized(updated)
            )
        )
    }

    private static func windowsLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
            .replacingOccurrences(of: "\n", with: "\r\n", options: .literal)
    }

    private static func occurrences(of needle: String, in text: String) -> Int {
        var count = 0
        var start = text.startIndex
        while let match = text.range(of: needle, options: .literal, range: start..<text.endIndex) {
            count += 1
            start = match.upperBound
        }
        return count
    }

    // MARK: Shared

    static func isBinary(_ data: Data) -> Bool { data.prefix(8_000).contains(0) }

    /// Reading a device or a pipe could block for ever, so only regular files are accepted.
    static func contents(of path: String, options: Data.ReadingOptions = []) throws -> Data {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            throw ToolFailure("No such file.")
        }
        switch attributes[.type] as? FileAttributeType {
        case .typeRegular: return try Data(contentsOf: URL(filePath: path), options: options)
        case .typeDirectory: throw ToolFailure("This is a directory, not a file.")
        default: throw ToolFailure("This is not a regular file.")
        }
    }
}
