import AgentCore
import Foundation
import Testing
@testable import AgentDesk
@testable import TranscriptUI

/// Every app model owns two web views, so these run one after the other.
@Suite(.serialized)
struct AppModelTests {
    let app = TestApp()

    /// What the transcript view shows, whichever conversation it comes from.
    private var visibleTexts: [String] { app.model.transcriptController.items.texts }

    // MARK: New sessions

    @Test func newSessionBecomesTheSelectedConversation() async {
        let conversation = app.startSession("hello")
        await eventually { app.claude.live.first?.sent == ["hello"] }
        #expect(app.model.selectedKey == SessionKey(.claude, "new-1"))
        #expect(app.model.currentConversation === conversation)
        #expect(app.model.newSessionDraft.isEmpty)
        app.claude.live[0].say("answer")
        await eventually { visibleTexts == ["hello", "answer"] }
    }

    @Test func sessionLeftWhileItStartsKeepsToItself() async {
        let other = await app.list("other", of: app.codex)
        app.claude.startGate.close()
        let conversation = app.startSession("hello")
        await eventually { app.claude.startGate.waiterCount == 1 }
        _ = await app.open(other)
        #expect(app.model.busyCount == 1)

        app.claude.startGate.open()
        await eventually { app.claude.live.first?.sent == ["hello"] }
        app.claude.live[0].say("answer")
        await eventually { conversation.texts == ["hello", "answer"] }
        #expect(visibleTexts.isEmpty)
        #expect(app.model.selectedKey == other)
        #expect(app.model.conversations[SessionKey(.claude, "new-1")] === conversation)
        app.model.open(conversation.key!)
        #expect(visibleTexts == ["hello", "answer"])
    }

    @Test func messageOfASessionThatDidNotStartIsGivenBack() async {
        app.claude.startGate.close()
        let conversation = app.startSession("hello")
        await eventually { app.claude.startGate.waiterCount == 1 }
        conversation.submit(UserInput(text: "and this"))
        app.model.showNewSession()
        app.model.newSessionDraft.text = "something else"

        app.claude.startGate.fail(.requestFailed("no network"))
        await eventually { app.model.alert != nil }
        #expect(app.model.newSessionDraft.text == "hello\n\nand this\n\nsomething else")
        #expect(app.model.busyCount == 0)
    }

    @Test func visibleSessionThatDidNotStartGivesItsMessageBackWhenLeft() async {
        app.claude.startGate.close()
        let conversation = app.startSession("hello")
        await eventually { app.claude.startGate.waiterCount == 1 }
        app.claude.startGate.fail(.requestFailed("no network"))
        await eventually { !conversation.isRunning }
        #expect(app.model.currentConversation === conversation)
        #expect(app.model.alert == nil)
        app.model.showNewSession()
        #expect(app.model.newSessionDraft.text == "hello")
    }

    // MARK: Conversations opened before

    @Test func returningToASessionContinuedElsewhereReloadsIt() async {
        let first = await app.list("first", of: app.claude)
        let second = await app.list("second", of: app.claude)
        let conversation = await app.open(first)
        _ = await app.open(second)
        app.claude.history = { SessionHistory(items: [.answer("from the terminal")]) }
        _ = await app.list("first", of: app.claude, updatedAt: .now + 60)
        #expect(conversation.texts.isEmpty)
        app.model.open(first)
        await eventually { conversation.texts == ["from the terminal"] }
    }

    @Test func onlyIdleSessionsAreDisconnected() async {
        var conversations: [Conversation] = []
        for index in 1...6 {
            conversations.append(app.startSession("\(index)"))
            await eventually { app.claude.live.count == index && app.claude.live[index - 1].sent.count == 1 }
            // The first two stay busy.
            if index == 2 { app.claude.live[1].report(agent: "a", .running) }
            if index > 1 { app.claude.live[index - 1].finishTurn() }
            await eventually { index == 1 || !conversations[index - 1].isRunning }
            app.model.showNewSession()
        }
        await eventually { app.claude.live[2].isClosed }
        #expect(app.claude.live.map(\.isClosed) == [false, false, true, false, false, false])
        #expect(app.model.busyCount == 2)
    }

    @Test func archivingEndsTheSession() async {
        let conversation = app.startSession("hello")
        await eventually { app.claude.live.first?.sent == ["hello"] }
        app.model.archive(conversation.key!)
        await eventually { app.claude.live[0].isClosed }
        #expect(app.claude.live[0].interruptCount == 1)
        #expect(app.model.currentConversation == nil)
        #expect(app.model.busyCount == 0)
    }

    // MARK: Executable paths

    @Test func newPathConcernsOnlyItsClient() async {
        let codexSession = await app.list("other", of: app.codex)
        let codexConversation = await app.open(codexSession)
        codexConversation.draft.text = "unfinished"
        let conversation = app.startSession("hello")
        await eventually { app.claude.live.first?.sent == ["hello"] }

        await app.model.setExecutablePath("/opt/claude", of: .claude)
        let (old, new) = (app.instances[.claude]![0], app.instances[.claude]![1])
        #expect(app.model.provider(.claude) === new)
        #expect(app.model.provider(.codex) === app.instances[.codex]![0])
        #expect(app.model.conversations[codexSession] === codexConversation)
        #expect(codexConversation.draft.text == "unfinished")

        // The running turn stays with the old process, which goes when it is done.
        #expect(old.shutdownCount == 0)
        #expect(conversation.isRunning)
        old.live[0].finishTurn()
        await eventually { old.shutdownCount == 1 }
        conversation.submit(UserInput(text: "again"))
        await eventually { new.live.first?.sent == ["again"] }
        #expect(new.shutdownCount == 0)
        #expect(app.instances[.codex]!.allSatisfy { $0.shutdownCount == 0 })
    }

    @Test func unusedClientIsShutDownRightAway() async {
        await app.model.setExecutablePath("/opt/claude", of: .claude)
        #expect(app.instances[.claude]![0].shutdownCount == 1)
        #expect(app.model.executablePath(of: .claude) == "/opt/claude")
    }
}
