import AgentCore
import Foundation
import Testing
@testable import SessionLibrary

private let app = "\(testHome)/code/app"
private let web = "\(testHome)/code/web"

private func session(
    _ id: String, _ directory: String? = app, at time: TimeInterval = 100, title: String? = nil,
    provider: ProviderID = .claude, automated: Bool = false, ownProject: Bool = false
) -> SessionSummary {
    SessionSummary(
        key: SessionKey(provider, id), title: title ?? id, directory: directory,
        updatedAt: Date(timeIntervalSince1970: time), isAutomated: automated, isInOwnProject: ownProject)
}

private func build(
    _ sessions: [SessionSummary], _ state: LibraryState = LibraryState(), query: String = "",
    selected: SessionKey? = nil
) -> SidebarContent {
    SidebarContent.build(
        sessions: sessions, state: state, resolver: makeResolver(), query: query, selected: selected)
}

private func state(
    sessions: [String: (inout LibraryState.SessionOverlay) -> Void] = [:],
    projects: [String: (inout LibraryState.ProjectOverlay) -> Void] = [:]
) -> LibraryState {
    var state = LibraryState()
    for (id, change) in sessions {
        change(&state[session: SessionKey(.claude, id)])
    }
    for (path, change) in projects {
        change(&state[project: path])
    }
    return state
}

private func ids(_ rows: [SidebarContent.Row]) -> [String] { rows.map(\.session.key.id) }

@Suite struct SidebarContentTests {
    @Test func groupsByProjectAndKeepsTheRestUnfiled() {
        let content = build([
            session("a", app, at: 1), session("b", "\(app)/", at: 3),
            session("c", nil, at: 1), session("d", "/tmp/x", at: 2),
        ])
        #expect(content.projects.map(\.path) == [app])
        #expect(ids(content.projects[0].rows) == ["b", "a"])
        #expect(content.projects[0].rows.allSatisfy { $0.projectPath == app })
        #expect(ids(content.unfiled) == ["d", "c"])
        #expect(content.unfiled.allSatisfy { $0.projectPath == nil })
        #expect(content.pinned.isEmpty)
    }

    @Test func duplicateKeysKeepTheNewerSession() {
        let content = build([
            session("a", at: 1, title: "old"), session("a", at: 5, title: "new"),
            session("a", at: 3, title: "middle"), session("a", at: 1, provider: .codex),
        ])
        let rows = content.projects[0].rows
        #expect(rows.map(\.title) == ["new", "a"])
    }

    @Test func archivedSessionsAreDropped() {
        let content = build(
            [session("a"), session("b")], state(sessions: ["a": { $0.isArchived = true; $0.isPinned = true }]),
            selected: SessionKey(.claude, "a"))
        #expect(content.pinned.isEmpty)
        #expect(ids(content.projects[0].rows) == ["b"])
    }

    @Test func automatedSessionsAreHiddenUnlessWanted() {
        let sessions = [session("auto", automated: true), session("manual")]
        func shown(_ state: LibraryState, selected: SessionKey? = nil) -> [String] {
            let content = build(sessions, state, selected: selected)
            return (ids(content.pinned) + content.projects.flatMap { ids($0.rows) }).sorted()
        }

        #expect(shown(LibraryState()) == ["manual"])
        var showing = LibraryState()
        showing.showsAutomatedSessions = true
        #expect(shown(showing) == ["auto", "manual"])
        #expect(shown(state(sessions: ["auto": { $0.isPinned = true }])) == ["auto", "manual"])
        #expect(shown(LibraryState(), selected: SessionKey(.claude, "auto")) == ["auto", "manual"])
    }

    @Test func userTitlesWin() {
        let content = build([session("a", title: "client")], state(sessions: ["a": { $0.title = "mine" }]))
        #expect(content.projects[0].rows[0].title == "mine")
    }

