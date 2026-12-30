import AgentCore
import Foundation
import Synchronization
import Testing
@testable import SessionLibrary

private func sampleState(title: String = "Renamed") -> LibraryState {
    var state = LibraryState()
    var overlay = LibraryState.SessionOverlay()
    overlay.title = title
    overlay.isPinned = true
    overlay.settings = TurnSettings(modelID: "opus", effort: "high", permissionMode: .acceptEdits)
    overlay.lastViewedAt = Date(timeIntervalSinceReferenceDate: 800_000_000.123456)
    state[session: SessionKey(.claude, "a")] = overlay
    var project = LibraryState.ProjectOverlay()
    project.isAdded = true
    project.isCollapsed = true
    state[project: "/code/app"] = project
    state.lastSettings = TurnSettings(permissionMode: .plan)
    state.lastProvider = .codex
    state.executablePaths = ["claude": "/opt/bin/claude"]
    state.showsAutomatedSessions = true
    state.sortsSidebarByActivity = true
    state.sidebarProvider = .codex
    return state
}

private func decode(_ json: String) throws -> LibraryState {
    try JSONDecoder().decode(LibraryState.self, from: Data(json.utf8))
}

/// Records writes and can be told to fail.
private final class Disk: Sendable {
    private struct State {
        var writes: [Data] = []
        var attempts = 0
        var fails = false
    }

    private let state = Mutex(State())

    var writes: [Data] { state.withLock { $0.writes } }
    var attempts: Int { state.withLock { $0.attempts } }
    var fails: Bool {
        get { state.withLock { $0.fails } }
        set { state.withLock { $0.fails = newValue } }
    }

    func write(_ data: Data, to url: URL) throws {
        try state.withLock {
            $0.attempts += 1
            if $0.fails { throw CocoaError(.fileWriteOutOfSpace) }
        }
        try data.write(to: url, options: .atomic)
        // Last, because tests read the file as soon as they see this.
        state.withLock { $0.writes.append(data) }
    }

    func store(_ file: URL, delay: Duration) -> LibraryStore {
        LibraryStore(file: file, delay: delay) { try self.write($0, to: $1) }
    }
}

private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<500 where !condition() {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(condition())
}

