import AgentCore
import APIProvider
import SwiftUI

/// Manages third-party LLM services.
struct APISettings: View {
    @Environment(AppModel.self) private var app
    @State private var endpoints: [APIEndpoint] = []
    @State private var selection: String?
    @State private var editing: APIEndpoint?
    @State private var deleting: APIEndpoint?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if endpoints.isEmpty {
                ContentUnavailableView {
                    Label("还没有第三方 API", systemImage: "network")
                } description: {
                    Text("添加兼容 OpenAI 或 Anthropic 接口的服务，它的模型会和其他家族一起出现在模型选择器里。")
                } actions: {
                    addMenu
                }
            } else {
                List(endpoints, selection: $selection) { endpoint in
                    EndpointRow(endpoint: endpoint)
                        .contextMenu {
                            Button("编辑…") { editing = endpoint }
                            Button("删除…", role: .destructive) { deleting = endpoint }
                        }
                }
                .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                    editing = endpoints.first { ids.contains($0.id) }
                }
                Divider()
                HStack {
                    addMenu
                    Spacer()
                    Button("编辑…") { editing = selected }.disabled(selected == nil)
                    Button("删除…") { deleting = selected }.disabled(selected == nil)
                }
                .padding(12)
            }
        }
        .task { await reload() }
        .sheet(item: $editing) { endpoint in
            EndpointEditor(endpoint: endpoint, isNew: !endpoints.contains { $0.id == endpoint.id }) { await reload() }
        }
        .alert("删除「\(deleting?.name ?? "")」？", isPresented: isDeleting, presenting: deleting) { endpoint in
            Button("删除", role: .destructive) { delete(endpoint) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("保存的 API Key 会一并删除，已有会话仍可查看。")
        }
    }

    private var selected: APIEndpoint? { endpoints.first { $0.id == selection } }

    private var isDeleting: Binding<Bool> {
        Binding { deleting != nil } set: { if !$0 { deleting = nil } }
    }

    private var addMenu: some View {
        Menu("添加…") {
            ForEach(EndpointTemplate.all) { template in
                Button(template.name) { editing = template.makeEndpoint() }
            }
            Divider()
            Button("自定义") { editing = APIEndpoint(name: "", baseURL: "", format: .openAIChat) }
        }
        .fixedSize()
    }

    private func reload() async {
        endpoints = await app.apiProvider.endpoints()
        await app.reloadModels(of: .api)
    }

    private func delete(_ endpoint: APIEndpoint) {
        Task {
            do {
                try await app.apiProvider.deleteEndpoint(id: endpoint.id)
            } catch {
                app.alert = AgentError(error).localizedDescription
            }
            await reload()
        }
    }
}

private struct EndpointRow: View {
    let endpoint: APIEndpoint

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(endpoint.name).fontWeight(.medium)
                Spacer()
                Text("\(endpoint.models.count) 个模型").foregroundStyle(.secondary)
            }
            Text("\(endpoint.baseURL) · \(endpoint.format.displayName)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 4)
    }
}

/// Well-known services; only saves typing the address.
private struct EndpointTemplate: Identifiable {
    let name: String
    let baseURL: String
    let format: APIEndpoint.Format
    var id: String { name }