    @Test(arguments: [
        (viewed: nil, selected: false, unread: false),
        (viewed: 50, selected: false, unread: true),
        (viewed: 100, selected: false, unread: false),
        (viewed: 150, selected: false, unread: false),
        (viewed: 50, selected: true, unread: false),
    ] as [(viewed: TimeInterval?, selected: Bool, unread: Bool)])
    func unreadMeansNewerThanTheLastView(example: (viewed: TimeInterval?, selected: Bool, unread: Bool)) {
        let content = build(
            [session("a", at: 100)],
            state(sessions: ["a": {
                $0.lastViewedAt = example.viewed.map(Date.init(timeIntervalSince1970:))
                $0.isArchived = false
            }]),
            selected: example.selected ? SessionKey(.claude, "a") : nil)
        #expect(content.projects[0].rows[0].isUnread == example.unread)
    }

    @Test func pinnedRowsAppearOnlyOnTop() {
        let content = build(
            [session("old", app, at: 1), session("new", nil, at: 2), session("other", web, at: 3)],
            state(sessions: ["old": { $0.isPinned = true }, "new": { $0.isPinned = true }]))
        #expect(ids(content.pinned) == ["new", "old"])
        #expect(content.pinned.map(\.projectPath) == [nil, app])
        #expect(content.pinned.allSatisfy { $0.isPinned })
        #expect(content.projects.map(\.path) == [web])
        #expect(content.unfiled.isEmpty)
    }

    @Test func addedProjectsAppearWithoutSessionsAndSortLastByName() {
        let content = build(
            [session("a", app, at: 1), session("p", "/code/pinned-only")],
            state(
                sessions: ["p": { $0.isPinned = true }],
                projects: [
                    "/code/item10": { $0.isAdded = true },
                    "/code/item9": { $0.isAdded = true },
                    "/code/Alpha": { $0.isAdded = true },
                    "/code/collapsed-only": { $0.isCollapsed = true },
                ]))
        #expect(content.projects.map(\.name) == ["app", "Alpha", "item9", "item10"])
        #expect(content.projects.dropFirst().allSatisfy { $0.rows.isEmpty })
    }

    @Test func hiddenProjectsDisappearWithTheirSessions() {
        let content = build(
            [session("a", app), session("b", app, at: 500), session("c", web)],
            state(
                sessions: ["a": { $0.isPinned = true }],
                projects: [app: { $0.isHidden = true; $0.isAdded = false }]),
            selected: SessionKey(.claude, "b"))
        #expect(content.pinned.isEmpty)
        #expect(content.projects.map(\.path) == [web])
        #expect(content.unfiled.isEmpty)
    }

    @Test func storedSpellingOfAProjectWins() {
        let stored = "\(testHome)/Code/App"
        let content = build([session("a", app)], state(projects: [stored: { $0.isCollapsed = true }]))
        #expect(content.projects.map(\.path) == [stored])
        #expect(content.projects[0].isCollapsed)
        #expect(content.projects[0].rows[0].projectPath == stored)
    }

    @Test func addingAProjectAgainOverridesAHiddenSpelling() {
        let content = build(
            [session("a", app)],
            state(projects: [
                app: { $0.isHidden = true },
                "\(testHome)/Code/App": { $0.isAdded = true },
            ]))
        #expect(content.projects.map(\.path) == ["\(testHome)/Code/App"])
        #expect(ids(content.projects[0].rows) == ["a"])
    }

    @Test(arguments: [
        (["/x/a/web", "/x/b/web", "/x/api"], ["a/web", "api", "b/web"]),
        (["/x/a/web", "/y/a/web"], ["x/a/web", "y/a/web"]),
        (["/a/web", "/x/a/web"], ["a/web", "x/a/web"]),
        (["/x/Web", "/y/web"], ["x/Web", "y/web"]),
    ])
    func equalNamesGainParents(paths: [String], names: [String]) {
        let content = build(paths.enumerated().map { session("\($0.offset)", $0.element) })
        #expect(content.projects.map(\.name).sorted() == names)
    }

