import Foundation

/// What a directory's `.git` entry is.
enum GitEntry: Equatable {
    /// A repository of its own.
    case directory
    /// A link to a Git directory elsewhere, with the file's contents.
    case file(String)
}

/// The only file system access project resolution needs.
protocol ProjectFileSystem: Sendable {
    /// `nil` when `directory` does not exist or has no `.git`.
    func gitEntry(in directory: String) -> GitEntry?
}

struct LocalFileSystem: ProjectFileSystem {
    func gitEntry(in directory: String) -> GitEntry? {
        let path = (directory as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue { return .directory }
        // An unreadable link still marks the root of a checkout.
        return .file((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
    }
}
