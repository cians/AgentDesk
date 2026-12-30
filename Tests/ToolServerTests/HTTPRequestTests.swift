import Foundation
import Testing
@testable import ToolServer

struct HTTPRequestTests {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    @Test func takesRequestsOneByOneAsTheyArrive() throws {
        var buffer = data("POST /mcp HTTP/1.1\r\nContent-Length: 5\r\nX-Name: A:b \r\n\r\nhel")
        #expect(try HTTPRequest.take(from: &buffer) == nil)
        buffer += data("loGET /x HTTP/1.1\r\n\r\n")
        let first = try #require(try HTTPRequest.take(from: &buffer))
        #expect((first.method, first.path) == ("POST", "/mcp"))
        #expect(first.headers == ["content-length": "5", "x-name": "A:b"])
        #expect(first.body == data("hello"))
        let second = try #require(try HTTPRequest.take(from: &buffer))
        #expect((second.method, second.path, second.body.count) == ("GET", "/x", 0))
        #expect(buffer.isEmpty)
    }

    @Test(arguments: [
        ("nonsense\r\n\r\n", HTTPRequest.Failure.malformed),
        ("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n", .malformed),
        ("POST / HTTP/1.1\r\nContent-Length: 99999999999\r\n\r\n", .tooLarge),
        ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n", .unsupportedEncoding),
        (String(repeating: "x", count: 70_000), .tooLarge),
    ])
    func refusesWhatItCannotRead(_ text: String, _ failure: HTTPRequest.Failure) {
        var buffer = data(text)
        #expect(throws: failure) { try HTTPRequest.take(from: &buffer) }
    }
}