    @Test func recentListsAllUnpinnedSessionsByActivity() {
        let content = build(
            [
                session("a", app, at: 1), session("b", web, at: 4), session("c", nil, at: 3),
                session("d", app, at: 5), session("pinned", app, at: 9),
            ],
            state(sessions: ["pinned": { $0.isPinned = true }], projects: [app: { $0.isCollapsed = true }]))
        #expect(ids(content.recent) == ["d", "b", "c", "a"])
        #expect(content.recent.map(\.projectName) == ["app", "web", nil, "app"])
    }

    @Test func providerFilterAppliesEverywhere() {
        var state = state(
            sessions: ["pinned": { $0.isPinned = true }], projects: ["/code/empty": { $0.isAdded = true }])
        state.sidebarProvider = .codex
        let sessions = [
            session("pinned", at: 9), session("a", app, at: 1), session("b", app, at: 2, provider: .codex),
            session("c", web, at: 3), session("d", nil, at: 4, provider: .codex), session("e", nil, at: 5),
        ]
        let content = build(sessions, state)
        #expect(content.pinned.isEmpty)
        #expect(content.projects.map(\.path) == [app])
        #expect(ids(content.projects[0].rows) == ["b"])
        #expect(ids(content.unfiled) == ["d"])
        #expect(ids(content.recent) == ["d", "b"])
        #expect(content.providers == [.claude, .codex])
        #expect(ids(build(sessions, state, query: "app").recent) == ["b"])
    }

    @Test func providerFilterDoesNotChangeTheGrouping() {
        var state = LibraryState()
        state.sidebarProvider = .codex
        let content = build(
            [session("outer", "/x/site"), session("inner", "/x/site/docs", provider: .codex)], state)
        #expect(content.projects.map(\.path) == ["/x/site"])
        #expect(ids(content.projects[0].rows) == ["inner"])
    }

    @Test func projectsAndRowsSortByActivity() {
        let content = build([
            session("z", web, at: 5), session("b", web, at: 9),
            session("y", app, at: 7), session("x", app, at: 7),
        ])
        #expect(content.projects.map(\.path) == [web, app])
        #expect(ids(content.projects[0].rows) == ["b", "z"])
        #expect(ids(content.projects[1].rows) == ["x", "y"])
    }

    @Test(arguments: [
        ("", ["cafe", "login", "wide"]),
        ("  \n ", ["cafe", "login", "wide"]),
        ("LOGIN", ["login"]),
        ("cafe", ["cafe"]),
        ("abc123", ["wide"]),
        ("app", ["login", "wide"]),
        ("app login", ["login"]),
        ("login fix", ["login"]),
        ("fix web", []),
        ("修复", ["login"]),
    ])
    func queryMatchesEveryTermAgainstTitleOrProject(query: String, expected: [String]) {
        let content = build(
            [
                session("login", app, title: "Fix login 修复"),
                session("wide", app, title: "ＡＢＣ１２３"),
                session("cafe", nil, title: "Café menu"),
            ], query: query)
        let found = content.projects.flatMap { ids($0.rows) } + ids(content.unfiled)
        #expect(found.sorted() == expected)
    }

    @Test func filteringExpandsProjectsAndDropsThoseWithoutMatches() {
        let library = state(
            sessions: ["pinned": { $0.isPinned = true }],
            projects: [
                app: { $0.isCollapsed = true },
                "/code/empty-app": { $0.isAdded = true },
            ])
        let sessions = [session("a", app), session("b", web), session("pinned", app)]

        #expect(build(sessions, library).projects.first { $0.path == app }?.isCollapsed == true)
        let filtered = build(sessions, library, query: "app")
        #expect(filtered.projects.map(\.path) == [app])
        #expect(filtered.projects[0].isCollapsed == false)
        #expect(ids(filtered.pinned) == ["pinned"])
        let nothing = build(sessions, library, query: "nothing")
        #expect(nothing.pinned.isEmpty && nothing.projects.isEmpty && nothing.unfiled.isEmpty && nothing.recent.isEmpty)
    }

