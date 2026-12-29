import AgentCore
import SessionLibrary
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var app
    /// How many rows each section shows; the key is a project path or one of the constants below.
    @State private var visibleCounts: [String: Int] = [:]
    @State private var renaming: SidebarContent.Row?
    @State private var newTitle = ""
    @State private var showsAllProjects = false
    @AppStorage("sidebar.showsProjects") private var showsProjects = true
    @AppStorage("sidebar.showsUnfiled") private var showsUnfiled = true
    @AppStorage("sidebar.showsRecent") private var showsRecent = true
    @FocusState private var isSearching: Bool

    private static let unfiledSection = ""
    private static let recentSection = "recent"
    private static let initialProjects = 8
    private static let initialRows = 4
    private static let initialUnfiledRows = 12
    private static let initialRecentRows = 40

    var body: some View {
        List(selection: selection) {
            Section {
                NewSessionRow()
                SearchField(isFocused: $isSearching)
                FilterRow()
            }
            if !app.sidebar.pinned.isEmpty {
                Section {
                    ForEach(app.sidebar.pinned) { row(for: $0) }
                } header: {
                    Text("置顶").font(Theme.sidebarHeader)
                }
            }
            if app.sortsSidebarByActivity { recentSection } else { projectSections }
        }
        .listStyle(.sidebar)
        // Small rows, but with type and height of our own: the system's 11 pt is hard to read, and
        // its medium rows show too few sessions.
        .environment(\.sidebarRowSize, .small)
        .safeAreaBar(edge: .bottom, spacing: 0) { SidebarFooter() }
        .focusedSceneValue(\.focusSearch) { isSearching = true }
        .alert("重命名会话", isPresented: isRenaming, presenting: renaming) { row in
            TextField("标题", text: $newTitle)
            Button("取消", role: .cancel) {}
            Button("好") { app.rename(row.id, to: newTitle) }
        } message: { _ in
            Text("只在 AgentDesk 中生效。留空恢复客户端里的标题。")
        }
    }

    /// All sessions by their latest activity, whichever project they belong to.
    private var recentSection: some View {
        Section {
            if showsRecent || isFiltering {
                rows(app.sidebar.recent, section: Self.recentSection, limit: Self.initialRecentRows, indent: 0)
                if app.sidebar.recent.isEmpty { placeholder(isNarrowed ? "没有匹配的会话" : "还没有会话") }
            }
        } header: {
            SectionHeader(title: "最近", isExpanded: $showsRecent) { newSessionButton }
        }
    }

    @ViewBuilder
    private var projectSections: some View {
        Section {
            if showsProjects || isFiltering { projects }
        } header: {
            SectionHeader(title: "项目", isExpanded: $showsProjects) {
                Button("添加项目", systemImage: "folder.badge.plus") { ProjectPanel.present(app) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.quietIcon)
                    .help("添加项目目录…（⇧⌘O）")
            }
        }
        Section {
            if showsUnfiled || isFiltering {
                rows(app.sidebar.unfiled, section: Self.unfiledSection, limit: Self.initialUnfiledRows, indent: 0)
                if app.sidebar.unfiled.isEmpty { placeholder(isNarrowed ? "没有匹配的会话" : "还没有无目录的会话") }
            }
        } header: {
            SectionHeader(title: "会话", isExpanded: $showsUnfiled) {
                newSessionButton
            }
        }
    }

    private var newSessionButton: some View {
        Button("新建无目录会话", systemImage: "square.and.pencil") { app.showNewSession() }
            .labelStyle(.iconOnly)
            .buttonStyle(.quietIcon)
            .help("新建不使用项目目录的会话（⌘N）")
    }

    private var isFiltering: Bool { !app.searchText.isEmpty }
    /// Some sessions may be left out, so an empty list does not mean that there are none.
    private var isNarrowed: Bool { isFiltering || app.sidebarProvider != nil }

    @ViewBuilder
    private var projects: some View {
        let all = app.sidebar.projects
        let visible = isFiltering || showsAllProjects ? all[...] : all.prefix(Self.initialProjects)
        ForEach(visible) { project in
            ProjectRow(project: project)
            if !project.isCollapsed {
                rows(project.rows, section: project.path, limit: Self.initialRows, indent: 22)
            }
        }
        if all.count > visible.count || showsAllProjects && all.count > Self.initialProjects && !isFiltering {
            Button(showsAllProjects ? "收起较早的项目" : "全部项目（\(all.count)）") {
                withAnimation(.snappy(duration: 0.18)) { showsAllProjects.toggle() }
            }
            .buttonStyle(.plain)
            .font(Theme.sidebarCaption)
            .foregroundStyle(.secondary)
        }
        if all.isEmpty { placeholder(isNarrowed ? "没有匹配的项目会话" : "还没有项目") }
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

/// Title that folds its section, with an action that appears on hover.
private struct SectionHeader<Action: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder let action: Action
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button { withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() } } label: {
                HStack(spacing: 4) {
                    Text(title).font(Theme.sidebarHeader)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .opacity(isHovering || !isExpanded ? 1 : 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "折叠\(title)" : "展开\(title)")
            action
        }
        .onHover { isHovering = $0 }
    }
}

