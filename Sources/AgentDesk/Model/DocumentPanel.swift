import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// How a file is shown in the side panel.
nonisolated enum DocumentKind: Equatable, Sendable {
    case markdown
    case source
    case html
    case pdf
    /// Images, Office documents, sound and film, as Finder's preview shows them.
    case preview
    /// Programs, archives and the like.
    case unsupported

    static let maximumTextSize = 4 * 1024 * 1024

    init(of url: URL) {
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        if ["md", "markdown", "mdown", "mdx"].contains(url.pathExtension.lowercased()) {
            self = .markdown
        } else if type.conforms(to: .html) {
            self = .html
        } else if type.conforms(to: .pdf) {
            self = .pdf
        } else if Self.previewed.contains(where: type.conforms) {
            self = .preview
        } else if type.conforms(to: .text) || Self.looksLikeText(url) {
            // Many names of text files are unknown to the system, and `.ts` is a film to it.
            self = .source
        } else {
            self = type.conforms(to: .audiovisualContent) ? .preview : .unsupported
        }
    }

    // `.text` covers RTF, and `.compositeContent` Office and iWork documents.
    private static let previewed: [UTType] = [
        .image, .rtf, .rtfd, .compositeContent, .spreadsheet, .presentation, .epub,
    ]

    private static func looksLikeText(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        let start = (try? file.read(upToCount: 4096)) ?? Data()
        return !start.contains(0)
    }
}

/// The files opened from one conversation and what the side panel currently shows of them.
@Observable
final class DocumentPanel {
    struct Document: Identifiable, Equatable {
        var path: String
        var line: Int?
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
        var url: URL { URL(filePath: path) }
    }

    enum Content: Equatable {
        case loading
        case text(String, isMarkdown: Bool)
        case html
        case pdf
        case preview
        /// - Parameter canOpen: Whether another application might do better.
        case unavailable(String, canOpen: Bool)
    }

    /// Most recent first.
    private(set) var documents: [Document] = []
    private(set) var current: Document?
    private(set) var kind = DocumentKind.unsupported
    private(set) var content = Content.loading
    /// Grows whenever the file has changed on disk.
    private(set) var version = 0
    /// Shows Markdown and HTML as they are written.
    var showsSource = false
    var isPresented = false

    private nonisolated struct Stamp: Equatable, Sendable {
        var modified: Date?
        var size: Int?
    }

    func open(_ path: String, line: Int? = nil) {
        let document = Document(path: path, line: line)
        documents.removeAll { $0.path == path }
        documents.insert(document, at: 0)
        documents = Array(documents.prefix(20))
        current = document
        // A line number refers to the source.
        showsSource = line != nil
        isPresented = true
    }

    /// What `watch` depends on.
    struct Request: Hashable {
        var panel: ObjectIdentifier
        var path: String?
        var showsSource: Bool
    }

    var request: Request { Request(panel: ObjectIdentifier(self), path: current?.path, showsSource: showsSource) }

    /// Reads the file, and again whenever it changes: agents edit what the user is looking at. Runs
    /// for as long as the panel is on screen.
    func watch() async {
        guard let url = current?.url else { return }
        let request = request
        content = .loading
        var last: Stamp?
        while !Task.isCancelled {
            let (stamp, result) = await Task.detached { [last, showsSource = request.showsSource] in
                let stamp = Self.stamp(of: url)
                return (stamp, stamp == last ? nil : Self.read(url, stamp: stamp, showsSource: showsSource))
            }.value
            guard !Task.isCancelled, request == self.request else { return }
            if let (kind, content) = result {
                self.kind = kind
                self.content = content
                version += 1
            }
            last = stamp
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private nonisolated static func stamp(of url: URL) -> Stamp {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return Stamp(modified: attributes?[.modificationDate] as? Date, size: attributes?[.size] as? Int)
    }

    private nonisolated static func read(_ url: URL, stamp: Stamp, showsSource: Bool) -> (DocumentKind, Content) {
        guard stamp.size != nil else { return (.unsupported, .unavailable("找不到这个文件", canOpen: false)) }
        let kind = DocumentKind(of: url)
        switch kind {
        case .pdf: return (kind, .pdf)
        case .preview: return (kind, .preview)
        case .unsupported: return (kind, .unavailable("无法预览这种文件", canOpen: false))
        case .html where !showsSource: return (kind, .html)
        case .html, .markdown, .source: break
        }
        guard (stamp.size ?? 0) <= DocumentKind.maximumTextSize else {
            return (kind, .unavailable("文件太大，无法在这里显示", canOpen: true))
        }
        guard let data = try? Data(contentsOf: url) else {
            return (kind, .unavailable("无法读取这个文件", canOpen: false))
        }
        return (kind, .text(text(of: data), isMarkdown: kind == .markdown && !showsSource))
    }

    nonisolated static func text(of data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        // Older Chinese and UTF-16 files.
        var converted: NSString?
        NSString.stringEncoding(for: data, convertedString: &converted, usedLossyConversion: nil)
        return converted.map { $0 as String } ?? String(decoding: data, as: UTF8.self)
    }
}
