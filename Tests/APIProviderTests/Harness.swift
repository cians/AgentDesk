import AgentCore
import Foundation
import Synchronization
import TestSupport
@testable import APIProvider

final class MemoryCredentials: CredentialStore {
    private let keys = Mutex<[String: String]>([:])

    func key(for endpointID: String) throws -> String? { keys.withLock { $0[endpointID] } }

    func setKey(_ key: String?, for endpointID: String) throws {
        keys.withLock { $0[endpointID] = key }
    }
}

/// A provider with a scripted service, a data directory and a project directory of its own.
struct Harness {
    static let key = "sk-test-0123456789"

    let root: URL
    let data: URL
    let workspace: URL
    let service = StubService()
    let credentials = MemoryCredentials()
    let provider: APIProvider

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "agentdesk-api-\(UUID().uuidString)")
        data = root.appending(path: "data")
        workspace = root.appending(path: "work")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        provider = Self.makeProvider(data: data, credentials: credentials, workspace: workspace)
    }

    static func makeProvider(data: URL, credentials: MemoryCredentials, workspace: URL) -> APIProvider {
        let home = workspace.path(percentEncoded: false)
        return APIProvider(
            directory: data, credentials: credentials, configuration: StubService.configuration,
            retryDelay: .milliseconds(5),
            environment: { ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home] }
        )
    }

    /// A new provider over the same files, as after a restart.
    func relaunched() -> APIProvider {
        Self.makeProvider(data: data, credentials: credentials, workspace: workspace)
    }

    @discardableResult
    func addEndpoint(
        _ id: String = "ep", format: APIEndpoint.Format = .openAIChat,
        models: [APIEndpoint.Model] = [APIEndpoint.Model(id: "model-a", supportsReasoningEffort: true)]
    ) async throws -> APIEndpoint {
        let endpoint = APIEndpoint(
            id: id, name: "Stub \(id)", baseURL: service.baseURL, format: format, models: models
        )
        try await provider.save(endpoint, apiKey: Self.key)
        return endpoint
    }

    var path: String { workspace.path(percentEncoded: false) }

    func url(_ name: String) -> URL { workspace.appending(path: name) }

    @discardableResult
    func write(_ name: String, _ content: String) throws -> URL {
        let file = url(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
        return file
    }

    func read(_ name: String) -> String? { try? String(contentsOf: url(name), encoding: .utf8) }

    func start(
        _ mode: PermissionMode = .fullAccess, model: String? = "ep/model-a", resuming: String? = nil,
        with provider: APIProvider? = nil, hostTools: HostTools? = nil
    ) async throws -> Run {
        let settings = TurnSettings(modelID: model, permissionMode: mode)
        let session = try await (provider ?? self.provider).startSession(
            SessionConfiguration(directory: path, resuming: resuming, settings: settings, hostTools: hostTools)
        )
        return Run(session: session, events: EventCollector(session.events), settings: settings)
    }
}

struct Run {
    let session: any AgentSession
    let events: EventCollector
    var settings: TurnSettings

    func send(_ text: String = "go", _ change: TurnSettings? = nil) async throws {
        try await session.send(UserInput(text: text), settings: change ?? settings)
    }

    /// Sends and waits for the `turn`-th turn to end.
    @discardableResult
    func turn(_ turn: Int = 1, _ text: String = "go", _ change: TurnSettings? = nil) async throws -> TurnResult? {
        try await send(text, change)
        return await events.turnResult(turn)
    }

    func approval() async -> ApprovalRequest? {
        let event = await events.first { if case .approvalRequested = $0 { true } else { false } }
        guard case .approvalRequested(let request) = event else { return nil }
        return request
    }

    var approvalCount: Int {
        get async {
            await events.events.count { if case .approvalRequested = $0 { true } else { false } }
        }
    }

    var tools: [ToolCall] {
        get async {
            await events.transcript.compactMap { if case .tool(let call) = $0.content { call } else { nil } }
        }
    }

    var replies: [String] {
        get async {
            await events.transcript.compactMap {
                if case .assistant(let message) = $0.content { message.text } else { nil }
            }
        }
    }

    var notices: [Notice] {
        get async {
            await events.transcript.compactMap { if case .notice(let notice) = $0.content { notice } else { nil } }
        }
    }
}

/// The tool results in a Chat Completions request, in order.
func chatToolResults(_ body: JSON) -> [String] {
    (body["messages"].array ?? []).filter { $0["role"].string == "tool" }.compactMap { $0["content"].string }
}
