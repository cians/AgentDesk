import AgentCore
import Foundation

/// A server request waiting for the user, and how to word the answer it expects.
struct CodexApproval: Sendable {
    enum Outcome {
        case ask(CodexApproval)
        /// Nothing the user can be shown would satisfy the request; answer and say so.
        case refuse(result: JSON, explanation: String)
        case unsupported
    }

    private enum Shape: Sendable {
        /// Commands and file changes. `denial` is "cancel" (which also stops the turn) when the
        /// server does not offer "decline".
        case decision(canGrantSession: Bool, denial: String)
        case questions
        case permissions(requested: JSON)
        case elicitation(content: JSON)
    }

    struct Reply {
        var result: JSON
        /// What the user wrote when denying, still to be delivered to the running turn.
        var feedback: String?
    }

    private static let sessionGrantLabel = "本会话内不再询问"

    var request: ApprovalRequest
    /// The JSON-RPC ID of the server request.
    var rpcID: JSON
    private var shape: Shape

    func reply(to decision: ApprovalDecision) -> Reply? {
        switch shape {
        case .decision(let canGrantSession, let denial):
            switch decision {
            case .allow: return Reply(result: ["decision": "accept"])
            case .allowForSession: return Reply(result: ["decision": canGrantSession ? "acceptForSession" : "accept"])
            case .deny(let feedback):
                return Reply(result: ["decision": denial], feedback: denial == "cancel" ? nil : feedback?.nonBlank)
            case .answers: return nil
            }

        case .questions:
            switch decision {
            case .answers(let answers):
                let encoded = answers.mapValues { ["answers": $0] as JSON }
                return Reply(result: ["answers": encoded])
            case .deny(let feedback):
                return Reply(result: ["answers": [:] as JSON], feedback: feedback?.nonBlank)
            case .allow, .allowForSession: return nil
            }

        case .permissions(let requested):
            var granted: JSON = [:]
            for name in ["network", "fileSystem"] where !requested[name].isNull {
                granted = granted.setting(name, to: requested[name])
            }
            switch decision {
            case .allow: return Reply(result: ["permissions": granted, "scope": "turn"])
            case .allowForSession: return Reply(result: ["permissions": granted, "scope": "session"])
            case .deny(let feedback):
                return Reply(result: ["permissions": [:] as JSON, "scope": "turn"], feedback: feedback?.nonBlank)
            case .answers: return nil
            }

        case .elicitation(let content):
            switch decision {
            case .allow, .allowForSession:
                return Reply(result: ["action": "accept", "content": content])
            case .deny(let feedback):
                return Reply(result: ["action": "decline", "content": JSON.null], feedback: feedback?.nonBlank)
            case .answers: return nil
            }
        }
    }

    /// - Parameter changes: The changes of the file change item the request refers to.
    static func make(method: String, params: JSON, requestID: JSON, changes: [FileChange]) -> Outcome {
        func ask(
            _ subject: ApprovalRequest.Subject, shape: Shape, reason: String? = nil, grantable: Bool = false
        ) -> Outcome {
            .ask(CodexApproval(
                request: ApprovalRequest(
                    id: UUID().uuidString,
                    itemID: params["itemId"].string,
                    subject: subject,
                    reason: reason ?? params["reason"].string,
                    sessionGrantLabel: grantable ? sessionGrantLabel : nil
                ),
                rpcID: requestID,
                shape: shape
            ))
        }

        switch method {
        case "item/commandExecution/requestApproval":
            // Offered choices may be strings or objects; the objects persist rules on disk and
            // are never used.
            let offered = params["availableDecisions"].array?.compactMap(\.string)
            let grantable = offered?.contains("acceptForSession") ?? true
            let shape = Shape.decision(
                canGrantSession: grantable, denial: offered?.contains("decline") == false ? "cancel" : "decline"
            )
            let command = params["command"].string
            let directory = params["cwd"].string
            var subject = ApprovalRequest.Subject.command(
                command.map { CodexItemMapper.readableCommand($0, actions: params["commandActions"]) } ?? "",
                directory: directory
            )
            var reason = params["reason"].string
            if let host = params["networkApprovalContext"]["host"].string {
                reason = ["请求访问网络：\(host)", reason].compactMap(\.self).joined(separator: "\n")
                if command == nil { subject = .tool(name: "网络访问", input: host) }
            }
            return ask(subject, shape: shape, reason: reason, grantable: grantable)

        case "item/fileChange/requestApproval":
            let root = params["grantRoot"].string.map { "请求写入目录：\($0)" }
            return ask(
                .fileChanges(changes), shape: .decision(canGrantSession: true, denial: "decline"),
                reason: params["reason"].string ?? root, grantable: true
            )

        case "item/tool/requestUserInput":
            let questions = (params["questions"].array ?? []).compactMap { question -> UserQuestion? in
                guard let id = question["id"].string else { return nil }
                return UserQuestion(
                    id: id,
                    header: question["header"].string,
                    question: question["question"].string ?? "",
                    options: (question["options"].array ?? []).compactMap { option in
                        option["label"].string.map {
                            UserQuestion.Option(label: $0, detail: option["description"].string)
                        }
                    }
                )
            }
            guard !questions.isEmpty else { return .unsupported }
            return ask(.questions(questions), shape: .questions)

        case "item/permissions/requestApproval":
            let permissions = params["permissions"]
            return ask(
                .tool(name: "权限申请", input: permissions.prettyText),
                shape: .permissions(requested: permissions), grantable: true
            )

        case "mcpServer/elicitation/request":
            let server = params["serverName"].string ?? "MCP"
            let message = params["message"].string ?? ""
            switch params["mode"].string {
            case "url":
                let input = [message, params["url"].string].compactMap(\.self).joined(separator: "\n")
                return ask(.tool(name: server, input: input), shape: .elicitation(content: .null))
            // Without required fields an empty form is a valid answer, i.e. a plain confirmation.
            case "form" where params["requestedSchema"]["required"].array?.isEmpty ?? true:
                return ask(.tool(name: server, input: message), shape: .elicitation(content: [:]))
            default:
                return .refuse(
                    result: ["action": "decline", "content": JSON.null],
                    explanation: "MCP 服务器 \(server) 请求填写表单，AgentDesk 暂不支持，已拒绝。"
                )
            }

        default:
            return .unsupported
        }
    }
}

extension String {
    fileprivate var nonBlank: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
