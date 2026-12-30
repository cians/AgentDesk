import AgentCore
import Foundation
import ProcessKit
import Synchronization
import TestSupport
@testable import ClaudeProvider

/// A provider whose processes are scripted transports, with a throw-away projects directory.
final class Harness: Sendable {
    let provider: ClaudeProvider
    let directory: URL
    private let launches: Launches

    private final class Launches: Sendable {
        let made = Mutex<[(arguments: [String], environment: [String: String], transport: ScriptedTransport)]>([])
    }

    /// - Parameter onSend: Sees every message first; return `true` to suppress the default answer.
    init(
        initialization: JSON = ["commands": [["name": "compact", "description": "压缩", "argumentHint": ""] as JSON]],
        interruptTimeout: Duration = .seconds(10),
        onSend: (@Sendable (JSON, ScriptedTransport) -> Bool)? = nil
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "claude-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let launches = Launches()
        self.directory = directory
        self.launches = launches
        provider = ClaudeProvider(projectsDirectory: directory, interruptTimeout: interruptTimeout) { arguments, environment, _ in
            let transport = ScriptedTransport { message, transport in
                if onSend?(message, transport) == true { return }
                guard message["type"].string == "control_request" else { return }
                let isInitialize = message["request"]["subtype"].string == "initialize"
                transport.emit(Script.success(message, isInitialize ? initialization : [:]))
            }
            launches.made.withLock { $0.append((arguments, environment, transport)) }
            return transport
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    var transport: ScriptedTransport { launches.made.withLock { $0.last!.transport } }
    var arguments: [String] { launches.made.withLock { $0.last!.arguments } }
    var environment: [String: String] { launches.made.withLock { $0.last!.environment } }

    func start(
        resuming: String? = nil, settings: TurnSettings = TurnSettings(), hostTools: HostTools? = nil
    ) async throws -> (any AgentSession, EventCollector) {
        let session = try await provider.startSession(SessionConfiguration(
            directory: directory.path, resuming: resuming, settings: settings, hostTools: hostTools
        ))
        return (session, EventCollector(session.events))
    }

    /// Writes a session file into the projects directory.
    @discardableResult
    func store(_ records: [JSON], session: String, project: String = "-Users-me-demo") throws -> URL {
        let folder = directory.appending(path: project, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(session).jsonl")
        try Data(records.map { $0.text + "\n" }.joined().utf8).write(to: url)
        return url
    }
}

/// Builders for the CLI's side of the conversation.
enum Script {
    static func success(_ request: JSON, _ response: JSON) -> JSON {
        [
            "type": "control_response",
            "response": ["subtype": "success", "request_id": request["request_id"], "response": response] as JSON,
        ]
    }

    static func stream(_ event: JSON) -> JSON {
        ["type": "stream_event", "event": event, "parent_tool_use_id": JSON.null]
    }

    static func toolUse(_ id: String, _ name: String, _ input: JSON, message: String = "msg_1") -> JSON {
        assistant(message, ["type": "tool_use", "id": id, "name": name, "input": input])
    }

    static func assistant(_ id: String, _ block: JSON) -> JSON {
        [
            "type": "assistant", "parent_tool_use_id": JSON.null,
            "message": ["id": id, "model": "claude-haiku-5-5", "content": [block]] as JSON,
        ]
    }

    static func toolResult(_ id: String, _ content: String, isError: Bool = false) -> JSON {
        let block: JSON = ["type": "tool_result", "tool_use_id": id, "content": content, "is_error": isError]
        return [
            "type": "user", "parent_tool_use_id": JSON.null,
            "message": ["role": "user", "content": [block]] as JSON,
        ]
    }

    static func permission(
        _ requestID: String, tool: String, input: JSON, call: String, suggestions: [JSON] = []
    ) -> JSON {
        let request: JSON = [
            "subtype": "can_use_tool", "tool_name": tool, "input": input, "tool_use_id": call,
            "permission_suggestions": suggestions,
        ]
        return ["type": "control_request", "request_id": requestID, "request": request]
    }

    static let success: JSON = ["type": "result", "subtype": "success", "is_error": false, "duration_ms": 5]
}

/// Records of a session file.
enum Record {
    static func prompt(
        _ uuid: String, _ text: String, parent: String? = nil, second: Int = 0, extra: [String: JSON] = [:]
    ) -> JSON {
        var record = base("user", uuid, parent: parent, second: second)
        record = record.setting("message", to: ["role": "user", "content": text] as JSON)
        for (key, value) in extra { record = record.setting(key, to: value) }
        return record
    }

    static func reply(
        _ uuid: String, message: String, parent: String? = nil, block: JSON? = nil, text: String = "好的",
        model: String = "claude-haiku-5-5", second: Int = 1, usage: JSON = .null
    ) -> JSON {
        let body: JSON = [
            "id": message, "model": model,
            "content": [block ?? ["type": "text", "text": text] as JSON], "usage": usage,
        ]
        return base("assistant", uuid, parent: parent, second: second)
            .setting("message", to: body)
            .setting("effort", to: "low")
    }

    static func result(_ uuid: String, call: String, _ content: String, second: Int = 2) -> JSON {
        base("user", uuid, parent: nil, second: second)
            .setting("message", to: Script.toolResult(call, content)["message"])
    }

    private static func base(_ type: String, _ uuid: String, parent: String?, second: Int) -> JSON {
        [
            "type": type, "uuid": uuid, "parentUuid": parent.map { JSON($0) } ?? JSON.null, "isSidechain": false,
            "cwd": "/Users/me/demo", "entrypoint": "cli",
            "timestamp": String(format: "2026-12-24T10:00:%02d.000Z", second),
        ]
    }
}

func fixture(_ name: String) throws -> Data {
    let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)!
    return try Data(contentsOf: url)
}

extension [TranscriptItem] {
    var calls: [ToolCall] {
        compactMap { if case .tool(let call) = $0.content { call } else { nil } }
    }

    var texts: [String] {
        compactMap { if case .assistant(let message) = $0.content { message.text } else { nil } }
    }

    var turnStatuses: [TurnSummary.Status] {
        compactMap { if case .turnEnd(let summary) = $0.content { summary.status } else { nil } }
    }

    /// The items both the live stream and the history report.
    var replyIDs: [String] {
        compactMap { item in
            switch item.content {
            case .assistant, .reasoning, .tool, .plan: item.id
            default: nil
            }
        }
    }
}

extension EventCollector {
    func approval(_ tool: Int = 1, timeout: Duration = .seconds(5)) async -> ApprovalRequest? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let requests = events.compactMap {
                if case .approvalRequested(let request) = $0 { request } else { nil }
            }
            if requests.count >= tool { return requests[tool - 1] }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }
}
