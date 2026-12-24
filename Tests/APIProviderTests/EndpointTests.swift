import AgentCore
import Foundation
import Testing
@testable import APIProvider

struct BaseURLTests {
    @Test(arguments: [
        ("  https://api.example.com/v1/  ", "https://api.example.com/v1"),
        ("https://api.example.com/v1/chat/completions", "https://api.example.com/v1"),
        ("https://api.example.com/v1/responses/", "https://api.example.com/v1"),
        ("https://api.example.com/anthropic/v1/messages", "https://api.example.com/anthropic/v1"),
        ("http://localhost:11434/v1", "http://localhost:11434/v1"),
        ("http://127.0.0.1:8080", "http://127.0.0.1:8080"),
        ("http://192.168.1.20/v1", "http://192.168.1.20/v1"),
        ("http://172.31.0.1/v1", "http://172.31.0.1/v1"),
        ("http://10.0.0.5/v1", "http://10.0.0.5/v1"),
        ("http://[::1]:1234/v1", "http://[::1]:1234/v1"),
        ("http://studio.local/v1", "http://studio.local/v1"),
    ])
    func normalizes(input: String, expected: String) throws {
        #expect(try BaseURL.normalize(input) == expected)
    }

    @Test(arguments: [
        "", "api.example.com/v1", "ftp://example.com", "file:///etc", "http://api.example.com/v1",
        "http://172.32.0.1", "http://10.evil.com", "http://127.0.0.1.evil.com", "http://8.8.8.8",
        "http://010.0.0.1", "http://[2001:db8::1]/v1", "https://user:secret@example.com/v1",
        "https://example.com/v1?key=1",
    ])
    func rejects(input: String) {
        #expect(throws: AgentError.self) { try BaseURL.normalize(input) }
    }
}

struct EndpointTests {
    @Test func savesEndpointsWithoutKeys() async throws {
        let harness = try Harness()
        var endpoint = try await harness.addEndpoint()
        let file = harness.data.appending(path: "endpoints.json")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(Harness.key))
        #expect(await harness.provider.hasKey(for: "ep"))

        endpoint.name = "Renamed"
        endpoint.baseURL += "/chat/completions"
        try await harness.provider.save(endpoint, apiKey: nil)
        let stored = await harness.relaunched().endpoints()
        #expect(stored.map(\.name) == ["Renamed"])
        #expect(stored.first?.baseURL == harness.service.baseURL)
        #expect(try harness.credentials.key(for: "ep") == Harness.key)

        try await harness.provider.deleteEndpoint(id: "ep")
        #expect(await harness.provider.endpoints().isEmpty)
        #expect(await !harness.provider.hasKey(for: "ep"))
    }

    @Test func movesADamagedFileAside() async throws {
        let harness = try Harness()
        try FileManager.default.createDirectory(at: harness.data, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: harness.data.appending(path: "endpoints.json"))
        #expect(await harness.provider.endpoints().isEmpty)
        try await harness.addEndpoint()
        let names = try FileManager.default.contentsOfDirectory(atPath: harness.data.path(percentEncoded: false))
        let damaged = try #require(names.first { $0.hasPrefix("endpoints.json.damaged") })
        #expect(try String(contentsOf: harness.data.appending(path: damaged), encoding: .utf8) == "not json")
    }

    @Test func listsConfiguredModelsWithoutNetwork() async throws {
        let harness = try Harness()
        try await harness.addEndpoint(models: [
            APIEndpoint.Model(id: "vendor/claude-x", contextWindow: 9_000, supportsReasoningEffort: true),
            APIEndpoint.Model(id: "plain", supportsImages: true),
        ])
        let models = try await harness.provider.models(refresh: true)
        #expect(models.map(\.id) == ["ep/vendor/claude-x", "ep/plain"])
        #expect(models.map(\.group) == ["Stub ep", "Stub ep"])
        #expect(models[0].efforts == ["low", "medium", "high"])
        #expect(models[0].family == .claude)
        #expect(models[0].contextWindow == 9_000)
        #expect(models[1].efforts.isEmpty && models[1].supportsImages)
        #expect(harness.service.requests.isEmpty)
    }

    @Test func fetchesModelsInTheCommonShapes() async throws {
        let harness = try Harness()
        let endpoint = try await harness.addEndpoint()
        harness.service.enqueue(.json(["data": [
            ["id": "zeta", "context_window": 1_000] as JSON,
            ["id": "alpha", "display_name": "Alpha", "context_length": 2_000] as JSON,
            ["id": "mid", "name": "Mid", "max_input_tokens": 3_000] as JSON,
        ] as JSON]))
        let models = try await harness.provider.fetchModels(for: endpoint, apiKey: nil)
        #expect(models.map(\.displayName) == ["Alpha", "Mid", "zeta"])
        #expect(models.map(\.contextWindow) == [2_000, 3_000, 1_000])
        let request = try #require(harness.service.requests.first)
        #expect(request.method == "GET")
        #expect(request.url.path() == "/v1/models")
        #expect(request.headers["Authorization"] == "Bearer \(Harness.key)")
    }

    @Test func authenticatesModelListsTheAnthropicWay() async throws {
        let harness = try Harness()
        let endpoint = try await harness.addEndpoint(format: .anthropicMessages)
        harness.service.enqueue(.json(["data": [["id": "claude-x"] as JSON] as JSON]))
        _ = try await harness.provider.fetchModels(for: endpoint, apiKey: "sk-typed")
        let request = try #require(harness.service.requests.first)
        #expect(request.headers["x-api-key"] == "sk-typed")
        #expect(request.headers["anthropic-version"] == "2023-06-01")
        #expect(request.url.query() == "limit=1000")
    }

    @Test func testsAConnection() async throws {
        let harness = try Harness()
        let endpoint = try await harness.addEndpoint()
        harness.service.enqueue(Chat.text("OK"), .failure(401, "Incorrect key: \(Harness.key)"))
        try await harness.provider.testConnection(endpoint, modelID: "model-a", apiKey: nil)

        let error = await #expect(throws: AgentError.self) {
            try await harness.provider.testConnection(endpoint, modelID: "model-a", apiKey: nil)
        }
        let message = try #require(error?.errorDescription)
        #expect(message.contains("密钥"))
        #expect(message.contains("Incorrect key: ***"))
        #expect(!message.contains(Harness.key))
    }
}
