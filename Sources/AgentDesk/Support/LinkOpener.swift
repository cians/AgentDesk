import AppKit
import UniformTypeIdentifiers

/// Opens what the user clicks in a transcript. Transcripts are written by models, so a link may
/// point at anything, including programs: nothing here may execute the target.
enum LinkOpener {
    static func open(_ url: URL) {
        guard ["http", "https", "mailto"].contains(url.scheme?.lowercased()) else { return }
        NSWorkspace.shared.open(url)
    }

    static func openFile(at path: String) {
        let url = URL(filePath: path)
        let workspace = NSWorkspace.shared
        guard let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isPackageKey]) else {
            NSSound.beep()
            return
        }
        if values.isDirectory == true {
            // Opening a package may launch it.
            if values.isPackage == true { reveal(url) } else { workspace.open(url) }
            return
        }
        guard let type = values.contentType else { return reveal(url) }
        if type.conforms(to: .text), !type.conforms(to: .html) {
            // Scripts are text as well, but their default application is often a terminal.
            let isScript = type.conforms(to: .script) || FileManager.default.isExecutableFile(atPath: path)
            let editor = isScript ? workspace.urlForApplication(toOpen: .plainText) : workspace.urlForApplication(toOpen: url)
            guard let editor = editor ?? workspace.urlForApplication(toOpen: .plainText) else { return reveal(url) }
            workspace.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else if documentTypes.contains(where: type.conforms) {
            workspace.open(url)
        } else {
            reveal(url)
        }
    }

    private static let documentTypes: [UTType] = [
        .html, .image, .pdf, .audiovisualContent, .rtf, .spreadsheet, .presentation, .epub,
    ]

    private static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
