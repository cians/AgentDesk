import AgentCore
import Foundation

/// Parsers for the output of `agy`'s one-shot commands.
enum CommandOutput {
    private static let effortSuffixes = ["low", "medium", "high", "xhigh"]

    /// `agy models` prints `<id>\t<Name (Level)>`. Variants that differ only in the effort suffix
    /// are one model here, matching the values of the server's `model` option.
    static func models(_ output: String) -> [ModelInfo] {
        var models: [ModelInfo] = []
        var positions: [String: Int] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 2, !fields[0].isEmpty else { continue }
            var id = fields[0]
            var name = fields[1]
            var effort: ReasoningEffort?
            if let suffix = effortSuffixes.first(where: { id.hasSuffix("-\($0)") }) {
                id.removeLast(suffix.count + 1)
                effort = ReasoningEffort(rawValue: suffix)
                if name.hasSuffix(")"), let parenthesis = name.range(of: " (", options: .backwards) {
                    name = String(name[..<parenthesis.lowerBound])
                }
            }
            if let position = positions[id] {
                if let effort, !models[position].efforts.contains(effort) {
                    models[position].efforts.append(effort)
                }
            } else {
                positions[id] = models.count
                // The first level listed is the client's default for the model.
                models.append(ModelInfo(
                    id: id, provider: .antigravity, displayName: name,
                    efforts: effort.map { [$0] } ?? [], defaultEffort: effort, isDefault: models.isEmpty
                ))
            }
        }
        for index in models.indices {
            models[index].efforts.sort { rank($0) < rank($1) }
        }
        return models
    }

    private static func rank(_ effort: ReasoningEffort) -> Int {
        effortSuffixes.firstIndex(of: effort.rawValue) ?? effortSuffixes.count
    }

    /// `agy usage --json`.
    static func usageLimits(_ output: String) throws -> UsageLimits {
        guard let groups = try? JSON(parsing: output)["command"]["data"]["groups"].array else {
            throw AgentError.protocolViolation(.antigravity, detail: "无法读取用量数据")
        }
        return UsageLimits(groups: groups.compactMap { group in
            let buckets = group["buckets"].array ?? []
            let windows = [("weekly", "每周限额"), ("5h", "5 小时限额")].compactMap { window, title in
                buckets.first { $0["window"].string == window }.flatMap { bucket -> UsageLimits.Window? in
                    guard let remaining = bucket["remaining_fraction"].double else { return nil }
                    return UsageLimits.Window(
                        title: title, remainingFraction: remaining,
                        resetsAt: bucket["reset_time"].string.flatMap { try? Date($0, strategy: .iso8601) }
                    )
                }
            }
            return windows.isEmpty ? nil : UsageLimits.Group(title: group["name"].string, windows: windows)
        })
    }
}
