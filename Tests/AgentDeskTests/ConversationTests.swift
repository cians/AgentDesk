import AgentCore
import Foundation
import Testing
@testable import AgentDesk

struct ConversationTests {
    let provider = StubProvider()

    /// A conversation with a session, its first turn still running.
    private func running() async -> (Conversation, StubSession) {
        let conversation = Conversation(
            new: provider, directory: "/tmp", settings: TurnSettings(), title: "Test"
        )
        conversation.submit(UserInput(text: "one"))
        await eventually { provider.live.last?.sent == ["one"] }
        return (conversation, provider.live.last!)
    }

    private func idle() async -> (Conversation, StubSession) {
        let (conversation, session) = await running()
        session.finishTurn()
        await eventually { !conversation.isRunning }
        return (conversation, session)
    }

    private func existing() -> Conversation {
        Conversation(
            existing: SessionSummary(key: SessionKey(.claude, "old"), title: "Old", updatedAt: .now),
            agent: provider, directory: "/tmp", settings: TurnSettings()
        )
    }

    // MARK: Queue

    @Test func queuedMessagesFollowOneByOne() async {
        let (conversation, session) = await running()
        conversation.submit(UserInput(text: "two"))
        conversation.submit(UserInput(text: "three"))
        session.finishTurn()
        await eventually { session.sent == ["one", "two"] }
        #expect(conversation.queue.map(\.text) == ["three"])
        session.finishTurn()
        await eventually { session.sent == ["one", "two", "three"] }
        #expect(conversation.queue.isEmpty)
    }

    @Test func stoppingReturnsQueuedMessagesToTheDraft() async {
        let (conversation, session) = await running()
        conversation.submit(UserInput(text: "two"))
        conversation.submit(UserInput(text: "three"))
        conversation.draft.text = "half a thought"
        conversation.interrupt()
        #expect(conversation.draft.text == "two\n\nthree\n\nhalf a thought")
        session.finishTurn(.interrupted)
        await eventually { !conversation.isRunning }
        await settle()
        #expect(session.sent == ["one"])
        #expect(session.interruptCount == 1)
    }

    /// The client takes a moment to stop, and people do not wait for it.
    @Test func messageSentWhileStoppingFollowsTheInterruptedTurn() async {
        let (conversation, session) = await running()
        conversation.interrupt()
        conversation.submit(UserInput(text: "better idea"))
        session.finishTurn(.interrupted)
        await eventually { session.sent == ["one", "better idea"] }
    }

    @Test func failureReturnsQueuedMessagesToTheDraft() async {
        let (conversation, session) = await running()
        conversation.submit(UserInput(text: "two"))
        session.finishTurn(.failed)
        await eventually { !conversation.isRunning }
        #expect(conversation.draft.text == "two")
        #expect(conversation.queue.isEmpty)
        await settle()
        #expect(session.sent == ["one"])
    }

    // MARK: Stop

    @Test func stoppingBeforeTheClientAcceptedTheMessageReachesItAfterwards() async {
        let (conversation, session) = await idle()
        provider.sendGate.close()
        conversation.submit(UserInput(text: "two"))
        await eventually { provider.sendGate.waiterCount == 1 }
        conversation.interrupt()
        await eventually { session.interruptCount == 1 }
        // The client had nothing to interrupt yet.
        provider.sendGate.open()
        await eventually { session.interruptCount == 2 }
    }

    @Test func stoppingWhileConnectingSendsNothing() async {
        provider.startGate.close()
        let conversation = Conversation(new: provider, directory: "/tmp", settings: TurnSettings(), title: "Test")
        conversation.submit(UserInput(text: "one"))
        await eventually { provider.startGate.waiterCount == 1 }
        conversation.interrupt()
        provider.startGate.open()
        await eventually { !conversation.isRunning }
        #expect(provider.live.first?.sent == [])
        // The session exists and can be used.
        conversation.submit(UserInput(text: "two"))
        await eventually { provider.live.first?.sent == ["two"] }
        #expect(provider.live.count == 1)
    }

    // MARK: History

    @Test func messageSentWhileTheHistoryLoadsFollowsIt() async {
        let gate = Gate()
        gate.close()
        provider.history = {
            try await gate.pass()
            return SessionHistory(items: [.answer("earlier")])
        }
        let conversation = existing()
        Task { await conversation.loadHistory() }
        await eventually { gate.waiterCount == 1 }
        conversation.submit(UserInput(text: "now"))
        #expect(provider.live.isEmpty)
        gate.open()
        await eventually { provider.live.first?.sent == ["now"] }
        #expect(conversation.texts == ["earlier", "now"])
    }

    @Test func messageSentWhileReloadingFollowsTheNewHistory() async {
        let (conversation, first) = await idle()
        provider.history = { SessionHistory(items: [.answer("from elsewhere")]) }
        provider.closeGate.close()
        Task { await conversation.reload(from: SessionSummary(key: first.key, title: "Test", updatedAt: .now)) }
        await eventually { provider.closeGate.waiterCount == 1 }
        conversation.submit(UserInput(text: "two"))
        provider.closeGate.open()
        await eventually { provider.live.count == 2 && provider.live[1].sent == ["two"] }
        #expect(conversation.texts == ["from elsewhere", "two"])
    }

