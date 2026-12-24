import AgentCore
import SwiftUI
import TranscriptUI

struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            SidebarView().navigationSplitViewColumnWidth(min: 220, ideal: 272, max: 400)
        } detail: {
            if let conversation = app.currentConversation {
                ConversationView(conversation: conversation)
            } else {
                NewSessionView()
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .frame(minWidth: 760, minHeight: 480)
        .alert("出错了", isPresented: hasAlert, presenting: app.alert) { _ in
            Button("好") {}
        } message: {
            Text($0)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            app.refreshIfStale()
        }
        .onAppear {
            app.transcriptController.onAction = { perform($0, isInPanel: false) }
            app.subagentTranscriptController.onAction = { perform($0, isInPanel: true) }
        }
    }

    private func perform(_ action: TranscriptAction, isInPanel: Bool) {
        switch action {
        case .openURL(let url): NSWorkspace.shared.open(url)
        case .openFile(let path, _): NSWorkspace.shared.open(URL(filePath: path))
        case .openSubagent(let id): app.currentConversation?.subagents.open(id, nested: isInPanel)
        }
    }

    private var hasAlert: Binding<Bool> {
        Binding { app.alert != nil } set: { if !$0 { app.alert = nil } }
    }
}