/// Fixed height and a highlight under the pointer. What a row shows on hover must never resize it,
/// or the list moves under the pointer.
private struct SidebarRowStyle: ViewModifier {
    /// Selected rows already have the list's own highlight.
    var isSelected = false
    /// Highlighted like a selection, for rows that are not part of the list's selection.
    var isActive = false
    var onHover: (Bool) -> Void = { _ in }
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .frame(height: Theme.sidebarRowHeight)
            // The list's own padding belongs to the row as well, so that there are no gaps between rows.
            .padding(.vertical, Theme.sidebarRowPadding)
            .contentShape(.rect)
            .onHover {
                isHovering = $0
                onHover($0)
            }
            .padding(.vertical, -Theme.sidebarRowPadding)
            .listRowBackground(
                RoundedRectangle(cornerRadius: 8).fill(fill).padding(.horizontal, 10)
            )
    }

    private var fill: Color {
        if isActive { return Theme.subtleFill }
        return isHovering && !isSelected ? Theme.hoverFill : .clear
    }
}

private struct NewSessionRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Button { app.showNewSession() } label: {
            Label("新建会话", systemImage: "square.and.pencil")
                .font(Theme.sidebarFont)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .modifier(SidebarRowStyle(isActive: app.currentConversation == nil))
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
                    .font(Theme.sidebarFont)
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
        .frame(minHeight: Theme.sidebarRowHeight)
    }
}

/// Narrows the list to one client's sessions, and switches between projects and latest activity.
private struct FilterRow: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 2) {
            Button { app.sidebarProvider = nil } label: { Text("全部").font(Theme.sidebarCaption) }
                .buttonStyle(QuietButtonStyle(isActive: app.sidebarProvider == nil))
                .accessibilityAddTraits(app.sidebarProvider == nil ? .isSelected : [])
                .help("显示所有客户端的会话")
            ForEach(providers) { provider in
                let isActive = app.sidebarProvider == provider
                Button { app.sidebarProvider = isActive ? nil : provider } label: {
                    FamilyIcon(family: provider.family, size: 14)
                }
                .buttonStyle(QuietButtonStyle(isActive: isActive))
                .accessibilityLabel("只看 \(provider.displayName)")
                .accessibilityAddTraits(isActive ? .isSelected : [])
                .help(isActive ? "显示所有客户端的会话" : "只看 \(provider.displayName) 的会话")
            }
            Spacer(minLength: 0)
            Button("按最新消息排序", systemImage: "clock") { app.sortsSidebarByActivity.toggle() }
                .labelStyle(.iconOnly)
                .buttonStyle(QuietButtonStyle(isActive: app.sortsSidebarByActivity))
                .accessibilityAddTraits(app.sortsSidebarByActivity ? .isSelected : [])
                .help(app.sortsSidebarByActivity ? "改为按项目分组" : "改为按最新消息排序，不分项目")
        }
        .frame(height: Theme.sidebarRowHeight)
        .selectionDisabled()
    }

    /// Third-party APIs are offered only to those who use them.
    private var providers: [ProviderID] {
        ProviderID.allCases.filter {
            $0 != .api || app.sidebar.providers.contains(.api) || app.sidebarProvider == .api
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
                    Text(project.name).font(Theme.sidebarFont).lineLimit(1)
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
        .modifier(SidebarRowStyle { isHovering = $0 })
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
                .font(Theme.sidebarFont)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.leading, indent)
        .modifier(SidebarRowStyle(isSelected: app.selectedKey == row.id) { isHovering = $0 })
        .help(row.projectName.map { "\(row.title)\n\($0)" } ?? row.title)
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
        HStack(spacing: 2) {
            SettingsLink { Label("设置", systemImage: "gearshape").font(Theme.sidebarFont) }
                .buttonStyle(.quiet)
            UsageButton()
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
