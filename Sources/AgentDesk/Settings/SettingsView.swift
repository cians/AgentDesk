import AgentCore
import SessionLibrary
import SwiftUI

enum SettingsTab: String {
    case general, appearance, clients, api
    static let storageKey = "settingsTab"
}

struct SettingsView: View {
    @AppStorage(SettingsTab.storageKey) private var tab = SettingsTab.clients.rawValue

    var body: some View {
        TabView(selection: $tab) {
            Tab("通用", systemImage: "gearshape", value: SettingsTab.general.rawValue) { GeneralSettings() }
            Tab("外观", systemImage: "paintbrush", value: SettingsTab.appearance.rawValue) { AppearanceSettings() }
            Tab("客户端", systemImage: "terminal", value: SettingsTab.clients.rawValue) { ClientSettings() }
            Tab("第三方 API", systemImage: "network", value: SettingsTab.api.rawValue) { APISettings() }
        }
        .frame(width: 720, height: 520)
    }
}

private struct GeneralSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        Form {
            Section {
                Picker(selection: $app.defaultPermissionMode) {
                    ForEach(PermissionMode.allCases) { Text($0.displayName).tag($0) }
                } label: {
                    Text("默认权限")
                    Text("\(app.defaultPermissionMode.detail)。用于新会话，以及第一次在这里继续的会话。")
                }
            }
            Section {
                Toggle(isOn: $app.allowsSessionTools) {
                    Text("会话协作")
                    Text("会话里的 Agent 可以读取其他会话，也可以新建、监控它们，并在你允许后代你回复、批准它们的请求。打开后对新连接的会话生效。")
                }
                if app.allowsSessionTools {
                    LimitField(
                        title: "每次监控的提醒上限", detail: "达到后监控自动结束。每次提醒都会消耗额度。",
                        value: $app.sessionToolLimits.wakeUps
                    )
                    LimitField(
                        title: "连续操作上限", detail: "你没有新发言时，Agent 最多操作其他会话的次数。",
                        value: $app.sessionToolLimits.actions
                    )
                    Toggle(isOn: $app.sessionToolLimits.countsApprovals) {
                        Text("代批计入上限")
                        Text("关闭后，代你批准请求以及因此产生的提醒不占用上面的次数，但仍会消耗额度。")
                    }
                }
            }
            Section {
                Toggle(isOn: $app.showsAutomatedSessions) {
                    Text("显示自动化会话")
                    Text("由脚本、SDK 或评测任务在后台创建的会话。")
                }
                LabeledContent {
                    Button("全部恢复") { app.unarchiveAll() }.disabled(app.archivedCount == 0)
                } label: {
                    Text("已归档的会话")
                    Text("\(app.archivedCount) 个。归档只影响 AgentDesk，不改动客户端里的记录。")
                }
            }
            Section {
                LabeledContent {
                    Button("在访达中显示") {
                        try? FileManager.default.createDirectory(at: app.paths.workspaces, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(app.paths.workspaces)
                    }
                } label: {
                    Text("无目录会话的工作区")
                    Text("没有选择项目目录时，每个会话会在这里得到一个独立的空目录。")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// A number to type in, or to change in steps.
private struct LimitField: View {
    let title: String
    let detail: String
    @Binding var value: Int

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                TextField(title, value: limited, format: .number.grouping(.never))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
                Text("次")
                Stepper(title, value: limited, in: SessionToolLimits.range, step: 10).labelsHidden()
            }
        } label: {
            Text(title)
            Text(detail)
        }
    }

    private var limited: Binding<Int> {
        Binding { value } set: { value = SessionToolLimits.clamp($0) }
    }
}

private struct ClientSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Form {
            ForEach([ProviderID.claude, .codex, .antigravity]) { ClientSection(id: $0) }
        }
        .formStyle(.grouped)
    }
}

private struct ClientSection: View {
    @Environment(AppModel.self) private var app
    let id: ProviderID
    @State private var path = ""

    var body: some View {
        let status = app.catalog.statuses[id]
        Section {
            LabeledContent {
                if app.catalog.isLoading(id) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("重新检测") { Task { await app.reloadModels(of: id) } }
                }
            } label: {
                HStack(spacing: 8) {
                    FamilyIcon(family: id.family, size: 16)
                    Text(id.displayName).fontWeight(.medium)
                    if let version = status?.version { Text(version).foregroundStyle(.secondary) }
                }
                Label(statusText(status), systemImage: statusIcon(status))
                    .foregroundStyle(status?.state == .ready ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            }
            if status?.state == .notSignedIn {
                LabeledContent("登录") {
                    Text(id.loginCommand).font(.body.monospaced()).textSelection(.enabled)
                }
            }
            TextField(text: $path, prompt: Text(status?.executablePath?.abbreviatingHome ?? "自动查找")) {
                Text("可执行文件")
            }
            .onSubmit { Task { await app.setExecutablePath(path, of: id) } }
        }
        .onAppear { path = app.executablePath(of: id) }
    }

    private func statusText(_ status: ProviderStatus?) -> String {
        switch status?.state {
        case .ready:
            let count = app.catalog.models(of: id).count
            return ["已就绪", status?.accountLabel, "\(count) 个模型"].compactMap(\.self).joined(separator: " · ")
        case .notInstalled: return "没有找到可执行文件"
        case .notSignedIn: return "尚未登录"
        case .unavailable(let reason): return reason
        case nil: return "正在检测…"
        }
    }

    private func statusIcon(_ status: ProviderStatus?) -> String {
        switch status?.state {
        case .ready: "checkmark.circle"
        case nil: "ellipsis.circle"
        default: "exclamationmark.triangle"
        }
    }
}

extension ProviderID {
    /// What to run in a terminal to sign in.
    fileprivate var loginCommand: String {
        switch self {
        case .claude: "claude auth login"
        case .codex: "codex login"
        case .antigravity: "agy login"
        case .api: ""
        }
    }
}
