import AgentCore
import SessionLibrary
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    /// How many rows each section shows; the key is a project path or `unfiledSection`.
    @State private var visibleCounts: [String: Int] = [:]
    @State private var renaming: SidebarContent.Row?
    @State private var newTitle = ""
    @FocusState private var isSearching: Bool

    private static let unfiledSection = ""
    private static let initialRows = 5
    private static let initialUnfiledRows = 12

    var body: some View {
        List(selection: selection) {
            Section {
                NewSessionRow()
                SearchField(isFocused: $isSearching)
            }
            if !app.sidebar.pinned.isEmpty {
                Section {
                    ForEach(app.sidebar.pinned) { row(for: $0) }
                } header: {
                    Text("置顶").font(Theme.sidebarHeader)
                }
            }
            Section {
                ForEach(app.sidebar.projects) { project in
                    ProjectRow(project: project)
                    if !project.isCollapsed {
                        rows(project.rows, section: project.path, limit: Self.initialRows, indent: 22)
                    }
                }
                if app.sidebar.projects.isEmpty { placeholder("还没有项目") }
            } header: {
                HStack {
                    Text("项目").font(Theme.sidebarHeader)
                    Spacer()
                    Button("添加项目", systemImage: "folder.badge.plus") { ProjectPanel.present(app) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.quietIcon)
                        .help("添加项目目录…（⇧⌘O）")
                }
            }
            Section {
                rows(app.sidebar.unfiled, section: Self.unfiledSection, limit: Self.initialUnfiledRows, indent: 0)
                if app.sidebar.unfiled.isEmpty { placeholder("还没有无目录的会话") }
            } header: {
                Text("会话").font(Theme.sidebarHeader)
            }
        }
        .listStyle(.sidebar)
        .font(Theme.sidebarFont)
        .environment(\.sidebarRowSize, .small)
        .environment(\.defaultMinListRowHeight, 31)
        .safeAreaInset(edge: .bottom, spacing: 0) { SidebarFooter() }
        .focusedSceneValue(\.focusSearch) { isSearching = true }
        .alert("重命名会话", isPresented: isRenaming, presenting: renaming) { row in
            TextField("标题", text: $newTitle)
            Button("取消", role: .cancel) {}
            Button("好") { app.rename(row.id, to: newTitle) }
        } message: { _ in
            Text("只在 AgentDesk 中生效。留空恢复客户端里的标题。")
        }
    }

    private var selection: Binding<SessionKey?> {
        Binding { app.selectedKey } set: { key in if let key { app.open(key) } }
    }

    private var isRenaming: Binding<Bool> {
        Binding { renaming != nil } set: { if !$0 { renaming = nil } }
    }

    @ViewBuilder
    private func rows(_ all: [SidebarContent.Row], section: String, limit: Int, indent: CGFloat) -> some View {
        let count = app.searchText.isEmpty ? visibleCounts[section] ?? limit : all.count
        ForEach(all.prefix(count)) { row(for: $0, indent: indent) }
        if all.count > count {
            Button("显示更多（\(all.count - count)）") { visibleCounts[section] = count + 20 }
                .buttonStyle(.plain)
                .font(Theme.sidebarCaption)
                .foregroundStyle(.secondary)
                .padding(.leading, indent + 22)
        }
    }

    private func row(for row: SidebarContent.Row, indent: CGFloat = 0) -> some View {
        SessionRow(row: row, indent: indent)
            .tag(row.id)
            .contextMenu {
                Button(row.isPinned ? "取消置顶" : "置顶") { app.togglePin(row.id) }
                Button("重命名…") {
                    newTitle = row.title
                    renaming = row
                }
                if let directory = row.session.directory {
                    Button("在访达中显示") { NSWorkspace.shared.open(URL(filePath: directory)) }
                }
                Button("拷贝会话 ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.id.id, forType: .string)
                }
                Divider()
                Button("归档") { app.archive(row.id) }
            }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(Theme.sidebarCaption).foregroundStyle(.tertiary)
    }
}

