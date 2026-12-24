import AgentCore
import Foundation
import ProcessKit
import Synchronization
import TestSupport

@testable import CodexProvider

/// A hand-written app-server: answers requests with canned results and lets the test send the rest.
final class FakeCodex: Sendable {
    typealias Handler = @Sendable (_ params: JSON) -> JSON

    private struct State {
        var handlers: [String: Handler]
        var transports: [ScriptedTransport] = []
        var lastThread = 0
        var lastTurn = 0
    }

    private let state: Mutex<State>

    init(_ handlers: [String: Handler] = [:]) {
        state = Mutex(State(handlers: handlers))
    }

    /// One transport per app-server process the provider started.
    var processes: [ScriptedTransport] { state.withLock(\.transports) }
    var transport: ScriptedTransport { processes.last! }

    func provider(interruptTimeout: Duration = .seconds(10)) -> CodexProvider {
        CodexProvider(interruptTimeout: interruptTimeout) {
            let transport = ScriptedTransport { [self] message, transport in answer(message, on: transport) }
            self.state.withLock { $0.transports.append(transport) }
            return transport
        }
    }

    func notify(_ method: String, _ params: JSON) {
        transport.emit(["method": method, "params": params])
    }

    func request(_ id: Int, _ method: String, _ params: JSON) {
        transport.emit(["id": id, "method": method, "params": params])
    }

    /// The parameters of every request or notification of `method`, over all processes.
    func sent(_ method: String) -> [JSON] {
        processes.flatMap(\.sent).filter { $0["method"].string == method }.map { $0["params"] }
    }

    /// Waits for the provider's answer to the server request `id`.
    func reply(to id: Int) async -> JSON? {
        await transport.waitForSent { $0["method"].isNull && $0["id"].int == id }
    }

    private func answer(_ message: JSON, on transport: ScriptedTransport) {
        guard let method = message["method"].string, !message["id"].isNull else { return }
        let id = message["id"]
        if let handler = state.withLock({ $0.handlers[method] }) {
            let result = handler(message["params"])
            // A handler words a failure as `{"error": …}` and silence as `null`.
            if !result["error"].isNull {
                transport.emit(["id": id, "error": result["error"]])
            } else if !result.isNull {
                transport.emit(["id": id, "result": result])
            }
            return
        }
        switch method {
        case "thread/start":
            let number = state.withLock { $0.lastThread += 1; return $0.lastThread }
            transport.emit(["id": id, "result": ["thread": ["id": "thread-\(number)"] as JSON] as JSON])
        case "turn/start":
            let number = state.withLock { $0.lastTurn += 1; return $0.lastTurn }
            let turn: JSON = ["id": "turn-\(number)"]
            transport.emit(["id": id, "result": ["turn": turn] as JSON])
            transport.emit([
                "method": "turn/started",
                "params": ["threadId": message["params"]["threadId"], "turn": turn] as JSON,
            ])
        default:
            transport.emit(["id": id, "result": [:] as JSON])
        }
    }
}

func configuration(resuming: String? = nil, mode: PermissionMode = .ask) -> SessionConfiguration {
    SessionConfiguration(
        directory: FileManager.default.temporaryDirectory.path, resuming: resuming,
        settings: TurnSettings(permissionMode: mode)
    )
}

func fixture(_ name: String) throws -> String {
    let url = Bundle.module.url(forResource: name, withExtension: "log", subdirectory: "Fixtures")!
    return try String(contentsOf: url, encoding: .utf8)
}

extension EventCollector {
    var approvals: [ApprovalRequest] {
        events.compactMap { if case .approvalRequested(let request) = $0 { request } else { nil } }
    }

    var resolvedApprovals: [String] {
        events.compactMap { if case .approvalResolved(let id) = $0 { id } else { nil } }
    }

    /// Waits for the `count`-th approval request.
    func approval(_ count: Int = 1) async -> ApprovalRequest? {
        for _ in 0..<1_000 {
            if approvals.count >= count { return approvals[count - 1] }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    func waitUntilFinished() async -> Bool {
        for _ in 0..<1_000 {
            if isFinished { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}

extension [TranscriptItem] {
    var tools: [ToolCall] {
        compactMap { if case .tool(let call) = $0.content { call } else { nil } }
    }

    var notices: [Notice] {
        compactMap { if case .notice(let notice) = $0.content { notice } else { nil } }
    }

    var assistantTexts: [String] {
        compactMap { if case .assistant(let message) = $0.content { message.text } else { nil } }
    }

    var turnEnds: [TurnSummary] {
        compactMap { if case .turnEnd(let summary) = $0.content { summary } else { nil } }
    }
}
