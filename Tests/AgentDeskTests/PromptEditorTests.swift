import AppKit
import Testing
@testable import AgentDesk

@MainActor
@Suite struct PromptEditorTests {
    private let view = PromptTextView(usingTextLayoutManager: true)
    /// Never the user's own.
    private let pasteboard = NSPasteboard.withUniqueName()

    init() {
        // Menus are not validated without an application.
        _ = NSApplication.shared
        view.isRichText = false
        view.pasteboard = pasteboard
    }

    /// What AppKit does before it runs a menu item or its key equivalent.
    private func canPaste() -> Bool {
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        item.target = view
        menu.update()
        return item.isEnabled
    }

    private func image() -> NSImage {
        NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
    }

    @Test(arguments: [NSPasteboard.PasteboardType.png, .tiff])
    func imagesCanBePasted(type: NSPasteboard.PasteboardType) throws {
        defer { pasteboard.releaseGlobally() }
        var pasted: [NSImage] = []
        view.onPasteImage = { pasted.append($0) }
        let tiff = try #require(image().tiffRepresentation)
        let data = type == .tiff ? tiff : NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        pasteboard.clearContents()
        pasteboard.setData(data, forType: type)

        #expect(canPaste())
        view.paste(nil)
        #expect(pasted.count == 1)
        #expect(view.string.isEmpty)
    }

    @Test func filesCanBePasted() {
        defer { pasteboard.releaseGlobally() }
        var pasted: [URL] = []
        view.onPasteFiles = { pasted = $0 }
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(filePath: "/tmp/a.png") as NSURL])

        #expect(canPaste())
        view.paste(nil)
        #expect(pasted.map(\.path) == ["/tmp/a.png"])
    }

    /// Office programs add a picture of the text they copy.
    @Test func textWinsOverAnImageOfIt() {
        defer { pasteboard.releaseGlobally() }
        var pasted = 0
        view.onPasteImage = { _ in pasted += 1 }
        pasteboard.clearContents()
        pasteboard.setString("text", forType: .string)
        pasteboard.setData(image().tiffRepresentation, forType: .tiff)
        view.paste(nil)
        #expect(pasted == 0)
    }
}
