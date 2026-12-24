import AgentCore
import Foundation

/// Turns the paths a model writes into physical paths, so that permission checks and file access
/// agree on what is meant.
enum PathResolver {
    /// Resolves `~`, `.`, `..` and every symbolic link, the way the kernel would. Components that
    /// do not exist yet are kept, and dangling links are followed to where they would write.
    static func resolve(_ path: String, relativeTo base: String) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded : "\(base)/\(expanded)"
        var pending = components(of: absolute)
        var resolved: [String] = []
        var links = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component == "." { continue }
            if component == ".." {
                _ = resolved.popLast()
                continue
            }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) else {
                resolved.append(component)
                continue
            }
            links += 1
            guard links <= 32 else { throw ToolFailure("Too many symbolic links: \(path)") }
            if target.hasPrefix("/") { resolved = [] }
            pending = components(of: target) + pending
        }
        return "/" + resolved.joined(separator: "/")
    }

    static func contains(_ directory: String, _ path: String) -> Bool {
        path == directory || path.hasPrefix(directory.hasSuffix("/") ? directory : directory + "/")
    }

    /// `path` relative to `directory` when inside it, otherwise abbreviated with `~`.
    static func display(_ path: String, in directory: String) -> String {
        if path == directory { return "." }
        return contains(directory, path) ? String(path.dropFirst(directory.count + 1)) : path.abbreviatingHome
    }

    private static func components(of path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }
}

/// A tool could not do what was asked. The message goes to the model, so it is in English.
struct ToolFailure: Error, Equatable {
    var message: String

    init(_ message: String) {
        self.message = message
    }
}
