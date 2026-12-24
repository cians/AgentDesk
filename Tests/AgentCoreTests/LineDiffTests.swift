import AgentCore
import Testing

struct LineDiffTests {
    @Test func createdFileIsAllAdditions() {
        let change = FileChange.comparing(path: "a.txt", old: nil, new: "one\ntwo\n")
        #expect(change.kind == .add)
        #expect(change.additions == 2)
        #expect(change.deletions == 0)
        #expect(change.diff == "@@ -0,0 +1,2 @@\n+one\n+two")
    }

    @Test func updateKeepsThreeLinesOfContext() {
        let old = (1...10).map { "line \($0)" }.joined(separator: "\n")
        let new = old.replacingOccurrences(of: "line 5", with: "LINE 5")
        let change = FileChange.comparing(path: "a.txt", old: old, new: new)
        #expect(change.kind == .update)
        #expect(change.diff == """
            @@ -2,7 +2,7 @@
             line 2
             line 3
             line 4
            -line 5
            +LINE 5
             line 6
             line 7
             line 8
            """)
    }

    @Test func distantChangesProduceSeparateHunksWithCorrectNumbers() {
        let old = (1...40).map { "l\($0)" }.joined(separator: "\n")
        let new = old
            .replacingOccurrences(of: "l2\n", with: "l2\nextra\n")
            .replacingOccurrences(of: "l35", with: "L35")
        let change = FileChange.comparing(path: "a.txt", old: old, new: new)
        let headers = change.diff.split(separator: "\n").filter { $0.hasPrefix("@@") }
        #expect(headers == ["@@ -1,5 +1,6 @@", "@@ -32,7 +33,7 @@"])
        #expect(change.additions == 2)
        #expect(change.deletions == 1)
    }

    @Test func snippetEditsHonourStartLine() {
        let change = FileChange.comparing(path: "a.txt", old: "x", new: "y", startLine: 100)
        #expect(change.diff == "@@ -100,1 +100,1 @@\n-x\n+y")
    }

    @Test func identicalContentHasNoDiff() {
        #expect(FileChange.comparing(path: "a", old: "same", new: "same").diff.isEmpty)
    }

    @Test func unifiedDiffInitialiserDropsHeadersAndCounts() {
        let change = FileChange(path: "a", kind: .update, unifiedDiff: """
            diff --git a/a b/a
            --- a/a
            +++ b/a
            @@ -1 +1,2 @@
            -old
            +new
            +more

            """)
        #expect(change.additions == 2)
        #expect(change.deletions == 1)
        #expect(change.diff == "@@ -1 +1,2 @@\n-old\n+new\n+more")
    }

    @Test func windowsLineEndingsAreLineEndings() {
        let change = FileChange.comparing(path: "a", old: "one\r\ntwo\r\n", new: "one\r\n2\r\n")
        #expect((change.additions, change.deletions) == (1, 1))
        #expect(FileChange(path: "a", kind: .update, unifiedDiff: "@@ -1 +1 @@\r\n-a\r\n+b\r\n").additions == 1)
    }
}