    @Test func subdirectoriesBelongToTheProjectAroundThem() {
        let files = FakeFileSystem(["/code/repo": .directory])
        func paths(_ directories: [String], _ library: LibraryState = LibraryState()) -> [String] {
            SidebarContent.build(
                sessions: directories.map { session($0, $0) }, state: library, resolver: makeResolver(files)
            ).projects.map(\.path).sorted()
        }
        #expect(paths(["/work/lab", "/work/lab/results/run1", "/work/lab/results/run2/deep"]) == ["/work/lab"])
        // Holds a repository, so it is not a project around its neighbours.
        #expect(paths(["/code", "/code/repo", "/code/notes"]) == ["/code", "/code/notes", "/code/repo"])
        let library = state(projects: ["/work/lab/own": { $0.isAdded = true }])
        #expect(paths(["/work/lab", "/work/lab/own"], library) == ["/work/lab", "/work/lab/own"])
    }

    @Test(arguments: [false, true])
    func projectsOfAClientStayApartFromTheProjectAroundThem(isRepository: Bool) {
        let files = FakeFileSystem(isRepository ? ["/work/lab": .directory] : [:])
        let content = SidebarContent.build(
            sessions: [
                session("outer", "/work/lab", at: 1), session("run", "/work/lab/results/run1", at: 2),
                session("own", "/work/lab/med", at: 3, provider: .antigravity, ownProject: true),
                session("below", "/work/lab/med/tasks/a", at: 4), session("same", "/work/lab/Med", at: 5),
            ],
            state: LibraryState(), resolver: makeResolver(files))
        #expect(content.projects.map { $0.path.lowercased() } == ["/work/lab/med", "/work/lab"])
        #expect(content.projects.map { ids($0.rows) } == [["same", "below", "own"], ["run", "outer"]])
    }

    @Test func worktreesAndScratchDirectoriesAreNoProjectsOfTheirOwn() {
        let content = build([
            session("tree", "\(app)/.claude/worktrees/x", ownProject: true), session("main", app),
            session("temp", "/tmp/x", ownProject: true),
        ])
        #expect(content.projects.map(\.path) == [app])
        #expect(content.projects[0].rows.count == 2)
        #expect(ids(content.unfiled) == ["temp"])
    }

    @Test func onlyRecentProjectsAreOpenUntilTheUserDecides() {
        let sessions = (1...7).map { session("s\($0)", "/code/p\($0)", at: TimeInterval(100 - $0)) }
        let library = state(projects: [
            "/code/p1": { $0.isCollapsed = true }, "/code/p7": { $0.isCollapsed = false },
        ])
        let content = build(sessions, library, selected: SessionKey(.claude, "s6"))
        #expect(content.projects.filter { !$0.isCollapsed }.map(\.name) == ["p2", "p3", "p4", "p6", "p7"])
    }

    @Test func queryMatchesDisambiguatedNames() {
        let content = build([session("1", "/x/a/web"), session("2", "/x/b/web")], query: "b/web")
        #expect(content.projects.map(\.name) == ["b/web"])
    }

    @Test func twoThousandSessionsBuildQuickly() {
        let sessions = (0..<2000).map {
            session(
                "session-\($0)", $0 % 10 == 0 ? nil : "\(testHome)/code/project\($0 % 60)/sub",
                at: TimeInterval($0 * 7919 % 2000), title: "Conversation number \($0)")
        }
        var library = LibraryState()
        for index in stride(from: 0, to: 2000, by: 4) {
            library[session: SessionKey(.claude, "session-\(index)")].lastViewedAt = .distantPast
        }
        let resolver = makeResolver()
        _ = SidebarContent.build(sessions: sessions, state: library, resolver: resolver)

        let clock = ContinuousClock()
        // The best of several runs, so that other tests running in parallel do not fail this one.
        let best = (0..<10).map { _ in
            clock.measure { _ = SidebarContent.build(sessions: sessions, state: library, resolver: resolver) }
        }.min()!
        print("SidebarContent.build, 2 000 sessions: \(best)")
        #expect(best < .milliseconds(isDebugBuild ? 40 : 10))
    }
}

private var isDebugBuild: Bool {
    #if DEBUG
        true
    #else
        false
    #endif
}
