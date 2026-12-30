import Foundation

/// The little of HTTP/1.1 that MCP clients on the same Mac use.
struct HTTPRequest: Equatable {
    var method: String
    var path: String
    /// Names in lower case.
    var headers: [String: String]
    var body: Data

    enum Failure: Error, Equatable {
        case malformed
        case tooLarge
        /// The length of the body is not given in advance.
        case unsupportedEncoding
    }

    static let headerLimit = 64 * 1024
    static let bodyLimit = 8 * 1024 * 1024

    /// Takes the first request out of `buffer`. `nil` when it has not arrived completely.
    static func take(from buffer: inout Data) throws(Failure) -> HTTPRequest? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > headerLimit { throw .tooLarge }
            return nil
        }
        guard let head = String(data: buffer[buffer.startIndex..<headerEnd.lowerBound], encoding: .utf8) else {
            throw .malformed
        }
        var lines = head.components(separatedBy: "\r\n")[...]
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { throw .malformed }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw .malformed }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { throw .unsupportedEncoding }
        guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { throw .malformed }
        guard length <= bodyLimit else { throw .tooLarge }
        guard buffer.distance(from: headerEnd.upperBound, to: buffer.endIndex) >= length else { return nil }
        let bodyEnd = buffer.index(headerEnd.upperBound, offsetBy: length)
        let request = HTTPRequest(
            method: String(requestLine[0]), path: String(requestLine[1]), headers: headers,
            body: Data(buffer[headerEnd.upperBound..<bodyEnd])
        )
        buffer = Data(buffer[bodyEnd...])
        return request
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    private static let reasons = [
        200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 411: "Length Required", 413: "Content Too Large",
    ]

    private var head: String {
        let lines = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }
        return "HTTP/1.1 \(status) \(Self.reasons[status] ?? "")\r\n" + lines.joined()
    }

    var data: Data { Data("\(head)Content-Length: \(body.count)\r\n\r\n".utf8) + body }

    /// The start of an event stream, which lasts until the connection is closed.
    static let eventStreamHead = Data(HTTPResponse(status: 200, headers: [
        "Content-Type": "text/event-stream", "Cache-Control": "no-store", "Connection": "close",
    ]).head.utf8) + Data("\r\n".utf8)
}
