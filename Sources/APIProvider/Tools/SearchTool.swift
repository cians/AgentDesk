import Foundation

/// Regular-expression search, done in process so that symbolic links are never followed out of
/// the directory the user approved.
enum SearchTool {
    static let matchLimit = 200
    private static let skippedDirectories: Set<String> = [".git", "node_modules", ".build"]
    private static let fileSizeLimit = 5_000_000
    private static let lineLength = 400

    /// - Parameter display: Turns a file path into the form shown to the model.
    static func search(
        _ pattern: String, in root: String, glob: String?, display: (String) -> String
    ) throws -> String {
        let expression: NSRegularExpression
        do {
            expression = try NSRegularExpression(pattern: pattern)
        } catch {
            throw ToolFailure("Invalid regular expression: \(pattern)")
        }
        let filter = try glob.map(Glob.init)

        var matches: [String] = []
        for file in try files(under: root) {
            try Task.checkCancellation()
            let relative = file == root
                ? (file as NSString).lastPathComponent : String(file.dropFirst(root.count + 1))
            guard filter?.matches(relative) != false,
                  let size = try? FileManager.default.attributesOfItem(atPath: file)[.size] as? Int,
                  size <= fileSizeLimit,
                  let data = try? FileTools.contents(of: file, options: .mappedIfSafe),
                  !FileTools.isBinary(data)
            else { continue }
            var number = 0
            for bytes in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
                number += 1
                let line = String(decoding: bytes.last == UInt8(ascii: "\r") ? bytes.dropLast() : bytes, as: UTF8.self)
                let range = NSRange(line.startIndex..., in: line)
                guard expression.firstMatch(in: line, range: range) != nil else { continue }
                guard matches.count < matchLimit else {
                    return matches.joined(separator: "\n") + "\n(more than \(matchLimit) matches; narrow the search)"
                }
                matches.append("\(display(file)):\(number): \(line.prefix(lineLength))")
            }
        }
        return matches.isEmpty ? "No matches." : matches.joined(separator: "\n")
    }

    /// Regular files below `root`, or `root` itself when it is one.
    private static func files(under root: String) throws -> [String] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root, isDirectory: &isDirectory) else {
            throw ToolFailure("No such file or directory.")
        }
        guard isDirectory.boolValue else { return [root] }
        guard let enumerator = FileManager.default.enumerator(atPath: root) else {
            throw ToolFailure("The directory cannot be read.")
        }
        var files: [String] = []
        while let relative = enumerator.nextObject() as? String {
            try Task.checkCancellation()
            let type = enumerator.fileAttributes?[.type] as? FileAttributeType
            if type == .typeDirectory, skippedDirectories.contains((relative as NSString).lastPathComponent) {
                enumerator.skipDescendants()
            } else if type == .typeRegular {
                files.append("\(root)/\(relative)")
            }
        }
        return files.sorted()
    }

    /// A shell-style file pattern. Without a slash it applies to the file name alone.
    struct Glob {
        private let expression: NSRegularExpression
        private let matchesName: Bool

        init(_ pattern: String) throws {
            matchesName = !pattern.contains("/")
            var regex = "^"
            var rest = pattern[...]
            var braces = 0
            while let character = rest.popFirst() {
                switch character {
                case "*" where rest.first == "*":
                    rest.removeFirst()
                    if rest.first == "/" {
                        rest.removeFirst()
                        regex += "(?:.*/)?"
                    } else {
                        regex += ".*"
                    }
                case "*": regex += "[^/]*"
                case "?": regex += "[^/]"
                case "{": braces += 1; regex += "(?:"
                case "}" where braces > 0: braces -= 1; regex += ")"
                case "," where braces > 0: regex += "|"
                default: regex += NSRegularExpression.escapedPattern(for: String(character))
                }
            }
            do {
                expression = try NSRegularExpression(pattern: regex + "$")
            } catch {
                throw ToolFailure("Invalid glob: \(pattern)")
            }
        }

        func matches(_ relativePath: String) -> Bool {
            let subject = matchesName ? (relativePath as NSString).lastPathComponent : relativePath
            return expression.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil
        }
    }
}
