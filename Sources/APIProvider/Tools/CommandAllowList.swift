import Foundation

/// The commands that run without asking in 智能批准 mode: a few read-only programs, without any
/// shell feature that could turn one of them into something else.
enum CommandAllowList {
    private static let programs: Set<String> = ["ls", "cat", "rg", "grep", "git", "pwd", "wc", "head", "tail"]
    private static let gitSubcommands: Set<String> = ["status", "diff", "log", "show"]

    static func permits(_ command: String, in directory: String) -> Bool {
        guard let words = words(of: command), let program = words.first, programs.contains(program)
        else { return false }
        var arguments = words.dropFirst()
        if program == "git" {
            guard let subcommand = arguments.popFirst(), gitSubcommands.contains(subcommand) else { return false }
        }
        return arguments.allSatisfy { argument in
            if argument.hasPrefix("-") {
                // An attached value such as `-f/etc/passwd` would escape the path check below.
                return !argument.contains("/") && !argument.contains("..") && !isRisky(argument, of: program)
            }
            guard let path = try? PathResolver.resolve(argument, relativeTo: directory) else { return false }
            return PathResolver.contains(directory, path)
        }
    }

    /// Options that write files, run other programs or follow links out of the directory.
    private static func isRisky(_ option: String, of program: String) -> Bool {
        let longPrefixes: [String]
        let shortLetters: String
        switch program {
        case "git":
            // Git accepts abbreviated long options.
            longPrefixes = ["--ou", "--ex", "--textc"]
            shortLetters = ""
        case "rg":
            longPrefixes = ["--pre", "--hostname-bin", "--search-zip", "--follow", "--file"]
            shortLetters = "zLf"
        case "grep":
            longPrefixes = ["--file", "--dereference"]
            shortLetters = "fS"
        case "ls":
            longPrefixes = []
            shortLetters = "L"
        default:
            return false
        }
        if option.hasPrefix("--") { return longPrefixes.contains { option.hasPrefix($0) } }
        return option.dropFirst().contains { shortLetters.contains($0) }
    }

    /// Splits a command into words. `nil` when it uses redirection, substitution, expansion,
    /// chaining, pipes, globs or escapes.
    static func words(of command: String) -> [String]? {
        var words: [String] = []
        var word: String?
        var quote: Character?
        for character in command {
            if character.isNewline { return nil }
            if let open = quote {
                if character == open {
                    quote = nil
                } else if open == "\"", "$`\\".contains(character) {
                    return nil
                } else {
                    word?.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                word = word ?? ""
            } else if character == " " || character == "\t" {
                if let finished = word { words.append(finished) }
                word = nil
            } else if ";&|<>$`\\(){}*?[]#".contains(character) {
                return nil
            } else if word == nil, character == "~" || character == "=" {
                return nil
            } else {
                word = (word ?? "") + String(character)
            }
        }
        guard quote == nil else { return nil }
        if let word { words.append(word) }
        return words
    }
}
