import Foundation
import Testing
@testable import AgentDesk

struct DocumentPanelTests {
    private func file(_ name: String, _ data: Data = Data("hello".utf8)) throws -> URL {
        let directory = URL.temporaryDirectory.appending(path: "agentdesk-documents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: name)
        try data.write(to: url)
        return url
    }

    @Test(arguments: [
        ("README.md", DocumentKind.markdown), ("page.html", .html), ("Login.swift", .source), ("app.ts", .source),
        ("Dockerfile", .source), ("run.sh", .source), ("table.csv", .source), ("notes.unknown", .source),
        ("letter.rtf", .preview), ("report.docx", .preview), ("table.xlsx", .preview), ("paper.pdf", .pdf),
        ("icon.svg", .preview), ("photo.png", .preview),
    ])
    func kinds(name: String, kind: DocumentKind) throws {
        #expect(DocumentKind(of: try file(name)) == kind)
    }

    @Test func programsAreNotPreviewed() throws {
        #expect(DocumentKind(of: try file("tool", Data([0xCF, 0xFA, 0, 0]))) == .unsupported)
        #expect(DocumentKind(of: try file("archive.zip", Data([0x50, 0x4B, 0, 0]))) == .unsupported)
    }

    @Test func readsOlderEncodings() {
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        let text = "中文内容，用旧的编码保存。"
        #expect(DocumentPanel.text(of: text.data(using: encoding)!) == text)
    }

    @Test func followsChangesOfTheFile() async throws {
        let url = try file("plan.md", Data("# one".utf8))
        let panel = DocumentPanel()
        panel.open(url.path)
        #expect(panel.isPresented)
        let watching = Task { await panel.watch() }
        defer { watching.cancel() }
        await eventually { panel.content == .text("# one", isMarkdown: true) }
        try Data("# one, two".utf8).write(to: url)
        await eventually { panel.content == .text("# one, two", isMarkdown: true) }
        try FileManager.default.removeItem(at: url)
        await eventually { panel.content == .unavailable("找不到这个文件", canOpen: false) }
    }

    @Test func lineNumbersReferToTheSource() throws {
        let panel = DocumentPanel()
        panel.open("/a/plan.md", line: 3)
        #expect(panel.showsSource)
        panel.open("/a/other.md")
        #expect(!panel.showsSource)
        panel.open("/a/plan.md")
        #expect(panel.documents.map(\.name) == ["plan.md", "other.md"])
    }
}
