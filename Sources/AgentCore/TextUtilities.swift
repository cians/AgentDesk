import Foundation

extension StringProtocol {
    /// Lines without their terminators; an empty last line means the text ends with a newline.
    /// Swift treats CRLF as one character, so splitting at "\n" alone leaves Windows files whole.
    public var textLines: [SubSequence] {
        split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
    }
}

extension String {
    /// Keeps the head and tail of long tool output so transcripts stay responsive.
    public func clippedForDisplay(limit: Int = 32_000) -> String {
        guard utf8.count > limit else { return self }
        let head = prefix(limit * 3 / 4)
        let tail = suffix(limit / 4)
        guard head.count + tail.count < count else { return self }
        return "\(head)\n\n…（已省略 \(count - head.count - tail.count) 个字符）…\n\n\(tail)"
    }

    /// A single-line session title derived from a prompt.
    public func asSessionTitle(limit: Int = 60) -> String {
        let firstLine = split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard firstLine.count > limit else { return firstLine }
        return firstLine.prefix(limit).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Replaces the home directory prefix with `~`.
    public var abbreviatingHome: String { (self as NSString).abbreviatingWithTildeInPath }
}
