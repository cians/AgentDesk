import AgentCore
import SwiftUI
import TranscriptUI

struct ConversationView: View {
    @Environment(AppModel.self) private var app
    @Bindable var conversation: Conversation

    var body: some View {
        @Bindable var subagents = conversation.subagents
        VStack(spacing: 0) {
            ZStack {
                TranscriptView(controller: app.transcriptController)
                switch conversation.phase {
                case .loading:
                    ProgressView().controlSize(.small)
                case .failed(let message):
                    ContentUnavailableView {
                        Label("无法读取会话", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("重试") {
                            guard let key = conversation.key, let summary = app.summary(of: key) else { return }
                            Task { await conversation.loadHistory(of: summary) }
                        }
                    }
                case .ready:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 10) {
                if let request = conversation.approvals.first {
                    ApprovalCard(conversation: conversation, request: request).id(request.id)
                }
                ComposerView(
                    draft: $conversation.draft,
                    conversation: conversation,
                    placeholder: conversation.isRunning ? "继续输入，当前任务完成后发送" : "继续对话"
                ) {
                    conversation.submit(conversation.draft.input)
                    conversation.draft = Draft()
                }
                .disabled(conversation.phase == .loading)
            }
            .frame(maxWidth: Theme.contentWidth)
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .background(Theme.background)
        .navigationTitle(app.title(of: conversation))
        .navigationSubtitle(subtitle)
        .toolbar { ConversationToolbar(conversation: conversation) }
        .inspector(isPresented: $subagents.isPresented) {
            SubagentPanelView(panel: subagents, provider: conversation.provider)
                .inspectorColumnWidth(min: 300, ideal: 420, max: 720)
        }
    }

    private var subtitle: String {
        guard app.projectPath(for: conversation.directory) != nil else { return "" }
        return conversation.directory.abbreviatingHome
    }
}

private struct ConversationToolbar: ToolbarContent {
    @Environment(AppModel.self) private var app
    let conversation: Conversation

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu("打开目录", systemImage: "folder") {
                Button("在访达中显示") { NSWorkspace.shared.open(URL(filePath: conversation.directory)) }
                ForEach(ExternalApp.installed) { external in
                    Button("用 \(external.name) 打开") { external.open(conversation.directory) }
                }
                Divider()
                Button("拷贝路径") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(conversation.directory, forType: .string)
                }
            }
            .help("打开工作目录")
        }
        if !conversation.subagents.agents.isEmpty {
            ToolbarItem(placement: .primaryAction) {
                Button("子 Agent", systemImage: "person.2") { conversation.subagents.toggle() }
                    .badge(conversation.subagents.runningCount)
                    .help("在右侧栏查看子 Agent")
            }
        }
    }
}

/// Editors and terminals that can open a directory.
struct ExternalApp: Identifiable {
    let name: String
    let url: URL
    var id: URL { url }

    static let installed: [ExternalApp] = [
        ("VS Code", "com.microsoft.VSCode"), ("Cursor", "com.todesktop.230313mzl4w4u92"), ("Zed", "dev.zed.Zed"),
        ("Xcode", "com.apple.dt.Xcode"), ("iTerm", "com.googlecode.iterm2"), ("Ghostty", "com.mitchellh.ghostty"),
        ("终端", "com.apple.Terminal"),
    ].compactMap { name, identifier in
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier).map { ExternalApp(name: name, url: $0) }
    }

    func open(_ path: String) {
        NSWorkspace.shared.open(
            [URL(filePath: path)], withApplicationAt: url, configuration: NSWorkspace.OpenConfiguration()
        )
    }
}
