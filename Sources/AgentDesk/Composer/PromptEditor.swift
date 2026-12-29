import AppKit
import SwiftUI

/// Multi-line prompt field that grows with its content.
///
/// Built on `NSTextView` because Return must confirm an input method's composition before it may
/// send the message, which SwiftUI's text views do not let us distinguish.
struct PromptEditor: NSViewRepresentable {
    enum Key { case submit, cancel, up, down, tab }

    @Binding var text: String
    var placeholder: String
    var font = NSFont.systemFont(ofSize: 14)
    var maximumHeight: CGFloat = 260
    /// Changing the value moves the keyboard focus here.
    var focusToken: AnyHashable?
    /// Returns `true` when the key was handled.
    var onKey: (Key) -> Bool
    var onPasteImage: (NSImage) -> Void
    var onPasteFiles: ([URL]) -> Void


    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = PromptTextView(usingTextLayoutManager: true)
        textView.delegate = context.coordinator
        textView.font = font
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel("消息")

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .none
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? PromptTextView else { return }
        context.coordinator.parent = self
        textView.placeholder = placeholder
        if textView.font != font {
            textView.font = font
            textView.needsDisplay = true
        }
        textView.onPasteImage = onPasteImage
        textView.onPasteFiles = onPasteFiles
        // Replacing the text during composition would abort the input method.
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            textView.needsDisplay = true
        }
        if context.coordinator.focusToken != focusToken {
            context.coordinator.focusToken = focusToken
            // Someone walking through the sidebar with the arrow keys wants to stay there.
            let event = NSApp.currentEvent
            let isBrowsing = event?.type == .keyDown && event?.modifierFlags.contains(.command) == false
                && NSApp.keyWindow?.firstResponder is NSTableView
            if !isBrowsing { Task { textView.window?.makeFirstResponder(textView) } }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let textView = nsView.documentView as? PromptTextView, let width = proposal.width, width > 0,
              width.isFinite
        else { return nil }
        return CGSize(width: width, height: min(textView.height(forWidth: width), maximumHeight))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PromptEditor
        var focusToken: AnyHashable?

        init(_ parent: PromptEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }

        // Input methods consume keys during composition, so commands arriving here are the user's.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let modifiers = NSApp.currentEvent?.modifierFlags ?? []
                if modifiers.contains(.shift) || modifiers.contains(.option) {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                return parent.onKey(.submit)
            case #selector(NSResponder.cancelOperation(_:)): return parent.onKey(.cancel)
            case #selector(NSResponder.moveUp(_:)): return parent.onKey(.up)
            case #selector(NSResponder.moveDown(_:)): return parent.onKey(.down)
            case #selector(NSResponder.insertTab(_:)): return parent.onKey(.tab)
            default: return false
            }
        }
    }
}

final class PromptTextView: NSTextView {
    var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    var onPasteImage: ((NSImage) -> Void)?
    var onPasteFiles: (([URL]) -> Void)?
    var pasteboard = NSPasteboard.general

    func height(forWidth width: CGFloat) -> CGFloat {
        let font = font ?? .systemFont(ofSize: 14)
        let storage = NSTextStorage(string: string.isEmpty ? " " : string, attributes: [.font: font])
        // A trailing newline needs a visible last line.
        if string.hasSuffix("\n") { storage.append(NSAttributedString(string: " ", attributes: [.font: font])) }
        let bounds = storage.boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return ceil(bounds.height) + textContainerInset.height * 2
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        placeholder.draw(
            at: NSPoint(x: 0, y: textContainerInset.height),
            withAttributes: [.font: font ?? .systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor]
        )
    }

    // TextKit 2 draws the text in subviews, so typing alone does not redraw this view and would
    // leave the placeholder behind the text.
    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
    }

    override func paste(_ sender: Any?) {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty {
            onPasteFiles?(urls)
        } else if !hasText, let image = NSImage(pasteboard: pasteboard) {
            onPasteImage?(image)
        } else {
            pasteAsPlainText(sender)
        }
    }

    // A plain text view disables the menu item, and with it ⌘V, while the pasteboard holds no text.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isEditable, hasFilesOrImage { return true }
        return super.validateUserInterfaceItem(item)
    }

    private var hasText: Bool { pasteboard.string(forType: .string)?.isEmpty == false }

    private var hasFilesOrImage: Bool {
        pasteboard.availableType(from: [.fileURL]) != nil || NSImage.canInit(with: pasteboard)
    }

    // Files dropped on the text would otherwise be inserted as paths; the composer handles drops.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }
}
