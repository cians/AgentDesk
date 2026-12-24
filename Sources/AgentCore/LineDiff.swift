import Foundation

extension FileChange {
    /// Computes a unified diff between two versions of a file.
    /// `old == nil` means the file is created, `new == nil` that it is deleted.
    /// - Parameter startLine: 1-based line of `old`'s first line in the file, for snippet edits.
    public static func comparing(path: String, old: String?, new: String?, startLine: Int = 1) -> FileChange {
        let oldLines = old.map(splitLines) ?? []
        let newLines = new.map(splitLines) ?? []
        let kind: Kind = old == nil ? .add : new == nil ? .delete : .update
        let script = editScript(from: oldLines, to: newLines)
        return FileChange(
            path: path,
            kind: kind,
            diff: renderHunks(script, oldLines: oldLines, newLines: newLines, startLine: startLine),
            additions: script.count { if case .insert = $0 { true } else { false } },
            deletions: script.count { if case .delete = $0 { true } else { false } }
        )
    }

    private enum Edit {
        case keep(old: Int, new: Int)
        case delete(old: Int)
        case insert(new: Int)

        var isChange: Bool { if case .keep = self { false } else { true } }
    }

    private static func splitLines(_ text: String) -> [Substring] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    private static func editScript(from old: [Substring], to new: [Substring]) -> [Edit] {
        var prefix = 0
        while prefix < min(old.count, new.count), old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, new.count) - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }

        var script = (0..<prefix).map { Edit.keep(old: $0, new: $0) }
        let oldMiddle = old[prefix..<(old.count - suffix)]
        let newMiddle = new[prefix..<(new.count - suffix)]
        // Myers is quadratic on unrelated input; beyond this size show a plain replacement.
        if oldMiddle.count * newMiddle.count > 4_000_000 {
            script += oldMiddle.indices.map { .delete(old: $0) }
            script += newMiddle.indices.map { .insert(new: $0) }
        } else {
            let difference = Array(newMiddle).difference(from: Array(oldMiddle))
            var removed = Set<Int>()
            var inserted = Set<Int>()
            for change in difference {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset + prefix)
                case .insert(let offset, _, _): inserted.insert(offset + prefix)
                }
            }
            var oldIndex = prefix
            var newIndex = prefix
            while oldIndex < oldMiddle.endIndex || newIndex < newMiddle.endIndex {
                if removed.contains(oldIndex) {
                    script.append(.delete(old: oldIndex))
                    oldIndex += 1
                } else if inserted.contains(newIndex) {
                    script.append(.insert(new: newIndex))
                    newIndex += 1
                } else {
                    script.append(.keep(old: oldIndex, new: newIndex))
                    oldIndex += 1
                    newIndex += 1
                }
            }
        }
        script += (0..<suffix).map { .keep(old: old.count - suffix + $0, new: new.count - suffix + $0) }
        return script
    }

    private static func renderHunks(
        _ script: [Edit], oldLines: [Substring], newLines: [Substring], startLine: Int, context: Int = 3
    ) -> String {
        let changes = script.indices.filter { script[$0].isChange }
        guard let first = changes.first else { return "" }

        var ranges: [Range<Int>] = []
        var current = max(0, first - context)..<min(script.count, first + context + 1)
        for change in changes.dropFirst() {
            let lower = max(0, change - context)
            let upper = min(script.count, change + context + 1)
            if lower <= current.upperBound {
                current = current.lowerBound..<upper
            } else {
                ranges.append(current)
                current = lower..<upper
            }
        }
        ranges.append(current)

        // Lines of each version consumed before the hunk being rendered.
        var oldBefore = 0
        var newBefore = 0
        var position = 0
        var output: [String] = []
        func advance(over edits: ArraySlice<Edit>) -> (old: Int, new: Int) {
            edits.reduce(into: (old: 0, new: 0)) { counts, edit in
                switch edit {
                case .keep: counts.old += 1; counts.new += 1
                case .delete: counts.old += 1
                case .insert: counts.new += 1
                }
            }
        }
        for range in ranges {
            let skipped = advance(over: script[position..<range.lowerBound])
            oldBefore += skipped.old
            newBefore += skipped.new
            let size = advance(over: script[range])
            // Unified diff convention: an empty side is anchored to the line before it.
            let oldStart = size.old == 0 ? oldBefore + startLine - 1 : oldBefore + startLine
            let newStart = size.new == 0 ? newBefore + startLine - 1 : newBefore + startLine
            output.append("@@ -\(oldStart),\(size.old) +\(newStart),\(size.new) @@")
            for edit in script[range] {
                switch edit {
                case .keep(let old, _): output.append(" \(oldLines[old])")
                case .delete(let old): output.append("-\(oldLines[old])")
                case .insert(let new): output.append("+\(newLines[new])")
                }
            }
            oldBefore += size.old
            newBefore += size.new
            position = range.upperBound
        }
        return output.joined(separator: "\n")
    }
}
