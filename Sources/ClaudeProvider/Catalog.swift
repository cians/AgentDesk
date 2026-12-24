import AgentCore
import Foundation

/// Reads the CLI's descriptions of models, commands, quota and context.
enum Catalog {
    static func models(from initialization: JSON) -> [ModelInfo] {
        let entries = initialization["models"].array ?? []
        let defaultModel = entries.first { $0["value"].string == "default" }?["resolvedModel"].string
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard entry["value"].string != "default",
                  let id = entry["resolvedModel"].string ?? entry["value"].string,
                  seen.insert(id).inserted
            else { return nil }
            return ModelInfo(
                id: id,
                provider: .claude,
                displayName: entry["displayName"].string ?? id,
                detail: entry["description"].string,
                family: .claude,
                efforts: (entry["supportedEffortLevels"].array ?? [])
                    .compactMap(\.string).map { ReasoningEffort(rawValue: $0) },
                isDefault: id == defaultModel,
                isLegacy: entry["overflow"].bool ?? false
            )
        }
    }

    static func commands(from initialization: JSON) -> [SlashCommand] {
        (initialization["commands"].array ?? []).compactMap { command in
            guard let name = command["name"].string else { return nil }
            let hint = command["argumentHint"].string
            return SlashCommand(
                name: name,
                detail: command["description"].string ?? "",
                argumentHint: hint?.isEmpty == false ? hint : nil
            )
        }
    }

    static func usageLimits(from usage: JSON) -> UsageLimits? {
        let limits = usage["rate_limits"]["limits"].array ?? []
        let windows = limits.compactMap { limit -> (isWeekly: Bool, window: UsageLimits.Window)? in
            guard let kind = limit["kind"].string, let percent = limit["percent"].double else { return nil }
            let group = limit["group"].string
            let title = switch kind {
            case "weekly_all": "每周限额"
            case "session": "5 小时限额"
            default: scopedTitle(group: group, scope: limit["scope"]) ?? kind
            }
            return (group == "weekly", UsageLimits.Window(
                title: title,
                remainingFraction: 1 - percent / 100,
                resetsAt: ClaudeTimestamp.date(limit["resets_at"])
            ))
        }
        guard !windows.isEmpty else { return nil }
        let ordered = windows.filter(\.isWeekly) + windows.filter { !$0.isWeekly }
        return UsageLimits(groups: [UsageLimits.Group(windows: ordered.map(\.window))])
    }

    /// E.g. "每周限额 · Opus" for a quota that only covers some models.
    private static func scopedTitle(group: String?, scope: JSON) -> String? {
        let name = scope.string ?? (scope.object ?? [:]).values.lazy
            .compactMap { $0.string ?? $0["display_name"].string ?? $0["id"].string }
            .first
        let window: String? = switch group {
        case "weekly": "每周限额"
        case "session": "5 小时限额"
        default: nil
        }
        let parts = [window, name].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static let categoryNames = [
        "system_prompt": "系统提示", "system_tools": "系统工具", "mcp_tools": "MCP 工具",
        "memory_files": "记忆文件", "skills": "技能", "custom_agents": "自定义 Agent", "messages": "对话",
    ]

    static func contextUsage(from response: JSON) -> ContextUsage? {
        guard let window = response["maxTokens"].int else { return nil }
        // Deferred tools, the compaction buffer and free space do not occupy the context.
        let segments = (response["categories"].array ?? [])
            .filter { $0["kind"].string == "used" }
            .compactMap { category -> ContextUsage.Segment? in
                guard let id = category["id"].string, let tokens = category["tokens"].int else { return nil }
                return ContextUsage.Segment(
                    kind: id == "messages" ? .conversation : .instructions,
                    name: categoryNames[id] ?? category["name"].string ?? id,
                    tokens: tokens
                )
            }
        let used = response["totalTokens"].int ?? segments.map(\.tokens).reduce(0, +)
        return ContextUsage(usedTokens: used, windowTokens: window, segments: segments)
    }

    /// `claude auth status --json` also names the account; only the plan is taken from it.
    static func account(from authStatus: Data) -> (isSignedIn: Bool, plan: String?)? {
        guard let status = try? JSON(parsing: authStatus), let isSignedIn = status["loggedIn"].bool else {
            return nil
        }
        return (isSignedIn, status["subscriptionType"].string?.capitalized)
    }
}
