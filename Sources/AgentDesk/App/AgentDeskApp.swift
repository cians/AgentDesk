import AgentCore
import AntigravityProvider
import APIProvider
import ClaudeProvider
import CodexProvider
import SessionLibrary
import SwiftUI
import UserNotifications

@main
struct AgentDeskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("AgentDesk", id: "main") {
            Group {
                if let app = delegate.app {
                    RootView().environment(app)
                } else {
                    ProgressView().frame(minWidth: 760, minHeight: 480)
                }
            }
        }
        .defaultSize(width: 1180, height: 780)
        .commands { AppCommands(app: delegate.app) }

        Settings {
            if let app = delegate.app { SettingsView().environment(app) }
        }
    }
}

private struct AppCommands: Commands {
    let app: AppModel?
    @FocusedValue(\.focusSearch) private var focusSearch
    @FocusedValue(\.showModelPicker) private var showModelPicker

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新建会话") { app?.showNewSession(project: currentProject) }.keyboardShortcut("n")
            Button("新建无目录会话") { app?.showNewSession() }.keyboardShortcut("n", modifiers: [.command, .option])
            Button("添加项目…") { if let app { ProjectPanel.present(app) } }
                .keyboardShortcut("o", modifiers: [.command, .shift])
        }
        CommandGroup(after: .textEditing) {
            Button("搜索会话") { focusSearch?() }.keyboardShortcut("k").disabled(focusSearch == nil)
        }
        SidebarCommands()
        CommandMenu("会话") {
            Button("选择模型…") { showModelPicker?() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(showModelPicker == nil)
            Button("停止") { app?.currentConversation?.interrupt() }
                .keyboardShortcut(".")
                .disabled(app?.currentConversation?.isRunning != true)
            Divider()
            Button("刷新会话列表") { if let app { Task { await app.refreshSessions() } } }.keyboardShortcut("r")
        }
    }

    /// ⌘N stays in the project the user is looking at.
    private var currentProject: String? {
        app?.newSessionProject ?? app?.projectPath(for: app?.currentConversation?.directory)
    }
}

@Observable
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private(set) var app: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Without a bundle (`swift run`) the process would start as a background tool.
        NSApp.setActivationPolicy(.regular)
        if Notifications.isAvailable { UNUserNotificationCenter.current().delegate = self }
        Task {
            let app = await Self.makeApp()
            self.app = app
            await app.start()
            Notifications.requestAuthorization()
        }
    }

    private static func makeApp() async -> AppModel {
        #if DEBUG
        if let automated = await Automation.makeApp() { return automated }
        #endif
        let paths = AppPaths()
        let store = LibraryStore(file: paths.library)
        return AppModel(
            paths: paths,
            library: await store.load(),
            store: store,
            apiProvider: APIProvider(directory: paths.api),
            makeProviders: makeProviders
        )
    }

    static func makeProviders(_ library: LibraryState) -> [any AgentProvider] {
        func path(_ id: ProviderID) -> String? { library.executablePaths[id.rawValue] }
        return [
            ClaudeProvider(executablePath: path(.claude)),
            CodexProvider(executablePath: path(.codex)),
            AntigravityProvider(executablePath: path(.antigravity)),
        ]
    }

    // Agents keep working while the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app else { return .terminateNow }
        if app.runningCount > 0 {
            let alert = NSAlert()
            alert.messageText = "还有 \(app.runningCount) 个会话正在运行"
            alert.informativeText = "退出会中断它们。已完成的内容会保留。"
            alert.addButton(withTitle: "退出")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        Task {
            // Do not let a stuck client keep the app from quitting.
            await withTaskGroup { group in
                group.addTask { await app.shutdown() }
                group.addTask { try? await Task.sleep(for: .seconds(4)) }
                await group.next()
                group.cancelAll()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let key = Notifications.sessionKey(from: response) else { return }
        await MainActor.run {
            NSApp.activate()
            app?.open(key)
        }
    }
}