    @Test func messageFollowsWhatWasAddedElsewhere() async {
        let (conversation, first) = await running()
        first.finishTurn()
        await eventually { !conversation.isRunning }
        provider.history = { SessionHistory(items: [.answer("from elsewhere")]) }
        provider.changed = .now + 60
        conversation.submit(UserInput(text: "two"))
        await eventually { provider.live.count == 2 && provider.live[1].sent == ["two"] }
        #expect(first.isClosed)
        #expect(conversation.texts == ["from elsewhere", "two"])
        #expect(conversation.isRunning)
    }

    @Test func messageOfASessionLockedElsewhereIsGivenBack() async {
        let conversation = existing()
        await conversation.loadHistory()
        provider.startGate.close()
        conversation.submit(UserInput(text: "hello"))
        await eventually { provider.startGate.waiterCount == 1 }
        provider.startGate.fail(.requestFailed("open elsewhere"))
        await eventually { !conversation.isRunning }
        #expect(conversation.draft.text == "hello")
    }

    @Test func unreadableHistoryReturnsTheMessageAndIsReadAgainOnTheNextOne() async {
        provider.history = { throw AgentError.requestFailed("kaputt") }
        let conversation = existing()
        await conversation.loadHistory()
        guard case .failed = conversation.phase else { return #expect(Bool(false), "\(conversation.phase)") }

        conversation.submit(UserInput(text: "hello"))
        await eventually { conversation.draft.text == "hello" }
        #expect(provider.historyCount == 2)
        #expect(provider.live.isEmpty)

        provider.history = { SessionHistory(items: [.answer("earlier")]) }
        conversation.draft = Draft()
        conversation.submit(UserInput(text: "hello"))
        await eventually { provider.live.first?.sent == ["hello"] }
        #expect(conversation.texts == ["earlier", "hello"])
    }

    // MARK: Background agents

    @Test func workingAgentsKeepTheSessionAlive() async {
        let (conversation, session) = await running()
        session.report(agent: "a", .running)
        session.finishTurn()
        await eventually { !conversation.isRunning }
        #expect(conversation.isBusy)
        await conversation.disconnect()
        await conversation.reload(from: SessionSummary(key: session.key, title: "Test", updatedAt: .now))
        #expect(!session.isClosed)
        #expect(provider.historyCount == 0)

        session.report(agent: "a", .completed)
        await eventually { !conversation.isBusy }
        await conversation.disconnect()
        #expect(session.isClosed)
    }

    /// They belong to a process that may be long gone.
    @Test func agentsTheHistoryCallsRunningDoNotCount() async {
        provider.history = { SessionHistory(items: [.agentCall("a", .running)]) }
        let conversation = existing()
        await conversation.loadHistory()
        #expect(conversation.subagents.runningCount == 1)
        #expect(!conversation.isBusy)
    }

    @Test func endOfTheProcessSettlesEverything() async {
        let (conversation, session) = await running()
        session.report(agent: "a", .running)
        session.emit(.approvalRequested(ApprovalRequest(id: "r", subject: .command("ls", directory: nil))))
        await eventually { conversation.approvals.count == 1 }
        session.die()
        await eventually { !conversation.isBusy }
        #expect(conversation.approvals.isEmpty)
        #expect(conversation.subagents.agent("a")?.status == .cancelled)
        // The next message starts a new process.
        conversation.submit(UserInput(text: "two"))
        await eventually { provider.live.count == 2 && provider.live[1].sent == ["two"] }
    }

    @Test func eventsOfAFormerSessionAreIgnored() async {
        let (conversation, former) = await idle()
        provider.closeGate.close()
        Task { await conversation.disconnect() }
        await eventually { provider.closeGate.waiterCount == 1 }
        conversation.submit(UserInput(text: "two"))
        await eventually { provider.live.last?.sent == ["two"] }
        former.finishTurn()
        await settle()
        #expect(conversation.isRunning)
        provider.closeGate.open()
    }

    // MARK: Closing and replacing the client

    @Test func closingStopsARunningTurn() async {
        let (conversation, session) = await running()
        await conversation.close()
        #expect(session.interruptCount == 1)
        #expect(session.isClosed)
    }

    @Test func closingWhileConnectingClosesTheSessionAsSoonAsItExists() async {
        provider.startGate.close()
        let conversation = existing()
        await conversation.loadHistory()
        conversation.submit(UserInput(text: "one"))
        await eventually { provider.startGate.waiterCount == 1 }
        await conversation.close()
        provider.startGate.open()
        await eventually { provider.live.first?.isClosed == true }
        #expect(provider.live.first?.sent == [])
    }

    @Test func replacementTakesOverBetweenTurns() async {
        let (conversation, session) = await running()
        conversation.submit(UserInput(text: "two"))
        let replacement = StubProvider()
        conversation.use(replacement)
        #expect(conversation.isUsing(provider))
        session.finishTurn()
        await eventually { replacement.live.first?.sent == ["two"] }
        #expect(conversation.isUsing(replacement))
        #expect(replacement.live.first?.key == session.key)
        await eventually { session.isClosed }
    }

    @Test func replacementWaitsForBackgroundAgents() async {
        let (conversation, session) = await running()
        session.report(agent: "a", .running)
        session.finishTurn()
        await eventually { !conversation.isRunning }
        let replacement = StubProvider()
        conversation.use(replacement)
        #expect(conversation.isUsing(provider))
        session.report(agent: "a", .completed)
        await eventually { conversation.isUsing(replacement) && session.isClosed }
    }
}
