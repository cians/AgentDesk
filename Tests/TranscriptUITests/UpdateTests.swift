import AgentCore
import Foundation
import Testing
import WebKit
@testable import TranscriptUI

extension WebViewSuites {
    @MainActor @Suite struct UpdateTests {
        @Test func upsertInsertsAndReplaces() async throws {
            let harness = Harness()
            try await harness.show([Make.user("u", "做")])
            harness.controller.upsert(Make.assistant("a", "一"))
            harness.controller.upsert(Make.assistant("b", "二"))
            harness.controller.upsert(Make.assistant("a", "甲"))
            try await harness.settle()
            #expect(try await harness.texts(".assistant .md") == ["甲", "二"])
        }

        @Test func streamingIsCoalesced() async throws {
            let harness = Harness()
            try await harness.show([Make.assistant("a", "", streaming: true)], runningSince: Date())
            try await harness.run("""
                const update = window.transcript.update
                window.updates = 0
                window.transcript.update = payload => { window.updates += 1; update(payload) }
                """)
            let started = ContinuousClock.now
            for _ in 0..<300 {
                harness.controller.append("字", to: "a")
                try await Task.sleep(for: .milliseconds(1))
            }
            let elapsed = ContinuousClock.now - started
            try await harness.settle()

            #expect(try await harness.texts(".assistant .md") == [String(repeating: "字", count: 300)])
            let updates: Int = try await harness.js("return window.updates")
            // At most one per 34 ms, plus the final flush.
            #expect(updates <= Int(elapsed / .milliseconds(34)) + 2)
            #expect(updates >= 1)
        }

        @Test func callsMadeBeforeThePageIsReadyArrive() async throws {
            let harness = Harness()
            #expect(!harness.controller.isReady)
            harness.controller.show([Make.user("u", "早")], sessionID: "s", workingDirectory: nil)
            harness.controller.upsert(Make.assistant("a", "到", streaming: true))
            harness.controller.append("了", to: "a")
            try await harness.settle()
            #expect(try await harness.texts(".bubble-text") == ["早"])
            #expect(try await harness.texts(".assistant .md") == ["到了"])
        }

        @Test func changesForAnEarlierSessionNeverShow() async throws {
            let harness = Harness()
            try await harness.show([Make.assistant("a", "旧", streaming: true)], session: "one")
            // Queued but not yet sent when the session changes.
            harness.controller.append("尾巴", to: "a")
            harness.controller.upsert(Make.assistant("late", "迟到"))
            harness.controller.show([Make.assistant("b", "新")], sessionID: "two", workingDirectory: nil)
            // The old session keeps streaming after it left the screen.
            harness.controller.append("更多", to: "a")
            try await harness.settle()
            #expect(try await harness.texts(".assistant .md") == ["新"])
        }

        @Test func thePageDropsUpdatesFromAnEarlierGeneration() async throws {
            let harness = Harness()
            try await harness.show([Make.assistant("a", "现在")])
            try await harness.run("""
                window.transcript.update(JSON.stringify({generation: 0, operations: [
                    {op: 'upsert', item: {id: 'old', type: 'assistant', data: {text: '过期'}}},
                    {op: 'append', id: 'a', delta: '过期'},
                ]}))
                """)
            try await harness.settle()
            #expect(try await harness.texts(".assistant .md") == ["现在"])
        }

        @Test func clearEmptiesTheTranscript() async throws {
            let harness = Harness()
            try await harness.show([Make.user("u", "做")], runningSince: Date())
            harness.controller.clear()
            try await harness.settle()
            #expect(try await harness.count(".turn, #working:not([hidden])") == 0)
        }

        @Test func theTranscriptComesBackAfterTheWebProcessDies() async throws {
            let harness = Harness()
            try await harness.show([Make.user("u", "在吗")])
            harness.controller.upsert(Make.assistant("a", "在"))
            // Killed from outside, as a real crash is: WebKit does not report kills it was asked for.
            let process = try #require(harness.webView.value(forKey: "_webProcessIdentifier") as? Int32)
            try #require(process > 0)
            kill(process, SIGKILL)

            try await harness.wait("the page to go away") { !harness.controller.isReady }
            try await harness.settle()
            #expect(try await harness.texts(".bubble-text") == ["在吗"])
            #expect(try await harness.texts(".assistant .md") == ["在"])
        }
    }
}
