import AgentCore
import Foundation
import TestSupport
import Testing

@testable import APIProvider

private let environment = ProcessInfo.processInfo.environment

/// Talks to a real service: `AGENTDESK_API_KEY=… AGENTDESK_API_URL=https://…/v1
/// AGENTDESK_API_MODEL=… [AGENTDESK_API_FORMAT=…] swift test --filter LiveAPITests`.
/// The key stays in memory.
@Suite(.enabled(if: environment["AGENTDESK_API_KEY"]?.isEmpty == false))
struct LiveAPITests {
    @Test func listsModelsAndUsesATool() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "agentdesk-live-\(UUID().uuidString)")
        let workspace = root.appending(path: "work")
        try files.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try "alpha\nbeta\ngamma\n".write(to: workspace.appending(path: "words.txt"), atomically: true, encoding: .utf8)

        let provider = APIProvider(directory: root.appending(path: "data"), credentials: MemoryCredentials())
        var endpoint = APIEndpoint(
            name: "Live", baseURL: environment["AGENTDESK_API_URL"] ?? "",
            format: environment["AGENTDESK_API_FORMAT"].flatMap(APIEndpoint.Format.init) ?? .openAIChat
        )
        let key = environment["AGENTDESK_API_KEY"]
        let available = try await provider.fetchModels(for: endpoint, apiKey: key)
        print("models: \(available.map(\.id).joined(separator: ", "))")
        let modelID = try #require(environment["AGENTDESK_API_MODEL"] ?? available.first?.id)
        endpoint.models = [available.first { $0.id == modelID } ?? APIEndpoint.Model(id: modelID)]
        try await provider.save(endpoint, apiKey: key)

        let model = try #require(try await provider.models(refresh: true).first)
        let settings = TurnSettings(modelID: model.id, permissionMode: .ask)
        let session = try await provider.startSession(
            SessionConfiguration(directory: workspace.path(percentEncoded: false), settings: settings)
        )
        let events = EventCollector(session.events)
        try await session.send(
            UserInput(text: "Read words.txt with a tool, then reply with only its last line."), settings: settings
        )
        let result = await events.turnResult(timeout: .seconds(120))
        #expect(result?.status == .completed, "\(String(describing: result?.error))")

        let transcript = await events.transcript
        #expect(transcript.contains { if case .tool(let call) = $0.content { call.status == .completed } else { false } })
        let answer = transcript.compactMap { if case .assistant(let message) = $0.content { message.text } else { nil } }.last
        #expect(answer?.contains("gamma") == true)
        print("answer: \(answer ?? "none")")
        if let usage = await session.contextUsage() { print("context: \(usage.usedTokens)/\(usage.windowTokens)") }
        await session.close()

        let summary = try #require(try await provider.sessions().first)
        let history = try await provider.history(of: summary)
        #expect(history.items.count >= transcript.count)
        await provider.shutdown()
    }
}
