import AgentCore
import Foundation

extension InlineImage {
    private static let sizeLimit = 20_000_000

    /// Reads an attached image from its file or `data:` URL.
    init(_ attachment: Attachment) throws {
        let data: Data?
        if let path = attachment.path {
            data = try? FileTools.contents(of: path)
        } else {
            data = attachment.dataURL.flatMap { url in
                url.firstIndex(of: ",").flatMap { Data(base64Encoded: String(url[url.index(after: $0)...])) }
            }
        }
        guard let data else { throw AgentError.requestFailed("无法读取图片：\(attachment.name)") }
        guard data.count <= Self.sizeLimit else {
            throw AgentError.requestFailed("图片超过 20 MB：\(attachment.name)")
        }
        guard let mediaType = Self.mediaType(of: data) else {
            throw AgentError.requestFailed("只支持 PNG、JPEG、GIF 和 WebP 图片：\(attachment.name)")
        }
        self.init(mediaType: mediaType, base64: data.base64EncodedString())
    }

    /// Judged by content, because file names lie and services check.
    static func mediaType(of data: Data) -> String? {
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.starts(with: Array("GIF8".utf8)) { return "image/gif" }
        if data.starts(with: Array("RIFF".utf8)), data.dropFirst(8).starts(with: Array("WEBP".utf8)) {
            return "image/webp"
        }
        return nil
    }
}
