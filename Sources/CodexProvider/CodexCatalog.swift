import AgentCore
import Foundation
import ProcessKit

/// Translations of the app-server's catalogue answers (models, threads, quota, errors).
enum CodexCatalog {
    static func model(_ json: JSON) -> ModelInfo? {
        guard json["hidden"].bool != true, let id = json["model"].string ?? json["id"].string else { return nil }
        let description = json["description"].string
        let lowercased = description?.lowercased() ?? ""
        return ModelInfo(
            id: id,
            provider: .codex,
            displayName: json["displayName"].string ?? id,
            detail: description,
            efforts: (json["supportedReasoningEfforts"].array ?? []).compactMap {
                $0["reasoningEffort"].string.map(ReasoningEffort.init(rawValue:))
            },
            defaultEffort: json["defaultReasoningEffort"].string.map(ReasoningEffort.init(rawValue:)),
            isDefault: json["isDefault"].bool ?? false,
            isLegacy: ["previous generation", "previous-generation", "legacy"].contains(where: lowercased.contains),
            supportsImages: json["inputModalities"].array?.contains { $0.string == "image" } ?? true
        )
    }

    /// `nil` for threads that are not top-level sessions.
    static func summary(_ thread: JSON) -> SessionSummary? {
        guard let id = thread["id"].string,
              thread["ephemeral"].bool != true,
              thread["parentThreadId"].isNull
        else { return nil }
        // The preview is the first user message as stored, injected blocks included.
        let preview = thread["preview"].string.flatMap(CodexItemMapper.typedText)
        let title = [thread["name"].string, preview?.asSessionTitle()]
            .compactMap(\.self)
            .first { !$0.isEmpty }
        let created = thread["createdAt"].double.map { Date(timeIntervalSince1970: $0) }
        let updated = (thread["recencyAt"].double ?? thread["updatedAt"].double)
            .map { Date(timeIntervalSince1970: $0) }
        return SessionSummary(
            key: SessionKey(.codex, id),
            title: title ?? "未命名会话",
            directory: thread["cwd"].string,
            createdAt: created,
            updatedAt: updated ?? created ?? .distantPast,
            modelID: thread["model"].string,
            effort: thread["reasoningEffort"].string.map(ReasoningEffort.init(rawValue:)),
            origin: thread["originator"].string
        )
    }

    static func usageLimits(_ response: JSON) -> UsageLimits? {
        let main = response["rateLimits"]
        let mainID = main["limitId"].string ?? "codex"
        var groups = [UsageLimits.Group(windows: windows(main))]
        let byID = response["rateLimitsByLimitId"].object ?? [:]
        if byID.count > 1 {
            for (id, limit) in byID.sorted(by: { $0.key < $1.key }) where id != mainID {
                groups.append(UsageLimits.Group(title: limit["limitName"].string ?? id, windows: windows(limit)))
            }
        }
        groups.removeAll { $0.windows.isEmpty }
        return groups.isEmpty ? nil : UsageLimits(groups: groups)
    }

    private static func windows(_ limit: JSON) -> [UsageLimits.Window] {
        ["primary", "secondary"]
            .compactMap { name -> (minutes: Int, window: UsageLimits.Window)? in
                let window = limit[name]
                guard let used = window["usedPercent"].double else { return nil }
                let minutes = window["windowDurationMins"].int
                return (minutes ?? 0, UsageLimits.Window(
                    title: minutes.map(UsageLimits.Window.title(minutes:)) ?? "限额",
                    remainingFraction: 1 - used / 100,
                    resetsAt: window["resetsAt"].double.map { Date(timeIntervalSince1970: $0) }
                ))
            }
            .sorted { $0.minutes > $1.minutes }
            .map(\.window)
    }

    /// The error of a failed turn.
    static func turnError(_ error: JSON) -> AgentError {
        agentError(info: error["codexErrorInfo"], message: error["message"].string ?? "Codex 返回了未知错误")
    }

    /// The error of a rejected request.
    static func requestError(_ error: RPCError) -> AgentError {
        if error.message.contains("already has an active writer") {
            return .requestFailed(
                "这个会话正在 Codex 的其他窗口或终端里打开，Codex 不允许两边同时继续。"
                    + "请在那边关闭它（或退出 Codex），再回来重新发送。"
            )
        }
        return agentError(info: error.data["codexErrorInfo"], message: error.message)
    }

    private static func agentError(info: JSON, message: String) -> AgentError {
        switch info.string {
        case "usageLimitExceeded": .usageLimit(message)
        case "unauthorized": .notSignedIn(.codex)
        default: .requestFailed(message)
        }
    }
}

/// A `PermissionMode` in Codex's terms: when to ask, who answers, and what the sandbox allows.
struct CodexPermissions {
    let approvalPolicy: String
    let approvalsReviewer: String
    /// The form `thread/start` takes.
    let sandbox: String
    /// The form `turn/start` takes.
    let sandboxPolicy: JSON

    init(_ mode: PermissionMode) {
        approvalPolicy = switch mode {
        case .ask: "untrusted"
        case .plan, .acceptEdits, .auto: "on-request"
        case .fullAccess: "never"
        }
        approvalsReviewer = mode == .auto ? "auto_review" : "user"
        switch mode {
        case .plan:
            sandbox = "read-only"
            sandboxPolicy = ["type": "readOnly", "networkAccess": false]
        case .ask, .acceptEdits, .auto:
            sandbox = "workspace-write"
            sandboxPolicy = [
                "type": "workspaceWrite",
                "writableRoots": [String](),
                "networkAccess": false,
                "excludeTmpdirEnvVar": false,
                "excludeSlashTmp": false,
            ]
        case .fullAccess:
            sandbox = "danger-full-access"
            sandboxPolicy = ["type": "dangerFullAccess"]
        }
    }
}
