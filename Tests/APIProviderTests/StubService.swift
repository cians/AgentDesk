import AgentCore
import Foundation
import Synchronization

/// What the scripted service answers with.
struct Reply: Sendable {
    var status = 200
    var headers = ["Content-Type": "text/event-stream"]
    var chunks: [Data] = []
    /// Leaves the response open, like a model that is still writing.
    var hangs = false
    var error: URLError.Code?

    static func stream(_ events: [String], hangs: Bool = false) -> Reply {
        Reply(chunks: events.map { Data($0.utf8) }, hangs: hangs)
    }

    static func json(_ value: JSON, status: Int = 200, headers: [String: String] = [:]) -> Reply {
        Reply(
            status: status, headers: headers.merging(["Content-Type": "application/json"]) { _, new in new },
            chunks: [value.data()]
        )
    }

    static func failure(_ status: Int, _ message: String, headers: [String: String] = [:]) -> Reply {
        json(["error": ["message": message] as JSON], status: status, headers: headers)
    }

    static func disconnect(_ code: URLError.Code = .networkConnectionLost) -> Reply { Reply(error: code) }
}

struct RecordedRequest: Sendable {
    var url: URL
    var method: String
    var headers: [String: String]
    var body: JSON
}

/// One scripted service on its own host name, so that tests can run in parallel.
final class StubService: Sendable {
    let host = "\(UUID().uuidString.lowercased()).test"
    var baseURL: String { "https://\(host)/v1" }

    private struct State {
        var replies: [Reply] = []
        var requests: [RecordedRequest] = []
    }

    private let state = Mutex(State())

    init() {
        StubProtocol.services.withLock { $0[host] = self }
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return configuration
    }

    /// Replies are used up in order.
    func enqueue(_ replies: Reply...) {
        state.withLock { $0.replies += replies }
    }

    var requests: [RecordedRequest] { state.withLock { $0.requests } }
    var bodies: [JSON] { requests.map(\.body) }

    fileprivate func answer(_ request: RecordedRequest) -> Reply {
        state.withLock { state in
            state.requests.append(request)
            guard !state.replies.isEmpty else { return .failure(418, "the test scripted no further reply") }
            return state.replies.removeFirst()
        }
    }
}

final class StubProtocol: URLProtocol {
    static let services = Mutex<[String: StubService]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host(),
              let service = Self.services.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let reply = service.answer(RecordedRequest(
            url: url,
            method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:],
            body: (try? JSON(parsing: bodyData())) ?? .null
        ))
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: URLError(error))
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks { client?.urlProtocol(self, didLoad: chunk) }
        if !reply.hangs { client?.urlProtocolDidFinishLoading(self) }
    }

    private func bodyData() -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer[0..<count])
        }
    }
}
