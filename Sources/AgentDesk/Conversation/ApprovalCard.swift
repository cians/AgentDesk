import AgentCore
import SwiftUI

/// Sits above the composer while the agent waits for the user.
struct ApprovalCard: View {
    let conversation: Conversation
    let request: ApprovalRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch request.subject {
            case .questions(let questions):
                QuestionForm(questions: questions) { conversation.respond(to: request, with: $0) }
            default:
                ApprovalPrompt(
                    request: request,
                    directory: conversation.directory,
                    askingAgent: request.subagentID.flatMap { conversation.subagents.agent($0)?.title },
                    remaining: conversation.approvals.count - 1
                ) {
                    conversation.respond(to: request, with: $0)
                }
            }
        }
        .padding(16)
        .background(Theme.composer, in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.orange.opacity(0.45)) }
        .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
    }
}

private struct ApprovalPrompt: View {
    let request: ApprovalRequest
    let directory: String
    /// Title of the sub-agent that asks; `nil` for the main agent.
    let askingAgent: String?
    let remaining: Int
    let onDecision: (ApprovalDecision) -> Void
    @State private var isGivingFeedback = false
    @State private var feedback = ""
    @FocusState private var isFeedbackFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.orange)
            Text(title).fontWeight(.medium)
            Spacer()
            if remaining > 0 { Text("还有 \(remaining) 项").font(.callout).foregroundStyle(.secondary) }
        }
        if let askingAgent {
            Label("来自子 Agent：\(askingAgent)", systemImage: "person.2")
                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        if let reason = request.reason, !reason.isEmpty {
            Text(reason).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
        subject
        if isGivingFeedback {
            TextField("告诉它应该怎么做…", text: $feedback, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .focused($isFeedbackFocused)
                .onSubmit { onDecision(.deny(feedback: feedback.isEmpty ? nil : feedback)) }
        }
        actions
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if isGivingFeedback {
                Button("返回") { isGivingFeedback = false }
                Spacer()
                Button("拒绝并说明") { onDecision(.deny(feedback: feedback.isEmpty ? nil : feedback)) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button(isPlan ? "继续规划…" : "拒绝并说明…") {
                    isGivingFeedback = true
                    isFeedbackFocused = true
                }
                if !isPlan { Button("拒绝") { onDecision(.deny(feedback: nil)) } }
                Spacer()
                if let label = request.sessionGrantLabel {
                    Button(label) { onDecision(.allowForSession) }.lineLimit(1)
                }
                Button(isPlan ? "批准并开始" : "允许") { onDecision(.allow) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("⌘↩")
            }
        }
        .controlSize(.large)
    }

    @ViewBuilder
    private var subject: some View {
        switch request.subject {
        case .command(let command, let directory):
            CodeBox(text: command)
            if let directory {
                Label(directory.abbreviatingHome, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        case .fileChanges(let changes):
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(changes, id: \.path) { DiffPreview(change: $0, directory: directory) }
                }
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
        case .tool(_, let input):
            CodeBox(text: input)
        case .action(_, let detail):
            ScrollView {
                Text(detail)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 220)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.subtleFill, in: .rect(cornerRadius: 9))
        case .plan(let markdown):
            ScrollView {
                Text(markdown).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
        case .questions:
            EmptyView()
        }
    }

    private var isPlan: Bool {
        if case .plan = request.subject { true } else { false }
    }

    private var title: String {
        switch request.subject {
        case .command: "允许运行这条命令吗？"
        case .fileChanges(let changes): changes.count == 1 ? "允许修改这个文件吗？" : "允许修改 \(changes.count) 个文件吗？"
        case .tool(let name, _): "允许使用「\(name)」吗？"
        case .action(let name, _): "允许\(name)吗？"
        case .plan: "计划已就绪"
        case .questions: ""
        }
    }

    private var icon: String {
        switch request.subject {
        case .command: "terminal"
        case .fileChanges: "pencil.line"
        case .tool: "wrench.and.screwdriver"
        case .action: "bubble.left.and.bubble.right"
        case .plan: "list.bullet.clipboard"
        case .questions: "questionmark.bubble"
        }
    }
}

/// Monospaced text that scrolls once it gets long.
private struct CodeBox: View {
    let text: String

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text)
                .font(.system(size: 12.5, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
        }
        .defaultScrollAnchor(.topLeading)
        .frame(maxWidth: .infinity, maxHeight: 180, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.subtleFill, in: .rect(cornerRadius: 9))
    }
}

private struct DiffPreview: View {
    let change: FileChange
    let directory: String
    @State private var width: CGFloat = 0
    private static let lineLimit = 300

    private var displayPath: String {
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        return change.path.hasPrefix(prefix) ? String(change.path.dropFirst(prefix.count)) : change.path.abbreviatingHome
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(displayPath).lineLimit(1).truncationMode(.middle).help(change.path)
                Spacer()
                Text("+\(change.additions)").foregroundStyle(.green)
                Text("−\(change.deletions)").foregroundStyle(.red)
            }
            .font(.caption.monospaced())
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            let lines = change.diff.textLines
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(lines.prefix(Self.lineLimit).enumerated(), id: \.offset) { _, line in
                        Text(line.isEmpty ? " " : String(line))
                            .foregroundStyle(line.hasPrefix("@@") ? .secondary : .primary)
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(background(of: line))
                    }
                    if lines.count > Self.lineLimit {
                        Text("…还有 \(lines.count - Self.lineLimit) 行").foregroundStyle(.secondary).padding(10)
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .padding(.vertical, 4)
                // Short lines keep their colour up to the edge.
                .frame(minWidth: width, alignment: .leading)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
        .background(Theme.subtleFill, in: .rect(cornerRadius: 9))
        .clipShape(.rect(cornerRadius: 9))
    }

    private func background(of line: Substring) -> Color {
        switch line.first {
        case "+": .green.opacity(0.14)
        case "-": .red.opacity(0.13)
        default: .clear
        }
    }
}

/// Multiple-choice questions with an optional free-text answer.
private struct QuestionForm: View {
    let questions: [UserQuestion]
    let onDecision: (ApprovalDecision) -> Void
    @State private var selected: [String: Set<String>] = [:]
    @State private var custom: [String: String] = [:]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(questions) { question in
                    VStack(alignment: .leading, spacing: 8) {
                        if let header = question.header {
                            Text(header).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(question.question).fontWeight(.medium).textSelection(.enabled)
                        ForEach(question.options, id: \.label) { option(for: question, $0) }
                        TextField("其他…", text: customAnswer(for: question)).textFieldStyle(.roundedBorder)
                    }
                }
            }
        }
        .frame(maxHeight: 380)
        .fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("跳过") { onDecision(.deny(feedback: nil)) }
            Spacer()
            Button("提交") { onDecision(.answers(answers)) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(answers.count < questions.count)
        }
        .controlSize(.large)
    }

    private func option(for question: UserQuestion, _ option: UserQuestion.Option) -> some View {
        let isSelected = selected[question.id]?.contains(option.label) == true
        return Button { toggle(option.label, in: question) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: icon(isSelected: isSelected, allowsMultiple: question.allowsMultiple))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                    if let detail = option.detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(Theme.subtleFill, in: .rect(cornerRadius: 9))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func icon(isSelected: Bool, allowsMultiple: Bool) -> String {
        if allowsMultiple { return isSelected ? "checkmark.square.fill" : "square" }
        return isSelected ? "largecircle.fill.circle" : "circle"
    }

    private func toggle(_ label: String, in question: UserQuestion) {
        var labels = selected[question.id] ?? []
        if question.allowsMultiple {
            if labels.remove(label) == nil { labels.insert(label) }
        } else {
            labels = [label]
            custom[question.id] = nil
        }
        selected[question.id] = labels
    }

    private func customAnswer(for question: UserQuestion) -> Binding<String> {
        Binding { custom[question.id] ?? "" } set: { text in
            custom[question.id] = text
            if !question.allowsMultiple, !text.isEmpty { selected[question.id] = nil }
        }
    }

    private var answers: [String: [String]] {
        questions.reduce(into: [:]) { result, question in
            var values = question.options.map(\.label).filter { selected[question.id]?.contains($0) == true }
            let text = (custom[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { values.append(text) }
            if !values.isEmpty { result[question.id] = values }
        }
    }
}