    static let all = [
        EndpointTemplate(name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", format: .openAIChat),
        EndpointTemplate(name: "Moonshot（Kimi）", baseURL: "https://api.moonshot.cn/v1", format: .openAIChat),
        EndpointTemplate(name: "智谱 GLM", baseURL: "https://open.bigmodel.cn/api/paas/v4", format: .openAIChat),
        EndpointTemplate(
            name: "通义千问", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", format: .openAIChat
        ),
        EndpointTemplate(name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", format: .openAIChat),
        EndpointTemplate(name: "OpenAI", baseURL: "https://api.openai.com/v1", format: .openAIResponses),
        EndpointTemplate(name: "Anthropic", baseURL: "https://api.anthropic.com/v1", format: .anthropicMessages),
        EndpointTemplate(name: "Ollama（本机）", baseURL: "http://localhost:11434/v1", format: .openAIChat),
    ]

    func makeEndpoint() -> APIEndpoint { APIEndpoint(name: name, baseURL: baseURL, format: format) }
}

private struct EndpointEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State var endpoint: APIEndpoint
    let isNew: Bool
    let onSave: () async -> Void

    @State private var apiKey = ""
    @State private var hasStoredKey = false
    @State private var available: [APIEndpoint.Model] = []
    @State private var modelFilter = ""
    @State private var customModelID = ""
    @State private var activity: Activity?
    @State private var outcome: Outcome?

    private enum Activity { case fetching, testing, saving }

    private struct Outcome {
        var isError: Bool
        var text: String
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(isNew ? "添加第三方 API" : "编辑第三方 API") {
                    TextField("名称", text: $endpoint.name, prompt: Text("例如 DeepSeek"))
                    Picker("接口格式", selection: $endpoint.format) {
                        ForEach(APIEndpoint.Format.allCases) { Text($0.displayName).tag($0) }
                    }
                    TextField("Base URL", text: $endpoint.baseURL, prompt: Text("https://api.example.com/v1"))
                    SecureField("API Key", text: $apiKey, prompt: Text(hasStoredKey ? "已保存在钥匙串，留空则不修改" : "sk-…"))
                }
                Section {
                    ForEach($endpoint.models) { $model in
                        ModelEditorRow(model: $model) { endpoint.models.removeAll { $0.id == model.id } }
                    }
                    HStack {
                        TextField("模型 ID", text: $customModelID, prompt: Text("手动输入模型 ID"))
                            .labelsHidden()
                            .onSubmit(addCustomModel)
                        Button("添加", action: addCustomModel).disabled(trimmedModelID.isEmpty)
                    }
                } header: {
                    HStack {
                        Text("模型")
                        Spacer()
                        Button("从服务获取", action: fetchModels).disabled(!canConnect || activity != nil)
                    }
                }
                if !available.isEmpty { availableModels }
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
        .frame(width: 600, height: 560)
        .task { hasStoredKey = await app.apiProvider.hasKey(for: endpoint.id) }
    }

    private var availableModels: some View {
        Section("服务提供的模型") {
            if available.count > 12 { TextField("筛选", text: $modelFilter, prompt: Text("筛选")).labelsHidden() }
            ForEach(available.filter { modelFilter.isEmpty || $0.id.localizedCaseInsensitiveContains(modelFilter) }) { model in
                Toggle(model.displayName, isOn: isIncluded(model))
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if activity != nil { ProgressView().controlSize(.small) }
            if let outcome {
                Label(outcome.text, systemImage: outcome.isError ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(outcome.isError ? .orange : .green)
                    .font(.callout)
                    .lineLimit(2)
                    .textSelection(.enabled)
                    .help(outcome.text)
            }
            Spacer()
            Button("测试连接", action: test).disabled(!canConnect || endpoint.models.isEmpty || activity != nil)
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("保存", action: save)
                .keyboardShortcut(.defaultAction)
                .disabled(endpoint.name.isEmpty || endpoint.baseURL.isEmpty || endpoint.models.isEmpty || activity != nil)
        }
        .padding(14)
    }

    private var canConnect: Bool { !endpoint.baseURL.isEmpty }
    private var enteredKey: String? { apiKey.isEmpty ? nil : apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedModelID: String { customModelID.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func isIncluded(_ model: APIEndpoint.Model) -> Binding<Bool> {
        Binding {
            endpoint.models.contains { $0.id == model.id }
        } set: { isOn in
            endpoint.models.removeAll { $0.id == model.id }
            if isOn { endpoint.models.append(model) }
        }
    }

    private func addCustomModel() {
        let id = trimmedModelID
        guard !id.isEmpty else { return }
        if !endpoint.models.contains(where: { $0.id == id }) { endpoint.models.append(APIEndpoint.Model(id: id)) }
        customModelID = ""
    }

    private func perform(_ activity: Activity, _ work: @escaping () async throws -> String?) {
        self.activity = activity
        outcome = nil
        Task {
            do {
                outcome = try await work().map { Outcome(isError: false, text: $0) }
            } catch {
                outcome = Outcome(isError: true, text: AgentError(error).localizedDescription)
            }
            self.activity = nil
        }
    }

    private func fetchModels() {
        perform(.fetching) {
            available = try await app.apiProvider.fetchModels(for: endpoint, apiKey: enteredKey)
            return "找到 \(available.count) 个模型"
        }
    }

    private func test() {
        // The list may be edited before the answer arrives.
        guard let model = endpoint.models.first else { return }
        perform(.testing) {
            try await app.apiProvider.testConnection(endpoint, modelID: model.id, apiKey: enteredKey)
            return "\(model.displayName) 连接正常"
        }
    }

    private func save() {
        perform(.saving) {
            try await app.apiProvider.save(endpoint, apiKey: enteredKey)
            await onSave()
            dismiss()
            return nil
        }
    }
}

private struct ModelEditorRow: View {
    @Binding var model: APIEndpoint.Model
    let onRemove: () -> Void
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            TextField("显示名称", text: $model.displayName)
            TextField("上下文长度", value: $model.contextWindow, format: .number.grouping(.never))
            Toggle("支持图片", isOn: $model.supportsImages)
            Toggle("支持工具调用", isOn: $model.supportsTools)
            Toggle("可调节推理强度", isOn: $model.supportsReasoningEffort)
        } label: {
            HStack {
                Text(model.displayName)
                if model.displayName != model.id { Text(model.id).foregroundStyle(.secondary) }
                Spacer()
                Button("移除", systemImage: "minus.circle", action: onRemove).labelStyle(.iconOnly).buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
