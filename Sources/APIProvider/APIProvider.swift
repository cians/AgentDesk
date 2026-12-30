import AgentCore
import Foundation
import ProcessKit

/// Runs third-party LLM APIs with a built-in agent loop. AgentDesk is the harness here, so this
/// provider also owns the session history.
public final class APIProvider: AgentProvider {
    public let id = ProviderID.api

    private let services: Services
    private let live = LiveSessions()

    /// - Parameter directory: Holds `endpoints.json` and `sessions/`. Created on demand.
    public convenience init(directory: URL, credentials: any CredentialStore = KeychainCredentialStore()) {
        self.init(
            directory: directory, credentials: credentials, configuration: .ephemeral, retryDelay: .seconds(1),
            environment: { await ShellEnvironment.shared.variables() }
        )
    }

    init(
        directory: URL,
        credentials: any CredentialStore,
        configuration: URLSessionConfiguration,
        retryDelay: Duration,
        environment: @escaping @Sendable () async -> [String: String]
    ) {
        services = Services(
            endpoints: EndpointStore(directory: directory),
            sessions: SessionStore(directory: directory),
            credentials: credentials,
            client: ServiceClient(configuration: configuration, retryDelay: retryDelay),
            environment: environment
        )
    }

    // MARK: Endpoints

    public func endpoints() async -> [APIEndpoint] {
        (try? await services.endpoints.all()) ?? []
    }

    /// Adds or updates an endpoint. `apiKey == nil` keeps the stored key.
    public func save(_ endpoint: APIEndpoint, apiKey: String?) async throws {
        // The ID prefixes model IDs, which are split at the first slash.
        guard !endpoint.id.isEmpty, !endpoint.id.contains("/") else {
            throw AgentError.requestFailed("服务 ID 无效。")
        }
        var endpoint = endpoint
        endpoint.baseURL = try BaseURL.normalize(endpoint.baseURL)
        var seen = Set<String>()
        endpoint.models = endpoint.models.filter { seen.insert($0.id).inserted }
        // Fail on an unreadable list before the keychain is touched.
        _ = try await services.endpoints.all()
        if let apiKey {
            let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            try services.credentials.setKey(key.isEmpty ? nil : key, for: endpoint.id)
        }
        try await services.endpoints.upsert(endpoint)
    }

    public func deleteEndpoint(id: String) async throws {
        try await services.endpoints.remove(id: id)
        try services.credentials.setKey(nil, for: id)
    }

    public func hasKey(for endpointID: String) async -> Bool {
        (try? services.credentials.key(for: endpointID)) != nil
    }

    /// Asks the service for its model list.
    /// - Parameter apiKey: `nil` uses the stored key of `endpoint.id`.
    public func fetchModels(for endpoint: APIEndpoint, apiKey: String?) async throws -> [APIEndpoint.Model] {
        let target = try target(for: endpoint, apiKey: apiKey)
        do {
            let response = try await services.client.json(
                path: "/models", query: ModelListing.query(for: endpoint.format), target: target
            )
            return try ModelListing.models(in: response)
        } catch let error as ServiceError {
            throw error.redacting(target.key).agentError
        }
    }

    /// Sends a minimal request with `modelID` and throws a user-presentable error if it fails.
    public func testConnection(_ endpoint: APIEndpoint, modelID: String, apiKey: String?) async throws {
        var request = GenerationRequest(
            endpointID: endpoint.id, model: modelID, system: "This is a connection test.",
            messages: [.user(UserTurn(text: "Reply with OK."))]
        )
        request.compatibility.maxTokens = 64
        do {
            _ = try await services.client.generate(
                request, target: try target(for: endpoint, apiKey: apiKey), retries: 0,
                onDelta: { _ in }, onRetry: { _, _, _ in }
            )
        } catch let error as ServiceError {
            throw error.agentError
        }
    }

    public func deleteSession(id: String) async throws {
        for session in await live.sessions(id: id) { await session.discard() }
        try await services.sessions.delete(id: id)
    }

    // MARK: AgentProvider

    public func status() async -> ProviderStatus { ProviderStatus(state: .ready) }

    /// The configured models; listing them never touches the network.
    public func models(refresh: Bool) async throws -> [ModelInfo] {
        try await services.endpoints.all().flatMap { endpoint in
            endpoint.models.map { model in
                ModelInfo(
                    id: "\(endpoint.id)/\(model.id)",
                    provider: .api,
                    displayName: model.displayName,
                    family: .infer(from: model.id.split(separator: "/").last.map(String.init) ?? model.id),
                    group: endpoint.name,
                    efforts: model.supportsReasoningEffort ? APISession.efforts : [],
                    supportsImages: model.supportsImages,
                    contextWindow: model.contextWindow
                )
            }
        }
    }

    public func sessions() async throws -> [SessionSummary] {
        try await services.sessions.list().map(\.summary)
    }

    public func history(of session: SessionSummary) async throws -> SessionHistory {
        let record = try await services.sessions.load(id: session.key.id)
        return SessionHistory(items: record.items, contextUsage: record.usage)
    }

    public func startSession(_ configuration: SessionConfiguration) async throws -> any AgentSession {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: configuration.directory, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw AgentError.directoryMissing(configuration.directory) }

        var record: SessionRecord
        if let id = configuration.resuming {
            record = try await services.sessions.load(id: id)
            record.directory = configuration.directory
        } else {
            record = SessionRecord(
                id: UUID().uuidString.lowercased(), directory: configuration.directory,
                createdAt: .now, updatedAt: .now
            )
        }
        record.modelID = configuration.settings.modelID ?? record.modelID
        let session = APISession(record: record, services: services, hostTools: configuration.hostTools)
        await live.add(session)
        return session
    }

    public func usageLimits() async throws -> UsageLimits? { nil }

    public func shutdown() async {
        for session in await live.all() { await session.close() }
    }

    // MARK: Private

    private func target(for endpoint: APIEndpoint, apiKey: String?) throws -> ServiceClient.Target {
        let key = try apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? services.credentials.key(for: endpoint.id)
        return ServiceClient.Target(
            baseURL: endpoint.baseURL, format: endpoint.format, key: key?.isEmpty == true ? nil : key
        )
    }
}

/// The sessions that may still be running.
private actor LiveSessions {
    private struct Entry {
        weak var session: APISession?
    }

    private var entries: [Entry] = []

    func add(_ session: APISession) {
        entries.removeAll { $0.session == nil }
        entries.append(Entry(session: session))
    }

    func all() -> [APISession] { entries.compactMap(\.session) }

    func sessions(id: String) -> [APISession] { all().filter { $0.key.id == id } }
}
