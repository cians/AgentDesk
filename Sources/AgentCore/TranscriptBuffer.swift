import Foundation

/// Accumulates `AgentEvent`s into an ordered transcript.
public struct TranscriptBuffer: Sendable {
    public private(set) var items: [TranscriptItem] = []
    private var positions: [String: Int] = [:]

    public init(_ items: [TranscriptItem] = []) {
        items.forEach { upsert($0) }
    }

    public subscript(id: String) -> TranscriptItem? {
        positions[id].map { items[$0] }
    }

    public mutating func upsert(_ item: TranscriptItem) {
        if let position = positions[item.id] {
            items[position] = item
        } else {
            positions[item.id] = items.count
            items.append(item)
        }
    }

    public mutating func append(_ delta: String, to id: String) {
        guard let position = positions[id] else { return }
        switch items[position].content {
        case .assistant(var message):
            message.text += delta
            items[position].content = .assistant(message)
        case .reasoning(var reasoning):
            reasoning.text += delta
            items[position].content = .reasoning(reasoning)
        case .tool(var call):
            call.output = (call.output ?? "") + delta
            items[position].content = .tool(call)
        case .user, .plan, .notice, .turnEnd:
            break
        }
    }

    /// Applies the events that change transcript content; ignores the rest.
    public mutating func apply(_ event: AgentEvent) {
        switch event {
        case .item(let item): upsert(item)
        case .textDelta(let id, let delta): append(delta, to: id)
        default: break
        }
    }
}
