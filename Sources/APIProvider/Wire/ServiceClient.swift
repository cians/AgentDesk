import AgentCore
import Foundation

/// The HTTP side of the provider: authentication, streaming, retries and error mapping.
struct ServiceClient: Sendable {
    struct Target: Sendable {
        var baseURL: String
        var format: APIEndpoint.Format
        var key: String?
    }

    static let retryLimit = 2
    static let longestRetryAfter = 20.0

    private let session: URLSession
    private let retryDelay: Duration

    init(configuration: URLSessionConfiguration, retryDelay: Duration) {
        session = URLSession(configuration: configuration)
        self.retryDelay = retryDelay
    }

    // MARK: Plain requests

    func json(path: String, query: [URLQueryItem] = [], target: Target) async throws -> JSON {
        var request = try makeRequest(path: path, target: target)
        if !query.isEmpty { request.url?.append(queryItems: query) }
        request.timeoutInterval = 30
        do {
            let bytes = try await open(request, key: target.key)
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            guard let json = try? JSON(parsing: body) else { throw ServiceError(cause: .unreadable) }
            return json
        } catch let error as URLError {
            throw try Self.failure(error)
        }
    }

    // MARK: Streaming

    /// Sends `request` and follows the stream to the end of the response.
    ///
    /// As long as nothing has been received, transient failures are retried and requests the
    /// service rejects for an optional feature are adjusted.
    /// - Returns: the response and the request that produced it.
    func generate(
        _ request: GenerationRequest,
        target: Target,
        retries: Int = retryLimit,
        onDelta: @Sendable (StreamDelta) async -> Void,
        onRetry: @Sendable (ServiceError, _ delay: Duration, _ attempt: Int) async -> Void
    ) async throws -> (response: ModelResponse, request: GenerationRequest) {
        let wire = target.format.wire
        var request = request
        var attempt = 0
        var adjustments = 0
        while true {
            var hasOutput = false
            do {
                var urlRequest = try makeRequest(path: wire.path, target: target)
                urlRequest.httpMethod = "POST"
                urlRequest.httpBody = canonicalData(wire.body(for: request))
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                // Reasoning models can stay silent for minutes.
                urlRequest.timeoutInterval = 600

                let bytes = try await open(urlRequest, key: target.key)
                var parser = SSEParser()
                var decoder = wire.makeDecoder(for: request)
                var preview: [UInt8] = []
                var eventCount = 0
                func handle(_ event: SSEEvent) async throws {
                    eventCount += 1
                    for delta in try decoder.decode(event) {
                        hasOutput = true
                        await onDelta(delta)
                    }
                }
                for try await byte in bytes {
                    if preview.count < 2_000 { preview.append(byte) }
                    if let event = parser.feed(byte) { try await handle(event) }
                }
                if let event = parser.finish() { try await handle(event) }
                try Task.checkCancellation()

                if let response = decoder.response() { return (response, request) }
                if eventCount == 0, !preview.isEmpty {
                    // A plain JSON answer to a streaming request, usually an error with status 200.
                    let failure = ServiceError(status: 200, body: Data(preview), retryAfter: nil)
                    throw ServiceError(cause: .unreadable, serviceMessage: failure.serviceMessage)
                }
                throw ServiceError(cause: .truncated)
            } catch {
                try Task.checkCancellation()
                var failure: ServiceError
                if let error = error as? ServiceError {
                    failure = error.redacting(target.key)
                } else if let error = error as? URLError {
                    failure = try Self.failure(error)
                } else {
                    throw error
                }
                guard !hasOutput else { throw failure }
                if failure.isRetryable, attempt < retries {
                    attempt += 1
                    let delay = Self.delay(attempt: attempt, retryAfter: failure.retryAfter, base: retryDelay)
                    await onRetry(failure, delay, attempt)
                    try await Task.sleep(for: delay)
                } else if adjustments < 4, let adjusted = wire.adjusting(request, after: failure) {
                    adjustments += 1
                    request = adjusted
                } else {
                    throw failure
                }
            }
        }
    }

    static func delay(attempt: Int, retryAfter: Double?, base: Duration) -> Duration {
        if let retryAfter { return .seconds(min(max(0, retryAfter), longestRetryAfter)) }
        return base * (1 << (attempt - 1))
    }

    /// `Retry-After` is either a number of seconds or an HTTP date.
    static func retryAfter(_ header: String?, now: Date = .now) -> Double? {
        guard let header = header?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Double(header) { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header).map { max(0, $0.timeIntervalSince(now)) }
    }

    // MARK: Private

    private func makeRequest(path: String, target: Target) throws -> URLRequest {
        guard let url = URL(string: try BaseURL.normalize(target.baseURL) + path) else {
            throw BaseURL.invalid
        }
        var request = URLRequest(url: url)
        request.setValue("AgentDesk", forHTTPHeaderField: "User-Agent")
        for (name, value) in target.format.wire.headers(key: target.key) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    private func open(_ request: URLRequest, key: String?) async throws -> URLSession.AsyncBytes {
        let (bytes, response) = try await session.bytes(for: request, delegate: SameOriginRedirects())
        guard let response = response as? HTTPURLResponse else { throw ServiceError(cause: .unreadable) }
        guard !(200..<300).contains(response.statusCode) else { return bytes }
        var body = Data()
        // The status says enough if the body cannot be read.
        do {
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 16_000 { break }
            }
        } catch {
            try Task.checkCancellation()
        }
        throw ServiceError(
            status: response.statusCode, body: body,
            retryAfter: Self.retryAfter(response.value(forHTTPHeaderField: "Retry-After"))
        ).redacting(key)
    }

    private static func failure(_ error: URLError) throws -> ServiceError {
        if error.code == .cancelled { throw CancellationError() }
        return ServiceError(cause: .network(error.localizedDescription))
    }
}

/// A redirect to another origin would hand the API key to a host the user never entered.
final class SameOriginRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let from = task.originalRequest?.url, let to = request.url,
              from.scheme == to.scheme, from.host() == to.host(), from.port == to.port
        else { return nil }
        return request
    }
}

/// Stable key order keeps requests byte-identical from one turn to the next, which prompt caches need.
func canonicalData(_ value: JSON) -> Data {
    (try? JSONSerialization.data(withJSONObject: value.raw, options: [.sortedKeys, .withoutEscapingSlashes]))
        ?? Data("null".utf8)
}
