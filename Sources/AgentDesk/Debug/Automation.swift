#if DEBUG
import AgentCore
import APIProvider
import AppKit
@preconcurrency import ScreenCaptureKit
import SessionLibrary

/// Lets scripts drive a debug build and look at it. See `Scripts/adctl`.
///
/// Set `AGENTDESK_AUTOMATION` to a directory. Commands are JSON files `<n>.in.json` in it; the
/// result appears as `<n>.out.json`. With `AGENTDESK_MOCK=1` the app runs on `MockProvider`s and
/// keeps its state in the same directory instead of the user's library.
enum Automation {
    private static let environment = ProcessInfo.processInfo.environment
    static let isEnabled = environment["AGENTDESK_AUTOMATION"] != nil

    static func makeApp() async -> AppModel? {
        guard let path = environment["AGENTDESK_AUTOMATION"] else { return nil }
        _ = NSWindow.ignoreOcclusion
        let directory = URL(filePath: path)
        let paths = AppPaths(root: directory)
        let store = LibraryStore(file: paths.library)
        let isMock = environment["AGENTDESK_MOCK"] != nil
        let app = AppModel(
            paths: paths,
            library: await store.load(),
            store: store,
            apiProvider: APIProvider(directory: paths.api)
        ) { library in
            isMock ? [.claude, .codex, .antigravity].map(MockProvider.init) : AppDelegate.makeProviders(library)
        }
        Task { await serve(directory, app: app) }
        return app
    }