private struct NewSessionRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Button { app.showNewSession() } label: {
            Label("新建会话", systemImage: "square.and.pencil")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8)
                .fill(app.currentConversation == nil ? Theme.subtleFill : .clear)
                .padding(.horizontal, 10)
        )
        .help("新建会话（⌘N）")
    }
}

private struct SearchField: View {
    @Environment(AppModel.self) private var app
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        @Bindable var app = app
        HStack(spacing: 6) {
            Label {
                TextField("搜索会话", text: $app.searchText)
                    .textFieldStyle(.plain)
                    .focused(isFocused)
                    .onExitCommand { app.searchText = "" }
            } icon: {
                Image(systemName: "magnifyingglass")
            }
            if !app.searchText.isEmpty {
                Button("清除", systemImage: "xmark.circle.fill") { app.searchText = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private struct ProjectRow: View {
    @Environment(AppModel.self) private var app
    let project: SidebarContent.Project
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button { withAnimation(.snappy(duration: 0.18)) { app.toggleProject(project.path) } } label: {
                Label {
                    Text(project.name).lineLimit(1)
                } icon: {
                    Image(systemName: isHovering ? "chevron.right" : "folder")
                        .rotationEffect(.degrees(isHovering && !project.isCollapsed ? 90 : 0))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if isHovering {
                Menu("更多", systemImage: "ellipsis") { menu }
                    .labelStyle(.iconOnly)
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.quietIcon)
                    .fixedSize()
                Button("在此项目中新建会话", systemImage: "square.and.pencil") {
                    app.showNewSession(project: project.path)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.quietIcon)
                .help("在「\(project.name)」中新建会话")
            }
        }
        .onHover { isHovering = $0 }
        .contextMenu { menu }
        .help(project.path.abbreviatingHome)
        .selectionDisabled()
    }

    @ViewBuilder
    private var menu: some View {
        Button("新建会话") { app.showNewSession(project: project.path) }
        Button("在访达中显示") { NSWorkspace.shared.open(URL(filePath: project.path)) }
        Divider()
        Button("从侧栏移除") { app.hideProject(project.path) }
    }
}

private struct SessionRow: View {
    @Environment(AppModel.self) private var app
    let row: SidebarContent.Row
    let indent: CGFloat
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 7) {
            FamilyIcon(family: row.id.provider.family, size: 14)
                .help(row.id.provider.displayName)
            Text(row.title)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.leading, indent)
        .onHover { isHovering = $0 }
        .help(row.title)
    }

    @ViewBuilder
    private var trailing: some View {
        let conversation = app.conversations[row.id]
        if conversation?.approvals.isEmpty == false {
            Text("待批准").font(Theme.sidebarCaption).foregroundStyle(.orange)
        } else if conversation?.isRunning == true {
            ProgressView().controlSize(.mini)
        } else if isHovering {
            Button("归档", systemImage: "archivebox") { app.archive(row.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("归档")
        } else if row.isUnread {
            Circle().fill(.tint).frame(width: 7, height: 7)
        } else {
            Text(row.session.updatedAt.compactAge())
                .font(Theme.sidebarCaption)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
    }
}

private struct SidebarFooter: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack {
            SettingsLink { Label("设置", systemImage: "gearshape").font(Theme.sidebarFont) }
                .buttonStyle(.quiet)
            Spacer()
            if app.isRefreshing {
                ProgressView().controlSize(.small).padding(.trailing, 6)
            } else {
                Button("刷新", systemImage: "arrow.clockwise") { Task { await app.refreshSessions() } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.quietIcon)
                    .help("重新读取各客户端的会话（⌘R）")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

enum ProjectPanel {
    static func present(_ app: AppModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "添加"
        panel.message = "选择项目目录"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            app.addProject(at: url)
        }
    }
}

extension FocusedValues {
    @Entry var focusSearch: (() -> Void)?
}
