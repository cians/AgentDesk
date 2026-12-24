import AgentCore
import AppKit
import Foundation
import UniformTypeIdentifiers

/// What the user is typing.
struct Draft: Equatable {
    var text = ""
    var attachments: [Attachment] = []

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
    }

    var input: UserInput {
        UserInput(text: text.trimmingCharacters(in: .whitespacesAndNewlines), attachments: attachments)
    }

    /// Puts messages that were not sent in front of what is being typed.
    mutating func prepend(_ inputs: [UserInput]) {
        text = (inputs.map(\.text) + [text]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments = inputs.flatMap(\.attachments) + attachments
    }

    mutating func attach(_ urls: [URL]) {
        for url in urls where !attachments.contains(where: { $0.path == url.path }) {
            let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
            attachments.append(
                Attachment(kind: isImage ? .image : .file, name: url.lastPathComponent, path: url.path)
            )
        }
    }

    /// Stores an image from the pasteboard as a PNG file and attaches it.
    mutating func attach(pastedImage image: NSImage, in directory: URL) {
        guard let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { return }
        let file = directory.appending(path: "\(UUID().uuidString.lowercased()).png")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try png.write(to: file)
        } catch {
            return
        }
        attachments.append(Attachment(kind: .image, name: "粘贴的图片.png", path: file.path))
    }
}
