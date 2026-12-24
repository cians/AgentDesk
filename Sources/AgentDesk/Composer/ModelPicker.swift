import AgentCore
import SwiftUI

/// Shows the active model and opens the picker.
struct ModelPickerButton: View {
    @Environment(AppModel.self) private var app
    @State private var isPresented = false

    var body: some View {
        let model = app.activeModel
        Button { isPresented.toggle() } label: {
            HStack(spacing: 6) {
                FamilyIcon(family: model?.family ?? app.activeProvider.family, size: 13)
                Text(model?.displayName ?? app.activeSettings.modelID ?? placeholder).foregroundStyle(.primary)
                if let effort = app.activeSettings.effort, model?.efforts.isEmpty == false {
                    Text(effort.displayName)
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.7)
            }
            .lineLimit(1)
        }
        .buttonStyle(QuietButtonStyle(isActive: isPresented))
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            ModelPicker(isPresented: $isPresented)
        }
        .focusedSceneValue(\.showModelPicker) { isPresented = true }
        .help("选择模型和推理强度（⇧⌘M）")
    }

    /// Sessions that never recorded a model continue with whatever the client uses by default.
    private var placeholder: String { app.currentConversation == nil ? "选择模型" : "默认模型" }
}

/// Two panes: clients on the left, their models on the right, reasoning effort below.
/// An existing session can only use its own client's models, so the left pane disappears.
private struct ModelPicker: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openSettings) private var openSettings
    @Binding var isPresented: Bool
    @State private var shownProvider: ProviderID?
    @State private var showsLegacy = false

    private var isNewSession: Bool { app.currentConversation == nil }
    private var provider: ProviderID { isNewSession ? shownProvider ?? app.activeProvider : app.activeProvider }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if isNewSession {
                    providerList
                    Divider()
                }
                modelList
            }
            .frame(height: 340)
            if let model = app.activeModel, model.provider == provider, !model.efforts.isEmpty {
                Divider()
                EffortSelector(model: model)
            }
            if !isNewSession {
                Divider()
                Text("更换其他家族的模型，请新建会话")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 7)
            }
        }
        .frame(width: isNewSession ? 460 : 320)
    }

    private var providerList: some View {
        VStack(spacing: 2) {
            ForEach(ProviderID.allCases) { id in
                Button {
                    shownProvider = id
                    showsLegacy = false
                } label: {
                    HStack(spacing: 8) {
                        FamilyIcon(family: id.family, size: 15)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(id.familyTitle)
                            Text(id == .api ? "自定义接口" : id.displayName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(id == provider ? Theme.subtleFill : .clear, in: .rect(cornerRadius: 8))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .frame(width: 140)
    }

    private var modelList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                let models = app.catalog.models(of: provider)
                let current = models.filter { !$0.isLegacy || $0.id == app.activeSettings.modelID }
                let legacy = models.filter { $0.isLegacy && $0.id != app.activeSettings.modelID }
                let groups = current.map(\.group).reduce(into: [String?]()) { if !$0.contains($1) { $0.append($1) } }
                ForEach(groups, id: \.self) { group in
                    if let group { sectionTitle(group) }
                    ForEach(current.filter { $0.group == group }, content: row)
                }
                if !legacy.isEmpty {
                    if showsLegacy {
                        sectionTitle("更多模型")
                        ForEach(legacy, content: row)
                    } else {
                        Button("更多模型（\(legacy.count)）") { showsLegacy = true }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                    }
                }
                if models.isEmpty { emptyState }
                if provider == .api { addEndpointButton }
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func row(_ model: ModelInfo) -> some View {
        let isSelected = model.id == app.activeSettings.modelID && model.provider == app.activeProvider
        return ModelRow(model: model, isSelected: isSelected) {
            app.select(model)
            if model.efforts.isEmpty { isPresented = false }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if app.catalog.loading.contains(provider) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取模型…").foregroundStyle(.secondary)
            }
            .padding(10)
        } else if provider == .api {
            Text("添加兼容 OpenAI 或 Anthropic 接口的服务后，它的模型会出现在这里。")
                .foregroundStyle(.secondary)
                .padding(10)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(app.catalog.errors[provider] ?? "没有可用的模型。").foregroundStyle(.secondary)
                Button("重试") { Task { await app.reloadModels(of: provider) } }
            }
            .padding(10)
        }
    }

    private var addEndpointButton: some View {
        Button {
            isPresented = false
            UserDefaults.standard.set(SettingsTab.api.rawValue, forKey: SettingsTab.storageKey)
            openSettings()
        } label: {
            Label("添加第三方 API…", systemImage: "plus")
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
    }
}

extension ProviderID {
    var familyTitle: String {
        switch self {
        case .claude: "Claude"
        case .codex: "GPT"
        case .antigravity: "Gemini"
        case .api: "第三方 API"
        }
    }
}

private struct ModelRow: View {
    let model: ModelInfo
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                FamilyIcon(family: model.family, size: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.displayName)
                    if let detail = model.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if isSelected { Image(systemName: "checkmark").fontWeight(.semibold) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isHovering ? Theme.subtleFill : .clear, in: .rect(cornerRadius: 8))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(model.detail ?? model.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct EffortSelector: View {
    @Environment(AppModel.self) private var app
    let model: ModelInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("推理强度").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 2) {
                option(nil, title: "默认")
                ForEach(model.efforts, id: \.self) { option($0, title: $0.displayName) }
            }
            .padding(2)
            .background(Theme.subtleFill, in: .rect(cornerRadius: 9))
        }
        .padding(12)
    }

    private func option(_ effort: ReasoningEffort?, title: String) -> some View {
        let isSelected = app.activeSettings.effort == effort
        return Button(title) { app.activeSettings.effort = effort }
            .buttonStyle(.plain)
            .font(.callout)
            .fontWeight(isSelected ? .medium : .regular)
            .foregroundStyle(isSelected ? .primary : .secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .background(isSelected ? AnyShapeStyle(Theme.composer) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 7))
            .contentShape(.rect)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension FocusedValues {
    @Entry var showModelPicker: (() -> Void)?
}
