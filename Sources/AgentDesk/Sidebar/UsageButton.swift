import AgentCore
import SwiftUI

/// Opens the remaining quota of all subscriptions, whichever session is open.
struct UsageButton: View {
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Label("用量", systemImage: "gauge.with.dots.needle.50percent").font(Theme.sidebarFont)
        }
        .buttonStyle(QuietButtonStyle(isActive: isPresented))
        .popover(isPresented: $isPresented, arrowEdge: .top) { SubscriptionsPopover() }
        .help("Claude、GPT、Gemini 订阅的剩余用量")
    }
}

private struct SubscriptionsPopover: View {
    @Environment(AppModel.self) private var app
    private static let providers: [ProviderID] = [.claude, .codex, .antigravity]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Self.providers, id: \.self) { id in
                if id != Self.providers.first { Divider() }
                SubscriptionSection(
                    provider: id,
                    status: app.catalog.statuses[id],
                    limits: app.catalog.limits[id],
                    isLoading: app.catalog.loadingLimits.contains(id)
                )
                .padding(16)
            }
        }
        .frame(width: 300)
        .task {
            await withTaskGroup(of: Void.self) { group in
                for id in Self.providers {
                    group.addTask { await app.catalog.loadLimits(app.provider(id)) }
                }
            }
        }
    }
}

private struct SubscriptionSection: View {
    let provider: ProviderID
    let status: ProviderStatus?
    let limits: UsageLimits?
    let isLoading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                FamilyIcon(family: provider.family, size: 15)
                Text(name).fontWeight(.medium)
                if let plan = status?.accountLabel { Text(plan).foregroundStyle(.secondary) }
                Spacer()
                if isLoading { ProgressView().controlSize(.mini) }
            }
            if let windows, !windows.isEmpty {
                ForEach(windows, id: \.self) { UsageWindowRow(window: $0) }
            } else {
                Text(placeholder).foregroundStyle(.tertiary)
            }
        }
    }

    private var name: String {
        switch provider {
        case .claude: "Claude"
        case .codex: "GPT"
        case .antigravity: "Gemini"
        case .api: provider.displayName
        }
    }

    /// The subscription's main quota. Clients also report separate ones, such as Antigravity's for
    /// Claude and GPT models; those are listed in the composer's usage popover.
    private var windows: [UsageLimits.Window]? {
        let groups = limits?.groups ?? []
        let own = groups.first { $0.title?.localizedCaseInsensitiveContains(name) == true }
        return (groups.first { $0.title == nil } ?? own ?? groups.first)?.windows
    }

    private var placeholder: String {
        switch status?.state {
        case .notInstalled: "未安装 \(provider.displayName)"
        case .notSignedIn: "未登录 \(provider.displayName)"
        default: isLoading ? "正在读取…" : "暂时无法读取用量。"
        }
    }
}
