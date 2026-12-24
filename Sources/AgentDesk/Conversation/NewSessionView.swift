import AgentCore
import SwiftUI

/// Shown when no session is selected: choose a project and a model, then write the first message.
struct NewSessionView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        VStack(spacing: 22) {
            Spacer()
            VStack(spacing: 12) {
                FamilyIcon(family: app.activeModel?.family ?? app.newSessionProvider.family, size: 34)
                    .foregroundStyle(.primary)
                Text(headline).font(.system(size: 24, weight: .semibold))
                ProjectMenu()
            }
            ComposerView(draft: $app.newSessionDraft, conversation: nil, placeholder: "描述任务，或直接提问") {
                app.startNewSession()
            }
            .frame(maxWidth: Theme.contentWidth)
            if let problem { ProblemBanner(text: problem) }
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .navigationTitle("新建会话")
        .navigationSubtitle("")
    }

    private var headline: String {
        app.newSessionProject.map { "在 \(($0 as NSString).lastPathComponent) 中做点什么？" } ?? "今天想做点什么？"
    }

    /// Why the selected client cannot be used, if so.
    private var problem: String? {
        switch app.catalog.statuses[app.newSessionProvider]?.state {
        case .notInstalled: AgentError.notInstalled(app.newSessionProvider).localizedDescription
        case .notSignedIn: AgentError.notSignedIn(app.newSessionProvider).localizedDescription
        case .unavailable(let reason): "\(app.newSessionProvider.displayName)：\(reason)"
        case .ready, nil: nil
        }
    }
}

private struct ProblemBanner: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }
}

private struct ProjectMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Menu {
            Picker("项目", selection: selection) {
                Label("不使用项目目录", systemImage: "bubble.left").tag(String?.none)
                ForEach(app.sidebar.projects) { project in
                    Label {
                        Text(project.name)
                        Text(project.path.abbreviatingHome)
                    } icon: {
                        Image(systemName: "folder")
                    }
                    .tag(String?.some(project.path))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button("选择其他目录…", systemImage: "folder.badge.plus") { ProjectPanel.present(app) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: app.newSessionProject == nil ? "bubble.left" : "folder")
                Text(app.newSessionProject?.abbreviatingHome ?? "不使用项目目录")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.7)
            }
            .foregroundStyle(.secondary)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.quiet)
        .fixedSize()
    }

    private var selection: Binding<String?> {
        Binding { app.newSessionProject } set: { app.showNewSession(project: $0) }
    }
}
