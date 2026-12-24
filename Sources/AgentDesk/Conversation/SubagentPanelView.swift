import AgentCore
import SwiftUI
import TranscriptUI

/// Right-hand side panel: the conversation's sub-agents and the transcript of the selected one.
struct SubagentPanelView: View {
    @Environment(AppModel.self) private var app
    let panel: SubagentPanel
    let provider: ProviderID

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            if panel.path.isEmpty {
                list
            } else {
                transcript
            }
        }
        .background(Theme.background)
    }

    @ViewBuilder private var header: some View {
        HStack(spacing: 8) {
            if !panel.path.isEmpty, panel.path.count > 1 || panel.agents.count > 1 {
                Button("返回", systemImage: "chevron.left") { panel.back() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.quietIcon)
                    .help(panel.path.count > 1 ? "返回上一层" : "全部子 Agent")
            }
            if let agent = panel.visible {
                SubagentStatusIcon(status: agent.status)
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.title.isEmpty ? "子 Agent" : agent.title).font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    let caption = SubagentRow.caption(of: agent, in: app.catalog, provider: provider)
                    if !caption.isEmpty {
                        Text(caption).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .help(agent.title)
            } else {
                Text("子 Agent").font(.system(size: 13, weight: .semibold))
                if !panel.agents.isEmpty {
                    Text("\(panel.agents.count)").font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 0)
            Button("关闭侧栏", systemImage: "xmark") { panel.isPresented = false }
                .labelStyle(.iconOnly)
                .buttonStyle(.quietIcon)
                .help("关闭侧栏")
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(panel.agents) { agent in
                    Button { panel.open(agent.id) } label: { SubagentRow(agent: agent, provider: provider) }
                        .buttonStyle(.quiet)
                }
            }
            .padding(8)
        }
        .overlay {
            if panel.agents.isEmpty {
                ContentUnavailableView {
                    Label("没有子 Agent", systemImage: "person.2")
                } description: {
                    Text("当 AI 把任务交给子 Agent 时，可以在这里查看它们的过程。")
                }
            }
        }
    }

    private var transcript: some View {
        ZStack {
            TranscriptView(controller: app.subagentTranscriptController)
            switch panel.phase {
            case .loading where panel.isEmpty:
                ProgressView().controlSize(.small)
            case .failed(let message):
                ContentUnavailableView {
                    Label("无法读取子 Agent 记录", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                }
            case .ready where panel.isEmpty:
                Text(panel.visible?.status.isFinished == false ? "正在启动…" : "没有记录")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            case .loading, .ready:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SubagentRow: View {
    @Environment(AppModel.self) private var app
    let agent: Subagent
    let provider: ProviderID

    var body: some View {
        HStack(spacing: 9) {
            SubagentStatusIcon(status: agent.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.title.isEmpty ? "子 Agent" : agent.title).font(.system(size: 13)).lineLimit(2)
                let caption = Self.caption(of: agent, in: app.catalog, provider: provider)
                if !caption.isEmpty {
                    Text(caption).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
    }

    static func caption(of agent: Subagent, in catalog: ModelCatalog, provider: ProviderID) -> String {
        let model = agent.modelID.map { catalog.model($0, of: provider)?.displayName ?? $0 }
        return [agent.role, model].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct SubagentStatusIcon: View {
    let status: ToolCall.Status

    var body: some View {
        Group {
            switch status {
            case .running:
                ProgressView().controlSize(.mini)
            case .awaitingApproval:
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            case .completed:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .declined, .cancelled:
                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 13))
        .frame(width: 16, height: 16)
        .accessibilityLabel(label)
        .help(label)
    }

    private var label: String {
        switch status {
        case .running: "进行中"
        case .awaitingApproval: "等待批准"
        case .completed: "已完成"
        case .failed: "失败"
        case .declined: "已拒绝"
        case .cancelled: "已停止"
        }
    }
}
