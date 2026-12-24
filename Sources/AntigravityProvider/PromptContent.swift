import AgentCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The content blocks of a `session/prompt`.
enum PromptContent {
    private static let acceptedImages: [UTType] = [.png, .jpeg, .gif, .webP]

    static func blocks(for input: UserInput) throws -> [JSON] {
        var blocks: [JSON] = input.promptText.isEmpty ? [] : [text(input.promptText)]
        for image in input.images {
            let (data, mimeType) = try encode(image)
            blocks.append(["type": "image", "data": data.base64EncodedString(), "mimeType": mimeType])
        }
        return blocks
    }

    static func text(_ text: String) -> JSON {
        ["type": "text", "text": text]
    }

    private static func encode(_ image: Attachment) throws -> (data: Data, mimeType: String) {
        let unreadable = AgentError.requestFailed("无法读取图片：\(image.name)")
        let contents: Data? = if let path = image.path {
            try? Data(contentsOf: URL(filePath: path))
        } else {
            image.dataURL.flatMap { URL(string: $0) }.flatMap { try? Data(contentsOf: $0) }
        }
        // The type comes from the bytes: file names lie often enough.
        guard let contents,
              let source = CGImageSourceCreateWithData(contents as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier)
        else { throw unreadable }
        if acceptedImages.contains(type), let mimeType = type.preferredMIMEType { return (contents, mimeType) }

        let converted = NSMutableData()
        guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let destination = CGImageDestinationCreateWithData(
                  converted, UTType.png.identifier as CFString, 1, nil
              )
        else { throw unreadable }
        CGImageDestinationAddImage(destination, decoded, nil)
        guard CGImageDestinationFinalize(destination) else { throw unreadable }
        return (converted as Data, "image/png")
    }
}
