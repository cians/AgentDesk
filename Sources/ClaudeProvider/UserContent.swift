import AgentCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Builds the `user` message of a turn.
enum UserContent {
    static func message(for input: UserInput, uuid: String) throws -> JSON {
        var blocks: [JSON] = []
        if !input.promptText.isEmpty { blocks.append(["type": "text", "text": input.promptText]) }
        blocks += try input.images.map(imageBlock)
        return [
            "type": "user",
            "uuid": uuid,
            "message": ["role": "user", "content": blocks] as JSON,
            "parent_tool_use_id": JSON.null,
        ]
    }

    private static func imageBlock(_ attachment: Attachment) throws -> JSON {
        guard var data = contents(of: attachment) else {
            throw AgentError.requestFailed("无法读取图片：\(attachment.name)")
        }
        var type = mediaType(of: data)
        if type == nil {
            guard let converted = png(from: data) else {
                throw AgentError.requestFailed("不支持的图片格式：\(attachment.name)")
            }
            data = converted
            type = "image/png"
        }
        let source: JSON = ["type": "base64", "media_type": type, "data": data.base64EncodedString()]
        return ["type": "image", "source": source]
    }

    private static func contents(of attachment: Attachment) -> Data? {
        if let path = attachment.path { return try? Data(contentsOf: URL(filePath: path)) }
        guard let url = attachment.dataURL, let comma = url.firstIndex(of: ",") else { return nil }
        return Data(base64Encoded: String(url[url.index(after: comma)...]))
    }

    /// `nil` for formats the API does not accept.
    private static func mediaType(of data: Data) -> String? {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.starts(with: Array("GIF8".utf8)) { return "image/gif" }
        if data.starts(with: Array("RIFF".utf8)), data.dropFirst(8).starts(with: Array("WEBP".utf8)) {
            return "image/webp"
        }
        return nil
    }

    private static func png(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
