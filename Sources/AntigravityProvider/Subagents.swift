import AgentCore
import Foundation
import Synchronization

/// An `invoke_subagent` call, as the calling conversation shows it.
struct SubagentCall: Sendable, Equatable {
    var toolCallID: String
    var role: String
    var prompt: String
    /// Failed and declined calls have no conversation behind them.
    var didNotStart: Bool
}

/// A sub-agent's conversation, as the index lists it.
struct SubagentRecord: Sendable, Equatable {
    var conversationID: String
    var role: String
    var created: Double
    var isRunning: Bool
    var isKilled: Bool
}

/// `agy` does not say which conversation a call started, and may not have created it yet when the
/// call is first shown. An ID must never change, so it names the call and is resolved on reading.
enum SubagentID {
    static func make(conversation: String, toolCallID: String) -> String {
        "\(conversation)/\(toolCallID)"
    }

    static func parse(_ id: String) -> (conversation: String, toolCallID: String)? {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// Pairs calls with conversations: the n-th call for a role started the n-th oldest
    /// conversation with that role. Keys are tool call IDs.
    static func match(_ calls: [SubagentCall], with records: [SubagentRecord]) -> [String: SubagentRecord] {
        var unclaimed = Dictionary(grouping: records.sorted { $0.created < $1.created }, by: \.role)
        return calls.reduce(into: [:]) { result, call in
            guard !call.didNotStart, unclaimed[call.role]?.isEmpty == false else { return }
            result[call.toolCallID] = unclaimed[call.role]?.removeFirst()
        }
    }
}

/// The calls seen in each conversation, shared by live sessions and history. Matching needs all of
/// them: a resumed session only hears of the new ones.
final class SubagentDirectory: Sendable {
    private struct Conversation {
        var calls: [SubagentCall] = []
        /// Whether `calls` starts at the beginning of the conversation.
        var isComplete = false
    }

    private let conversations = Mutex<[String: Conversation]>([:])

    /// - Parameter isComplete: `calls` are all calls from the start of the conversation.
    func record(_ calls: [SubagentCall], of conversationID: String, isComplete: Bool) {
        conversations.withLock { conversations in
            var known = conversations[conversationID] ?? Conversation()
            if isComplete {
                let replayed = Set(calls.map(\.toolCallID))
                known.calls = calls + known.calls.filter { !replayed.contains($0.toolCallID) }
                known.isComplete = true
            } else {
                for call in calls {
                    if let index = known.calls.firstIndex(where: { $0.toolCallID == call.toolCallID }) {
                        known.calls[index] = call
                    } else {
                        known.calls.append(call)
                    }
                }
            }
            conversations[conversationID] = known
        }
    }

    func calls(of conversationID: String) -> [SubagentCall] {
        conversations.withLock { $0[conversationID]?.calls ?? [] }
    }

    func isComplete(_ conversationID: String) -> Bool {
        conversations.withLock { $0[conversationID]?.isComplete ?? false }
    }
}

extension ToolCall.Status {
    /// A sub-agent's state according to the index. `agy` itself does not count a killed conversation as
    /// active, whatever its `status` says; the process that should have updated that may be gone.
    init(subagent record: SubagentRecord) {
        self = record.isKilled ? .cancelled : record.isRunning ? .running : .completed
    }
}