@Suite struct LibraryStateTests {
    @Test func sessionToolLimitsAreKeptAndNeverUseless() throws {
        var state = LibraryState()
        state.sessionToolLimits.wakeUps = 50
        state.sessionToolLimits.countsApprovals = false
        #expect(try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state)) == state)
        let odd = try decode(#"{"sessionToolLimits": {"wakeUps": 0, "actions": 35, "countsApprovals": "?"}}"#)
        #expect((odd.sessionToolLimits.wakeUps, odd.sessionToolLimits.actions) == (20, 35))
        #expect(odd.sessionToolLimits.countsApprovals)
        #expect([-5, 0, 37, 100_000].map(SessionToolLimits.clamp) == [1, 1, 37, 9_999])
    }

    @Test func missingKeysUseDefaults() throws {
        #expect(try decode("{}") == LibraryState())
        let state = try decode(#"{"sessions": {"claude:a": {"isPinned": true}}, "projects": {"/p": {"isHidden": true}}}"#)
        #expect(state[session: SessionKey(.claude, "a")].isPinned)
        #expect(!state[session: SessionKey(.claude, "a")].isArchived)
        #expect(state[project: "/p"].isHidden)
        #expect(!state[project: "/p"].isAdded)
    }

    @Test func unknownKeysAndValuesDoNotLoseTheRest() throws {
        let state = try decode(#"""
            {
              "future": [1, 2],
              "lastProvider": "quantum",
              "lastSettings": {"permissionMode": "telepathy"},
              "executablePaths": {"claude": "/bin/claude", "codex": 7},
              "sessions": {
                "claude:a": {"title": "Kept", "colour": "red", "settings": {"permissionMode": "telepathy"}},
                "claude:broken": "not an object",
                "claude:b": {"isPinned": "yes", "isArchived": true}
              },
              "projects": {"/p": {"isAdded": true}, "/q": 3}
            }
            """#)
        #expect(state.lastProvider == nil)
        #expect(state.lastSettings == nil)
        #expect(state.executablePaths == ["claude": "/bin/claude"])
        #expect(state.sessions.keys.sorted() == ["claude:a", "claude:b"])
        #expect(state.sessions["claude:a"]?.title == "Kept")
        #expect(state.sessions["claude:a"]?.settings == nil)
        #expect(state.sessions["claude:b"]?.isArchived == true)
        #expect(state.sessions["claude:b"]?.isPinned == false)
        #expect(state.projects.keys.sorted() == ["/p"])
    }

    @Test(arguments: ["[]", #"{"sessions": []}"#, #"{"projects": "none"}"#, "not json", ""])
    func wrongShapesFail(json: String) {
        #expect(throws: (any Error).self) { try decode(json) }
    }

    @Test func defaultOverlaysAreNotPersisted() throws {
        var state = LibraryState()
        state.sessions["claude:a"] = .init()
        state.projects["/p"] = .init()
        let text = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        #expect(!text.contains("claude:a"))
        #expect(!text.contains("/p"))
    }
}

@Suite struct LibraryStoreTests {
    @Test func roundTripsThroughAReadableFile() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "nested/deeper/library.json")
        let store = LibraryStore(file: file)
        await store.save(sampleState())
        await store.flush()

        #expect(await LibraryStore(file: file).load() == sampleState())
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("\n"))
        #expect(text.contains("\"/code/app\""))
        let keys = ["executablePaths", "lastProvider", "lastSettings", "projects", "sessions"]
        let positions = keys.compactMap { text.range(of: "\"\($0)\"")?.lowerBound }
        #expect(positions.count == keys.count)
        #expect(positions == positions.sorted())
    }

    @Test func missingFileLoadsDefaults() async throws {
        let directory = try TemporaryDirectory()
        let store = LibraryStore(file: directory.url.appending(path: "library.json"))
        #expect(await store.load() == LibraryState())
        #expect(directory.names.isEmpty)
    }

    @Test(arguments: ["{ truncated", #"{"sessions": []}"#])
    func damagedFileIsMovedAside(contents: String) async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "library.json")
        try Data(contents.utf8).write(to: file)

        let store = LibraryStore(file: file)
        #expect(await store.load() == LibraryState())
        let names = directory.names
        #expect(names.count == 1)
        let aside = try #require(names.first)
        #expect(aside.wholeMatch(of: /library\.damaged-\d+\.json/) != nil)
        #expect(try String(contentsOf: directory.url.appending(path: aside), encoding: .utf8) == contents)

        await store.save(sampleState())
        await store.flush()
        #expect(directory.names == [aside, "library.json"].sorted())
    }

    @Test func burstsBecomeOneWriteOfTheLastState() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "library.json")
        let disk = Disk()
        let store = disk.store(file, delay: .milliseconds(50))
        for index in 1...20 {
            await store.save(sampleState(title: "\(index)"))
        }
        try await waitUntil { !disk.writes.isEmpty }
        try await Task.sleep(for: .milliseconds(120))
        #expect(disk.writes.count == 1)
        #expect(await LibraryStore(file: file).load() == sampleState(title: "20"))

        // A later change starts a new timer.
        await store.save(sampleState(title: "later"))
        try await waitUntil { disk.writes.count == 2 }
    }

    @Test func flushWritesImmediatelyAndOnlyOnce() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "library.json")
        let disk = Disk()
        let store = disk.store(file, delay: .seconds(600))
        await store.save(sampleState(title: "first"))
        await store.save(sampleState(title: "second"))
        #expect(disk.writes.isEmpty)
        #expect(await store.load() == sampleState(title: "second"))

        await store.flush()
        await store.flush()
        #expect(disk.writes.count == 1)
        #expect(await LibraryStore(file: file).load() == sampleState(title: "second"))
    }

    /// The timer may fire while `flush` is at work and then wait for its turn.
    @Test func flushingAlsoCancelsATimerThatHasJustFired() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "library.json")
        for index in 1...400 {
            let disk = Disk()
            disk.fails = true
            let store = disk.store(file, delay: .microseconds(100))
            await store.save(sampleState(title: "failed"))
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .microseconds(index / 2) {}
            await store.flush()
            let attempts = disk.attempts
            try await Task.sleep(for: .microseconds(300))
            #expect(disk.attempts == attempts)
        }
    }

    @Test func failedWritesAreRetriedWithTheNextSave() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "library.json")
        let disk = Disk()
        disk.fails = true
        let store = disk.store(file, delay: .milliseconds(20))
        await store.save(sampleState(title: "lost?"))
        await store.flush()
        #expect(disk.writes.isEmpty)

        disk.fails = false
        await store.save(sampleState(title: "newest"))
        try await waitUntil { !disk.writes.isEmpty }
        #expect(await LibraryStore(file: file).load() == sampleState(title: "newest"))
    }

    @Test func unwritableLocationKeepsTheStateUntilItWorks() async throws {
        let directory = try TemporaryDirectory()
        let blocker = directory.url.appending(path: "blocker")
        try Data().write(to: blocker)
        let file = blocker.appending(path: "library.json")

        let store = LibraryStore(file: file)
        await store.save(sampleState())
        await store.flush()

        try FileManager.default.removeItem(at: blocker)
        await store.flush()
        #expect(await LibraryStore(file: file).load() == sampleState())
    }

    @Test func appearanceSurvivesValuesItDoesNotKnow() throws {
        let json = #"{"sessions":{},"projects":{},"executablePaths":{},"appearance":{"textFont":"Songti SC","textSize":99,"spacing":"huge"}}"#
        let state = try JSONDecoder().decode(LibraryState.self, from: Data(json.utf8))
        #expect(state.appearance.textFont == "Songti SC")
        #expect(state.appearance.textSize == 20)
        #expect(state.appearance.spacing == .standard)
        #expect(state.defaultPermissionMode == .auto)
        #expect(try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state)) == state)
    }
}
