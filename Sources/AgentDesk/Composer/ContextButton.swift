import AgentCore
import SwiftUI

/// Ring showing how full the context window is; opens the context and usage details.
struct ContextButton: View {
    @Environment(AppModel.self) private var app
    let conversation: Conversation?
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            ProgressRing(fraction: conversation?.contextUsage?.usedFraction ?? 0, tint: tint, lineWidth: 2.2)
                .frame(width: 15, height: 15)
        }
        .buttonStyle(QuietButtonStyle(padding: EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6), isActive: isPresented))
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            ContextPopover(conversation: conversation, provider: app.activeProvider)
        }
        .help(helpText)
        .accessibilityLabel("上下文与用量")
    }

    private var tint: Color {
        switch conversation?.contextUsage?.usedFraction ?? 0 {
        case 0.9...: .red
        case 0.75...: .orange
        default: .primary.opacity(0.75)
        }
    }

    private var helpText: String {
        guard let usage = conversation?.contextUsage else { return "上下文与用量" }
        return "上下文已用 \(usage.usedFraction.formatted(.percent.precision(.fractionLength(0))))"
    }
}

struct ProgressRing: View {
    let fraction: Double
    var tint: Color = .primary
    var lineWidth: CGFloat = 2.5

    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.18), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(lineWidth / 2)
        .animation(.snappy, value: fraction)
    }
}

private struct ContextPopover: View {
    @Environment(AppModel.self) private var app
    let conversation: Conversation?
    let provider: ProviderID

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let conversation {
                ContextSection(usage: conversation.contextUsage)
                    .padding(16)
            }
            if provider != .api {
                if conversation != nil { Divider() }
                UsageSection(
                    limits: app.catalog.limits[provider],
                    isLoading: app.catalog.loadingLimits.contains(provider),
                    clientName: provider.displayName
                )
                .padding(16)
            } else if conversation == nil {
                Text("会话开始后显示上下文用量。").foregroundStyle(.secondary).padding(16)
            }
        }
        .frame(width: 320)
        .task(id: conversation?.id) {
            async let context: Void? = conversation?.refreshContextUsage()
            async let limits: Void = app.catalog.loadLimits(app.provider(provider))
            _ = await (context, limits)
        }
    }
}

private struct ContextSection: View {
    let usage: ContextUsage?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("上下文窗口").foregroundStyle(.secondary)
            if let usage {
                HStack(alignment: .firstTextBaseline) {
                    Text("已用 \(usage.usedFraction.formatted(.percent.precision(.fractionLength(0))))").fontWeight(.medium)
                    Spacer()
                    Text("\(usage.usedTokens.compactTokens) / \(usage.windowTokens.compactTokens) tokens")
                        .foregroundStyle(.secondary)
                }
                SegmentBar(usage: usage).frame(height: 6)
                VStack(spacing: 7) {
                    ForEach(ContextUsage.Segment.Kind.allCases, id: \.self) { kind in
                        let segments = usage.segments.filter { $0.kind == kind }
                        if !segments.isEmpty {
                            legend(kind.title, tokens: usage.tokens(of: kind), colour: kind.colour)
                            if segments.count > 1 {
                                ForEach(segments, id: \.name) { segment in
                                    detail(segment.name, tokens: segment.tokens)
                                }
                            }
                        }
                    }
                    if usage.segments.isEmpty { legend("已用", tokens: usage.usedTokens, colour: .primary.opacity(0.8)) }
                    legend("剩余", tokens: usage.freeTokens, colour: nil)
                }
                if usage.isBreakdownEstimated {
                    Text("客户端只报告总量，分类为估算值。").font(.caption).foregroundStyle(.tertiary)
                }
            } else {
                Text("发送消息后显示。").foregroundStyle(.tertiary)
            }
        }
        .monospacedDigit()
    }

    private func legend(_ title: String, tokens: Int, colour: Color?) -> some View {
        HStack(spacing: 9) {
            Group {
                if let colour { Circle().fill(colour) } else { Circle().strokeBorder(.secondary, lineWidth: 1) }
            }
            .frame(width: 8, height: 8)
            Text(title)
            Spacer()
            Text(tokens.compactTokens)
        }
    }

    private func detail(_ title: String, tokens: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(tokens.compactTokens)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.leading, 17)
    }
}

private struct SegmentBar: View {
    let usage: ContextUsage

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if usage.segments.isEmpty {
                    bar(usage.usedTokens, colour: .primary.opacity(0.8), width: geometry.size.width)
                }
                ForEach(ContextUsage.Segment.Kind.allCases, id: \.self) { kind in
                    bar(usage.tokens(of: kind), colour: kind.colour, width: geometry.size.width)
                }
                Spacer(minLength: 0)
            }
        }
        .background(.primary.opacity(0.1))
        .clipShape(.capsule)
        .accessibilityHidden(true)
    }

    private func bar(_ tokens: Int, colour: Color, width: CGFloat) -> some View {
        colour.frame(width: width * CGFloat(tokens) / CGFloat(max(usage.windowTokens, usage.usedTokens, 1)))
    }
}

extension ContextUsage.Segment.Kind {
    fileprivate var title: String {
        switch self {
        case .instructions: "指令与工具"
        case .conversation: "对话"
        }
    }

    fileprivate var colour: Color {
        switch self {
        case .instructions: .primary.opacity(0.8)
        case .conversation: .primary.opacity(0.45)
        }
    }
}

private struct UsageSection: View {
    let limits: UsageLimits?
    let isLoading: Bool
    let clientName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("用量").foregroundStyle(.secondary)
                Spacer()
                if isLoading { ProgressView().controlSize(.mini) }
            }
            if let limits, !limits.groups.isEmpty {
                ForEach(limits.groups, id: \.self) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(group.title ?? clientName).fontWeight(.medium)
                        ForEach(group.windows, id: \.self) { UsageWindowRow(window: $0) }
                    }
                }
            } else if !isLoading {
                Text("暂时无法读取用量。").foregroundStyle(.tertiary)
            }
        }
    }
}

/// One quota window: when it resets and how much is left.
struct UsageWindowRow: View {
    let window: UsageLimits.Window

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(window.title)
                if let resetsAt = window.resetsAt, window.remainingFraction < 1 {
                    Text(resetsAt.resetDescription()).font(.callout)
                }
            }
            Spacer()
            Text("剩余 \(window.remainingFraction.formatted(.percent.precision(.fractionLength(0))))")
            ProgressRing(fraction: window.remainingFraction, tint: tint(window.remainingFraction))
                .frame(width: 17, height: 17)
        }
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    private func tint(_ remaining: Double) -> Color {
        switch remaining {
        case ..<0.1: .red
        case ..<0.25: .orange
        default: .green
        }
    }
}