    private static func serve(_ directory: URL, app: AppModel) async {
        let files = FileManager.default
        while true {
            let names = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names.filter({ $0.hasSuffix(".in.json") }).sorted() {
                let file = directory.appending(path: name)
                guard let command = try? JSON(parsing: Data(contentsOf: file)) else { continue }
                try? files.removeItem(at: file)
                let result: JSON
                do {
                    result = try await run(command, app: app)
                } catch {
                    result = ["error": error.localizedDescription]
                }
                // Whoever is working on this Mac should not notice the test.
                for window in NSApp.windows where window.isVisible && window.parent == nil && window.sheetParent == nil {
                    window.orderBack(nil)
                }
                let output = directory.appending(path: name.replacing(".in.json", with: ".out.json"))
                try? result.data(pretty: true).write(to: output, options: .atomic)
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    /// Of the last `tool` command, once it is done.
    private static var toolResult: JSON?

    private static func run(_ command: JSON, app: AppModel) async throws -> JSON {
        switch command["do"].string {
        case "state":
            return state(of: app)
        case "snapshot":
            return try await snapshot(to: command["path"].string ?? "", of: command["window"].string)
        case "new":
            app.showNewSession(project: command["project"].string)
        case "open":
            let query = command["title"].string ?? ""
            let id = command["id"].string
            guard let match = app.allSessions.first(where: { id == $0.key.id || (id == nil && $0.title.contains(query)) })
            else { return ["error": "no such session"] }
            app.open(match.key)
        case "draft":
            let text = command["text"].string ?? ""
            if let conversation = app.currentConversation { conversation.draft.text = text } else { app.newSessionDraft.text = text }
        case "attach":
            let url = URL(filePath: command["path"].string ?? "")
            if let conversation = app.currentConversation { conversation.draft.attach([url]) } else { app.newSessionDraft.attach([url]) }
        case "send":
            if let conversation = app.currentConversation {
                conversation.submit(conversation.draft.input)
                conversation.draft = Draft()
            } else {
                app.startNewSession()
            }
        case "steer":
            guard let conversation = app.currentConversation else { return ["error": "no conversation"] }
            conversation.steer(UserInput(text: command["text"].string ?? ""))
        case "model":
            guard let provider = command["provider"].string.flatMap(ProviderID.init(rawValue:)),
                  let model = app.catalog.model(command["id"].string, of: provider)
            else { return ["error": "no such model"] }
            app.select(model)
            app.activeSettings.effort = command["effort"].string.map(ReasoningEffort.init(rawValue:))
        case "permission":
            app.activeSettings.permissionMode = command["mode"].string.flatMap(PermissionMode.init(rawValue:)) ?? .ask
        case "active":
            // Test instances never really become active.
            app.setActive(command["value"].bool ?? true)
        case "file":
            app.perform(.openFile(path: command["path"].string ?? "", line: command["line"].int), isInPanel: false)
        case "style":
            var appearance = app.appearance
            appearance.textFont = command["font"].string
            appearance.codeFont = command["code"].string
            appearance.textSize = command["size"].double ?? 14
            appearance.spacing = command["spacing"].string.flatMap(Appearance.Spacing.init(rawValue:)) ?? .standard
            app.appearance = appearance
        case "decide":
            guard let conversation = app.currentConversation, let request = conversation.approvals.first else {
                return ["error": "nothing to approve"]
            }
            let decision: ApprovalDecision = switch command["decision"].string {
            case "session": .allowForSession
            case "deny": .deny(feedback: command["feedback"].string)
            case "answer": .answers(answers(to: request))
            default: .allow
            }
            conversation.respond(to: request, with: decision)
        case "tool":
            // As the agent of the visible session would. A call that waits for the user goes on.
            guard let conversation = app.currentConversation else { return ["error": "no conversation"] }
            toolResult = nil
            Task {
                let result = await app.sessionTools.call(command["tool"].string ?? "", command["args"], from: conversation)
                toolResult = ["text": result.text, "isError": result.isError]
            }
            for _ in 0..<30 where toolResult == nil { try await Task.sleep(for: .milliseconds(50)) }
            return toolResult ?? ["pending": true]
        case "endpoint":
            // Where a real client can reach the tools of the latest mock session.
            let tools = MockProvider.hostTools.withLock(\.self)
            return ["url": tools?.url.absoluteString, "token": tools?.token]
        case "interrupt":
            app.currentConversation?.interrupt()
        case "search":
            app.searchText = command["text"].string ?? ""
        case "click":
            click(command)
        case "select":
            // Tables ignore the first click into an inactive window.
            let window = NSApp.windows.first { $0.isVisible && $0.title.contains(command["window"].string ?? "") }
            window?.contentView?.descendants(NSTableView.self).first?
                .selectRowIndexes([command["row"].int ?? 0], byExtendingSelection: false)
        case "press":
            // Standard buttons ignore clicks into an inactive window, so press them directly.
            let title = command["window"].string ?? ""
            let window = NSApp.windows.first { $0.isVisible && $0.title.contains(title) }
            let buttons = (window?.attachedSheet ?? window)?.contentView?.descendants(NSButton.self) ?? []
            let label = command["label"].string
            guard let button = buttons.first(where: { ($0.title == label || $0.accessibilityLabel() == label) && $0.isEnabled }) else {
                return ["error": "no such button", "buttons": buttons.map { "\($0.title)|\($0.accessibilityLabel() ?? "")|\($0.isEnabled)" }]
            }
            // A menu button blocks until its menu is closed.
            RunLoop.main.perform { MainActor.assumeIsolated { button.performClick(nil) } }
        case "type":
            let window = titled(command["window"].string) ?? NSApp.windows.compactMap(\.attachedSheet).first ?? mainWindow
            (window?.firstResponder as? NSTextView)?.insertText(
                command["text"].string ?? "", replacementRange: NSRange(location: NSNotFound, length: 0)
            )
        case "key":
            press(command)
        case "resize":
            let size = NSSize(width: command["width"].double ?? 1180, height: command["height"].double ?? 780)
            mainWindow?.setContentSize(size)
        case "appearance":
            NSApp.appearance = command["dark"].bool.map { NSAppearance(named: $0 ? .darkAqua : .aqua)! }
        case "settings":
            UserDefaults.standard.set(command["tab"].string, forKey: SettingsTab.storageKey)
        case "script":
            return try await evaluate(command["code"].string ?? "", inPanel: command["panel"].bool == true)
        case "quit":
            // Outside of the main queue, like a real ⌘Q; and after this answer has been written.
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        default:
            return ["error": "unknown command"]
        }
        return ["ok": true]
    }

    // MARK: Inspecting

    private static func state(of app: AppModel) -> JSON {
        let conversation = app.currentConversation
        return [
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "selection": app.selectedKey?.description,
            "provider": app.activeProvider.rawValue,
            "model": app.activeModel?.id ?? app.activeSettings.modelID,
            "effort": app.activeSettings.effort?.rawValue,
            "permission": app.activeSettings.permissionMode.rawValue,
            "title": conversation.map { app.title(of: $0) },
            "directory": conversation?.directory,
            "isRunning": conversation?.isRunning,
            "isLoading": conversation?.phase == .loading,
            "queue": conversation?.queue.count,
            "steers": conversation?.steers.count,
            "toolResult": toolResult,
            "watches": app.sessionTools.watches.map { "\($0.watcher) → \($0.target) \($0.wakeUps)" },
            "approvals": conversation?.approvals.map { "\($0.subject)" },
            "context": conversation?.contextUsage.map { "\($0.usedTokens)/\($0.windowTokens)" },
            "items": conversation?.debugItems.map { "\($0.id): \("\($0.content)".prefix(300))" },
            "alert": app.alert,
            "sidebar": [
                "pinned": app.sidebar.pinned.count,
                "projects": app.sidebar.projects.map { "\($0.name) (\($0.rows.count))" },
                "unfiled": app.sidebar.unfiled.count,
                "recent": app.sidebar.recent.map(\.title),
                "byActivity": app.sortsSidebarByActivity,
                "provider": app.sidebarProvider?.rawValue,
            ] as JSON,
            "models": ProviderID.allCases.map { "\($0.rawValue): \(app.catalog.models(of: $0).count) \(app.catalog.errors[$0] ?? "")" },
            "statuses": ProviderID.allCases.map { "\($0.rawValue): \(app.catalog.statuses[$0].map { "\($0)" } ?? "nil")" },
            "limits": ProviderID.allCases.map { "\($0.rawValue): \(app.catalog.limits[$0].map { "\($0.groups)" } ?? "nil")" },
            "hidden": NSApp.windows.filter { !$0.isVisible }.map { "\($0.identifier?.rawValue ?? "") \($0.title) \($0.frame)" },
            "windows": NSApp.windows.filter(\.isVisible).map { "\($0.windowNumber) \($0.title) \($0.frame)" },
        ]
    }

    private static func answers(to request: ApprovalRequest) -> [String: [String]] {
        guard case .questions(let questions) = request.subject else { return [:] }
        return questions.reduce(into: [:]) { $0[$1.id] = [$1.options.first?.label ?? "好"] }
    }

    private static func titled(_ title: String?) -> NSWindow? {
        title.flatMap { title in NSApp.windows.first { $0.isVisible && $0.title.contains(title) } }
    }

    private static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true } ?? NSApp.mainWindow
    }

    /// Captures the window together with its popovers. Capturing one's own windows needs no
    /// screen recording permission.
    private static func snapshot(to path: String, of title: String?) async throws -> JSON {
        let content = try await SCShareableContent.currentProcess
        let target = title.flatMap { title in NSApp.windows.first { $0.isVisible && $0.title.contains(title) } } ?? mainWindow
        guard let target, let display = content.displays.first(where: { display in
            NSScreen.screens.contains { $0.frame.contains(target.frame.origin) && $0.displayID == display.displayID }
        }) ?? content.displays.first else { return ["error": "no window"] }

        let numbers = Set(([target] + (target.childWindows ?? []) + target.sheets).map { CGWindowID($0.windowNumber) })
        let windows = content.windows.filter { numbers.contains($0.windowID) }
        let frame = windows.map(\.frame).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -12, dy: -12)
        let configuration = SCStreamConfiguration()
        let scale = target.backingScaleFactor
        configuration.sourceRect = frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.width = Int(frame.width * scale)
        configuration.height = Int(frame.height * scale)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, including: windows), configuration: configuration
        )
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            return ["error": "cannot encode"]
        }
        try png.write(to: URL(filePath: path))
        return ["ok": true, "width": image.width, "height": image.height]
    }

    // MARK: Input

    /// Coordinates are points from the top left corner of the window's content.
    private static func click(_ command: JSON) {
        let window = command["window"].string.flatMap { title in NSApp.windows.first { $0.isVisible && $0.title.contains(title) } }
            ?? (command["popover"].bool == true ? mainWindow?.childWindows?.last : nil)
            ?? (command["sheet"].bool == true ? NSApp.windows.compactMap(\.attachedSheet).first : nil) ?? mainWindow
        guard let window, let view = window.contentView else { return }
        let point = NSPoint(x: command["x"].double ?? 0, y: view.frame.height - (command["y"].double ?? 0))
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: type == .mouseMoved ? 0 : command["count"].int ?? 1, pressure: 1
            )
            if let event { NSApp.postEvent(event, atStart: false) }
        }
    }

    private static func press(_ command: JSON) {
        guard let window = titled(command["window"].string) ?? mainWindow else { return }
        var modifiers: NSEvent.ModifierFlags = []
        for name in command["modifiers"].array?.compactMap(\.string) ?? [] {
            switch name {
            case "command": modifiers.insert(.command)
            case "shift": modifiers.insert(.shift)
            case "option": modifiers.insert(.option)
            default: break
            }
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: command["characters"].string ?? "",
                charactersIgnoringModifiers: command["characters"].string ?? "", isARepeat: false,
                keyCode: UInt16(command["code"].int ?? 0)
            )
            if let event { NSApp.postEvent(event, atStart: false) }
        }
    }

    /// The code is a function body: use `return`.
    private static func evaluate(_ code: String, inPanel: Bool) async throws -> JSON {
        let views = mainWindow?.contentView?.descendants(WKWebView.self) ?? []
        // The panel is the rightmost one.
        let sorted = views.sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }
        guard let view = inPanel ? sorted.dropFirst().last : sorted.first else { return ["error": "no web view"] }
        let value = try await view.callAsyncJavaScript(code, contentWorld: .page)
        return ["value": "\(value ?? "null")"]
    }
}

import WebKit

extension NSView {
    fileprivate func descendants<View: NSView>(_ type: View.Type) -> [View] {
        if let view = self as? View { return [view] }
        return subviews.flatMap { $0.descendants(type) }
    }
}

extension NSWindow {
    /// WebKit stops painting while other windows cover ours, which is the normal state during
    /// tests. This makes covered windows look visible to it.
    fileprivate static let ignoreOcclusion: Void = {
        guard let original = class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.occlusionState)),
              let replacement = class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.alwaysVisible))
        else { return }
        method_exchangeImplementations(original, replacement)
    }()

    @objc private var alwaysVisible: NSWindow.OcclusionState { .visible }
}

extension NSScreen {
    fileprivate var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
#endif
