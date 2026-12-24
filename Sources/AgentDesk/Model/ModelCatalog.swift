import AgentCore
import Foundation
import Observation

/// Models, availability and quota of every provider.
@Observable
final class ModelCatalog {
    private(set) var models: [ProviderID: [ModelInfo]] = [:]
    private(set) var statuses: [ProviderID: ProviderStatus] = [:]
    /// Why the last attempt to list models failed.
    private(set) var errors: [ProviderID: String] = [:]
    private(set) var loading: Set<ProviderID> = []
    private(set) var limits: [ProviderID: UsageLimits] = [:]
    private(set) var loadingLimits: Set<ProviderID> = []
    /// Slash commands announced by the most recent session of each provider.
    var commands: [ProviderID: [SlashCommand]] = [:]

    init(cachedModels: [ProviderID: [ModelInfo]] = [:]) {
        models = cachedModels
    }

    func models(of provider: ProviderID) -> [ModelInfo] { models[provider] ?? [] }

    func model(_ id: String?, of provider: ProviderID) -> ModelInfo? {
        guard let id else { return nil }
        return models(of: provider).first { $0.id == id }
    }

    func defaultModel(of provider: ProviderID) -> ModelInfo? {
        let models = models(of: provider)
        return models.first(where: \.isDefault) ?? models.first
    }

    func load(_ provider: any AgentProvider, refresh: Bool) async {
        let id = provider.id
        guard loading.insert(id).inserted else { return }
        defer { loading.remove(id) }
        async let status = provider.status()
        do {
            let loaded = try await provider.models(refresh: refresh)
            models[id] = loaded
            errors[id] = nil
        } catch {
            errors[id] = AgentError(error).localizedDescription
        }
        statuses[id] = await status
    }

    /// Reloads the quota unless it was fetched moments ago.
    func loadLimits(_ provider: any AgentProvider, maximumAge: TimeInterval = 30) async {
        let id = provider.id
        if let known = limits[id], -known.updatedAt.timeIntervalSinceNow < maximumAge { return }
        guard loadingLimits.insert(id).inserted else { return }
        defer { loadingLimits.remove(id) }
        if let loaded = try? await provider.usageLimits() { limits[id] = loaded }
    }
}
