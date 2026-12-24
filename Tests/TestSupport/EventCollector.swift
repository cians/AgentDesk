import AgentCore
import Foundation

/// Drains a session's event stream in the background and lets tests wait for conditions.
public actor EventCollector {
    public private(set) var events: [AgentEvent] = []
    public private(set) var isFinished = false

    public init(_ stream: AsyncStream<AgentEvent>) {
        Task { [weak self] in
            for await event in stream { await self?.append(event) }
            await self?.finish()
        }
    }

    private func append(_ event: AgentEvent) { events.append(event) }
    private func finish() { isFinished = true }

    /// Waits until some event satisfies `predicate`; returns `nil` after `timeout`.
    public func first(
        timeout: Duration = .seconds(5), where predicate: @Sendable (AgentEvent) -> Bool
    ) async -> AgentEvent? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let match = events.first(where: predicate) { return match }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    /// Waits for the `count`-th `.turnFinished`.
    public func turnResult(_ count: Int = 1, timeout: Duration = .seconds(5)) async -> TurnResult? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let results = events.compactMap { if case .turnFinished(let result) = $0 { result } else { nil } }
            if results.count >= count { return results[count - 1] }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    /// The transcript the app would show: items upserted by ID, with text deltas applied.
    public var transcript: [TranscriptItem] {
        var transcript = TranscriptBuffer()
        for event in events { transcript.apply(event) }
        return transcript.items
    }

    /// The transcript the side panel would show for a sub-agent.
    public func transcript(ofSubagent id: Subagent.ID) -> [TranscriptItem] {
        var transcript = TranscriptBuffer()
        for case .subagent(id, let event) in events { transcript.apply(event) }
        return transcript.items
    }
}
