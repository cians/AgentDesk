import AgentCore
import Foundation
import ProcessKit
import SQLite3
import Synchronization
import TestSupport
import Testing

@testable import AntigravityProvider

/// A temporary directory standing in for `~/.gemini`, removed when the test ends.
final class GeminiDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "agy-tests-\(UUID().uuidString)")
        for store in AntigravityStore.allCases {
            try FileManager.default.createDirectory(
                at: url.appending(path: "\(store.rawValue)/conversations"), withIntermediateDirectories: true
            )
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    /// An existing directory to run sessions in.
    var workspace: String {
        url.path(percentEncoded: false)
    }

    func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: file)
    }

    func execute(_ sql: String, store: AntigravityStore) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(store.summariesDatabase(in: url).path(percentEncoded: false), &database) == SQLITE_OK)
        // As the client does: a reader may hold a lock for a moment.
        sqlite3_busy_timeout(database, 2_000)
        var message: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(database, sql, nil, nil, &message)
        try #require(status == SQLITE_OK, "\(message.map { String(cString: $0) } ?? "")")
    }

    /// The summary table of current clients; `older` lacks the columns added later.
    func createSummaries(store: AntigravityStore, older: Bool = false) throws {
        try execute("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '', preview TEXT NOT NULL DEFAULT '',
                step_count INTEGER NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL,
                workspace_uris TEXT NOT NULL, app_data_dir TEXT NOT NULL DEFAULT '',
                killed numeric NOT NULL DEFAULT false, parent_conversation_id TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT 'CASCADE_RUN_STATUS_IDLE',
                not_fully_idle numeric NOT NULL DEFAULT false, raw_summary BLOB
                \(older ? "" : ", non_top_level NUMERIC NOT NULL DEFAULT 0, project_id TEXT NOT NULL DEFAULT ''")
            );
            """, store: store)
    }

    func addSummary(
        _ id: String,
        to store: AntigravityStore,
        title: String = "",
        preview: String = "hello",
        steps: Int = 2,
        modified: String = "2026-12-20 10:00:00.5+00:00",
        workspace: String = #"["file:///Users/me/demo"]"#,
        owner: String? = nil,
        killed: Int = 0,
        parent: String = "",
        extra: (column: String, value: String)? = nil
    ) throws {
        func quoted(_ value: String) -> String { "'\(value.replacingOccurrences(of: "'", with: "''"))'" }
        try execute("""
            INSERT INTO conversation_summaries (conversation_id, title, preview, step_count, last_modified_time,
                workspace_uris, app_data_dir, killed, parent_conversation_id\(extra.map { ", \($0.column)" } ?? ""))
            VALUES (\(quoted(id)), \(quoted(title)), \(quoted(preview)), \(steps), \(quoted(modified)),
                \(quoted(workspace)), \(quoted(owner ?? store.rawValue)), \(killed), \(quoted(parent))
                \(extra.map { ", \($0.value)" } ?? ""));
            """, store: store)
    }
}

/// Stands in for the `agy` program. Each server start gets its own `ScriptedTransport`.
final class FakeAgy: Sendable {
    typealias Responder = @Sendable (JSON, ScriptedTransport) -> Void

    private let state = Mutex<[(arguments: [String], transport: ScriptedTransport)]>([])
    private let responder: Responder
    let commands: @Sendable ([String]) async throws -> CommandResult

    init(
        commands: @escaping @Sendable ([String]) async throws -> CommandResult = { _ in
            CommandResult(exitCode: 1, output: "")
        },
        responder: @escaping Responder = FakeAgy.standardResponder()
    ) {
        self.commands = commands
        self.responder = responder
    }

    var launcher: AgyLauncher {
        AgyLauncher(
            locate: { URL(filePath: "/usr/local/bin/agy") },
            run: commands,
            connect: { arguments in
                let transport = ScriptedTransport(onSend: self.responder)
                self.state.withLock { $0.append((arguments, transport)) }
                return transport
            }
        )
    }

    var starts: [[String]] { state.withLock { $0.map(\.arguments) } }

    func transport(_ number: Int = 0) throws -> ScriptedTransport {
        try #require(state.withLock { $0.count > number ? $0[number].transport : nil })
    }

    func provider(_ gemini: GeminiDirectory, interruptTimeout: Duration = .seconds(10)) -> AntigravityProvider {
        AntigravityProvider(
            launcher: launcher, geminiDirectory: gemini.url, interruptTimeout: interruptTimeout,
            pollInterval: .milliseconds(20)
        )
    }

    /// Answers everything except `session/prompt`, which each test plays itself.
    static func standardResponder(
        load: @escaping @Sendable (String, ScriptedTransport) -> Void = { _, _ in }
    ) -> Responder {
        let sessions = Mutex(0)
        return { message, transport in
            guard let method = message["method"].string, !message["id"].isNull else { return }
            let sessionID = message["params"]["sessionId"].string ?? ""
            switch method {
            case "initialize":
                transport.emit(response(message, ["protocolVersion": 1]))
            case "session/new":
                let number = sessions.withLock { $0 += 1; return $0 }
                transport.emit(response(message, [
                    "sessionId": "session-\(number)", "configOptions": configOptions(),
                ]))
            case "session/resume":
                transport.emit(response(message, ["configOptions": configOptions()]))
            case "session/set_config_option":
                let id = message["params"]["configId"].string ?? ""
                let value = message["params"]["value"].string ?? ""
                transport.emit(response(message, ["configOptions": configOptions([id: value])]))
            case "session/load":
                load(sessionID, transport)
                transport.emit(response(message, [:]))
                transport.emit(update(sessionID, ["sessionUpdate": "usage_update", "used": 100, "size": 1000]))
            case "session/close":
                transport.emit(response(message, [:]))
            default:
                break
            }
        }
    }

    static func configOptions(_ current: [String: String] = [:]) -> JSON {
        let options = [
            ("model", "model-a", ["model-a", "model-b"]),
            ("thought_level", "high", ["low", "high"]),
            ("mode", "default", ["default", "accept-edits", "auto", "plan"]),
        ]
        return JSON(raw: options.map { id, fallback, values in
            let option: JSON = [
                "id": id, "currentValue": current[id] ?? fallback,
                "options": JSON(raw: values.map { (["value": $0] as JSON).raw }),
            ]
            return option.raw
        })
    }
}

func response(_ request: JSON, _ result: JSON) -> JSON {
    ["jsonrpc": "2.0", "id": request["id"], "result": result]
}

func failure(_ request: JSON, code: Int, _ message: String) -> JSON {
    ["jsonrpc": "2.0", "id": request["id"], "error": ["code": code, "message": message] as JSON]
}

func update(_ sessionID: String, _ update: JSON) -> JSON {
    ["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": sessionID, "update": update] as JSON]
}

func chunk(_ text: String, id: String? = nil, thought: Bool = false) -> JSON {
    [
        "sessionUpdate": thought ? "agent_thought_chunk" : "agent_message_chunk",
        "content": ["type": "text", "text": text] as JSON,
        "messageId": id,
    ]
}

func commandCall(_ callID: String, status: String, command: String = "ls") -> JSON {
    [
        "sessionUpdate": "tool_call", "toolCallId": callID, "name": "run_command", "kind": "execute",
        "status": status, "title": command, "rawInput": ["CommandLine": command] as JSON,
    ]
}

func permission(
    _ sessionID: String, requestID: String, toolCall: JSON,
    options: [(id: String, kind: String, name: String)] = [
        ("allow", "allow_once", "Allow"), ("deny", "reject_once", "Deny"),
    ]
) -> JSON {
    let offered = JSON(raw: options.map { (["optionId": $0.id, "kind": $0.kind, "name": $0.name] as JSON).raw })
    return [
        "jsonrpc": "2.0", "id": requestID, "method": "session/request_permission",
        "params": ["sessionId": sessionID, "toolCall": toolCall, "options": offered] as JSON,
    ]
}

/// The `session/prompt` requests sent so far, waiting for the `count`-th.
func prompt(_ count: Int = 1, on transport: ScriptedTransport) async throws -> JSON {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        let prompts = transport.sent.filter { $0["method"].string == "session/prompt" }
        if prompts.count >= count { return prompts[count - 1] }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw AgentError.requestFailed("prompt \(count) was never sent")
}

extension EventCollector {
    var approvals: [ApprovalRequest] {
        events.compactMap { if case .approvalRequested(let request) = $0 { request } else { nil } }
    }

    func approval(_ count: Int = 1) async throws -> ApprovalRequest {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if approvals.count >= count { return approvals[count - 1] }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw AgentError.requestFailed("approval \(count) never arrived")
    }

    /// Waits until the first tool call of the transcript has `status`.
    func toolStatus(_ status: ToolCall.Status) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if tools.first?.status == status { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    var tools: [ToolCall] {
        transcript.compactMap { if case .tool(let call) = $0.content { call } else { nil } }
    }

    var answers: [String] {
        transcript.compactMap { if case .assistant(let message) = $0.content { message.text } else { nil } }
    }
}
