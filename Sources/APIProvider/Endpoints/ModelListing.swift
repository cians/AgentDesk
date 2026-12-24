import AgentCore
import Foundation

/// `GET {base}/models`, which services answer in several similar shapes.
enum ModelListing {
    static func query(for format: APIEndpoint.Format) -> [URLQueryItem] {
        // Anthropic pages the list, twenty at a time by default.
        format == .anthropicMessages ? [URLQueryItem(name: "limit", value: "1000")] : []
    }

    static func models(in response: JSON) throws -> [APIEndpoint.Model] {
        guard let entries = response["data"].array ?? response["models"].array ?? response.array else {
            throw ServiceError(cause: .unreadable)
        }
        var seen = Set<String>()
        return entries.compactMap { entry -> APIEndpoint.Model? in
            let id = entry["id"].string ?? entry["model"].string ?? entry["name"].string ?? entry.string ?? ""
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            var model = APIEndpoint.Model(
                id: id, displayName: entry["display_name"].string ?? entry["name"].string
            )
            let window = entry["context_length"].int ?? entry["context_window"].int
                ?? entry["max_input_tokens"].int
            if let window, window > 0 { model.contextWindow = window }
            return model
        }
        .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}
