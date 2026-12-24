import AgentCore
import Foundation

/// One `can_use_tool` request: how to show it and how to answer it.
struct PermissionPrompt {
    static let defaultDenial = "用户拒绝了此操作。"
    private static let diffSizeLimit = 4 * 1024 * 1024

    let requestID: String
    let toolName: String
    let toolUseID: String?
    /// Set when a sub-agent asks.
    let agentID: String?
    private let input: JSON
    private let suggestions: [JSON]
    private let decisionReason: String?

    init?(requestID: String, request: JSON) {
        guard let toolName = request["tool_name"].string else { return nil }
        self.requestID = requestID
        self.toolName = toolName
        toolUseID = request["tool_use_id"].string
        agentID = request["agent_id"].string
        input = request["input"]
        suggestions = request["permission_suggestions"].array ?? []
        decisionReason = request["decision_reason"].string
    }

    /// - Parameter itemID: The transcript item of the call, if it is shown.
    func approvalRequest(directory: String, itemID: String?, subagentID: Subagent.ID?) -> ApprovalRequest {
        ApprovalRequest(
            id: requestID,
            itemID: itemID,
            subagentID: subagentID,
            subject: subject(directory: directory),
            reason: input["description"].string ?? decisionReason,
            sessionGrantLabel: sessionGrantLabel
        )
    }

    /// The payload of the `control_response`.
    func response(to decision: ApprovalDecision) -> JSON {
        switch decision {
        case .deny(let feedback):
            let message = feedback.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultDenial
            return ["behavior": "deny", "message": message]
        case .allow:
            // Approving a plan would otherwise return to whatever mode preceded planning.
            return allow(updates: isPlan ? [modeUpdate("default")] : [])
        case .allowForSession:
            return allow(updates: isPlan ? [modeUpdate("acceptEdits")] : sessionGrants)
        case .answers(let answers):
            let joined = answers.mapValues { $0.joined(separator: ", ") }
            return allow(input: input.setting("answers", to: joined))
        }
    }

    /// The permission mode the CLI is in after `decision`, when answering changes it.
    func resultingMode(of decision: ApprovalDecision) -> String? {
        let updates = response(to: decision)["updatedPermissions"].array ?? []
        return updates.first { $0["type"].string == "setMode" }?["mode"].string
    }

    // MARK: Private

    private var isPlan: Bool { toolName == "ExitPlanMode" }

    private func allow(input updatedInput: JSON? = nil, updates: [JSON] = []) -> JSON {
        var response: JSON = ["behavior": "allow", "updatedInput": updatedInput ?? input]
        if !updates.isEmpty { response = response.setting("updatedPermissions", to: updates) }
        return response
    }

    private func modeUpdate(_ mode: String) -> JSON {
        ["type": "setMode", "mode": mode, "destination": "session"]
    }

    /// What "allow for this session" applies. Anything narrower than switching modes wins over
    /// switching modes, and nothing is ever written to the user's settings files.
    private var sessionGrants: [JSON] {
        let described = suggestions.filter { describe($0) != nil }
        let hasRules = described.contains { $0["rules"].array != nil }
        return described
            .filter { !hasRules || $0["type"].string != "setMode" }
            .map { $0.setting("destination", to: "session") }
    }

    private var sessionGrantLabel: String? {
        if isPlan { return "批准并自动接受编辑" }
        let parts = sessionGrants.compactMap(describe)
        return parts.isEmpty ? nil : "本会话内" + parts.joined(separator: "，")
    }

    /// `nil` for suggestions we cannot put into words, which are therefore never applied.
    private func describe(_ suggestion: JSON) -> String? {
        switch suggestion["type"].string {
        case "addRules" where suggestion["behavior"].string == "allow":
            let rules = (suggestion["rules"].array ?? []).compactMap { rule -> String? in
                guard let tool = rule["toolName"].string else { return nil }
                return rule["ruleContent"].string.map { "\(tool)(\($0))" } ?? tool
            }
            return rules.isEmpty ? nil : "不再询问：\(rules.joined(separator: "、"))"
        case "addDirectories":
            let directories = (suggestion["directories"].array ?? []).compactMap(\.string)
            return directories.isEmpty
                ? nil : "允许访问 \(directories.map(\.abbreviatingHome).joined(separator: "、"))"
        case "setMode":
            return switch suggestion["mode"].string {
            case "acceptEdits": "自动接受编辑"
            default: nil
            }
        default:
            return nil
        }
    }

    private func subject(directory: String) -> ApprovalRequest.Subject {
        switch toolName {
        case "Bash":
            .command(input["command"].string ?? "", directory: directory)
        case _ where ToolMapping.editTools.contains(toolName):
            .fileChanges(proposedChanges(directory: directory))
        case "ExitPlanMode":
            .plan(input["plan"].string ?? "")
        case "AskUserQuestion":
            .questions(questions)
        default:
            .tool(name: toolName, input: input.prettyText)
        }
    }

    private var questions: [UserQuestion] {
        (input["questions"].array ?? []).compactMap { entry in
            guard let text = entry["question"].string else { return nil }
            let options = (entry["options"].array ?? []).compactMap { option in
                option["label"].string.map { UserQuestion.Option(label: $0, detail: option["description"].string) }
            }
            // The CLI keys answers by the question text.
            return UserQuestion(
                id: text, header: entry["header"].string, question: text,
                options: options, allowsMultiple: entry["multiSelect"].bool ?? false
            )
        }
    }

    /// The change against the file as it is now, which gives real line numbers.
    private func proposedChanges(directory: String) -> [FileChange] {
        guard let path = ToolMapping.path(in: input) else { return [] }
        let url = URL(filePath: path, relativeTo: URL(filePath: directory, directoryHint: .isDirectory))
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let current = size.flatMap { $0 <= Self.diffSizeLimit ? try? String(contentsOf: url, encoding: .utf8) : nil }

        if toolName == "Write", size == nil || current != nil {
            return [.comparing(path: path, old: current, new: input["content"].string ?? "")]
        }
        if toolName == "Edit" || toolName == "MultiEdit", let current {
            var updated = current
            for edit in input["edits"].array ?? [input] {
                guard let old = edit["old_string"].string, let new = edit["new_string"].string,
                      let range = updated.range(of: old)
                else { return ToolMapping.inputChanges(name: toolName, path: path, input: input) }
                if edit["replace_all"].bool == true {
                    updated = updated.replacingOccurrences(of: old, with: new)
                } else {
                    updated.replaceSubrange(range, with: new)
                }
            }
            return [.comparing(path: path, old: current, new: updated)]
        }
        return ToolMapping.inputChanges(name: toolName, path: path, input: input)
    }
}
