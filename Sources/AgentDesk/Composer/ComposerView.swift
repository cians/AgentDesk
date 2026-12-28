import AgentCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Prompt field with attachments, permission mode, context usage, model picker and send button.
struct ComposerView: View {
    @Environment(AppModel.self) private var app
    @Binding var draft: Draft
    /// `nil` on the new-session page.
    let conversation: Conversation?
    var placeholder: String
    let onSubmit: () -> Void

    @State private var isDropTarget = false
    @State private var isImportingFiles = false
    @State private var highlightedCommand = 0
    @State private var dismissedCommandPrefix: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let conversation, !conversation.queue.isEmpty { QueueStrip(conversation: conversation) }
            if !draft.attachments.isEmpty { AttachmentStrip(attachments: $draft.attachments) }
            PromptEditor(
                text: $draft.text,
                placeholder: placeholder,
                font: app.appearance.nativeFont,
                focusToken: [AnyHashable(conversation?.id), AnyHashable(app.focusRequests)],
                onKey: handle,
                onPasteImage: { draft.attach(pastedImage: $0, in: app.paths.pastedImages) },
                onPasteFiles: { draft.attach($0) }
            )
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .frame(minHeight: 38, alignment: .top)
            toolbar
        }
        .background(Theme.composer, in: .rect(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(isDropTarget ? AnyShapeStyle(.tint) : AnyShapeStyle(Theme.hairline), lineWidth: isDropTarget ? 2 : 1)
        }
        .shadow(color: .black.opacity(0.06), radius: 10, y: 3)
        .overlay(alignment: .topLeading) {
            if !suggestions.isEmpty {
                CommandSuggestions(commands: suggestions, highlighted: highlightedCommand, onPick: complete)
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            draft.attach(urls.filter(\.isFileURL))
            return true
        } isTargeted: { isDropTarget = $0 }
        .fileImporter(isPresented: $isImportingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { draft.attach(urls) }
        }
        .onChange(of: draft.text) { highlightedCommand = 0 }
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            Button("添加附件", systemImage: "plus") { isImportingFiles = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.quietIcon)
                .help("添加图片或文件")
            PermissionMenu()
            Spacer(minLength: 8)
            ContextButton(conversation: conversation)
            ModelPickerButton()
            sendButton.padding(.leading, 6)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var sendButton: some View {
        if let conversation, conversation.isRunning, draft.isEmpty {
            RoundButton(title: "停止", systemImage: "stop.fill", isProminent: true) { conversation.interrupt() }
                .help("停止（Esc）")
        } else {
            RoundButton(title: "发送", systemImage: "arrow.up", isProminent: !draft.isEmpty, action: onSubmit)
                .disabled(draft.isEmpty)
                .help(conversation?.isRunning == true ? "排队发送（↩）" : "发送（↩）")
        }
    }

    // MARK: Keys and slash commands

    private func handle(_ key: PromptEditor.Key) -> Bool {
        let suggestions = suggestions
        switch key {
        case .submit:
            if !suggestions.isEmpty {
                complete(suggestions[min(highlightedCommand, suggestions.count - 1)])
            } else if !draft.isEmpty {
                onSubmit()
            }
            return true
        case .tab:
            guard !suggestions.isEmpty else { return false }
            complete(suggestions[min(highlightedCommand, suggestions.count - 1)])
            return true
        case .up, .down:
            guard !suggestions.isEmpty else { return false }
            let step = key == .up ? suggestions.count - 1 : 1
            highlightedCommand = (highlightedCommand + step) % suggestions.count
            return true
        case .cancel:
            if !suggestions.isEmpty {
                dismissedCommandPrefix = draft.text
                return true
            }
            guard let conversation, conversation.isRunning else { return false }
            conversation.interrupt()
            return true
        }
    }

    /// Commands matching a draft that consists of nothing but `/name`.
    private var suggestions: [SlashCommand] {
        guard draft.text.hasPrefix("/"), !draft.text.contains(where: \.isWhitespace),
              draft.text != dismissedCommandPrefix
        else { return [] }
        let query = draft.text.dropFirst().lowercased()
        let commands = app.catalog.commands[app.activeProvider] ?? []
        let matches = query.isEmpty ? commands : commands.filter { $0.name.lowercased().contains(query) }
        return matches.sorted { lhs, rhs in
            let (left, right) = (lhs.name.lowercased().hasPrefix(query), rhs.name.lowercased().hasPrefix(query))
            return left == right ? lhs.name < rhs.name : left
        }
    }

    private func complete(_ command: SlashCommand) {
        draft.text = "/\(command.name) "
    }
}

struct RoundButton: View {
    let title: String
    let systemImage: String
    let isProminent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(isProminent ? Theme.background : .secondary)
                .frame(width: 28, height: 28)
                .background(isProminent ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.subtleFill), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

private struct CommandSuggestions: View {
    let commands: [SlashCommand]
    let highlighted: Int
    let onPick: (SlashCommand) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(commands.enumerated(), id: \.element.id) { index, command in
                        Button { onPick(command) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("/\(command.name)").fontWeight(.medium)
                                Text(command.detail).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .font(.callout)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(index == highlighted ? Theme.subtleFill : .clear, in: .rect(cornerRadius: 7))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .padding(6)
            }
            .onChange(of: highlighted) { proxy.scrollTo(highlighted) }
        }
        .frame(maxWidth: 520, maxHeight: min(CGFloat(commands.count) * 30 + 12, 260))
        .background(Theme.composer, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairline) }
        .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
    }
}

private struct QueueStrip: View {
    let conversation: Conversation

    var body: some View {
        VStack(spacing: 0) {
            ForEach(conversation.queue.enumerated(), id: \.offset) { index, input in
                HStack(spacing: 8) {
                    Image(systemName: "clock").foregroundStyle(.tertiary)
                    Text(input.text.isEmpty ? "\(input.attachments.count) 个附件" : input.text.asSessionTitle(limit: 120))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button("移除", systemImage: "xmark") { conversation.removeFromQueue(at: index) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.quietIcon)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.leading, 14)
                .padding(.trailing, 8)
                .padding(.vertical, 3)
            }
        }
        .padding(.top, 8)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct AttachmentStrip: View {
    @Binding var attachments: [Attachment]
    @State private var previewed: URL?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment) {
                        previewed = attachment.path.map { URL(filePath: $0) }
                    } onRemove: {
                        attachments.removeAll { $0.id == attachment.id }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
        }
        .scrollIndicators(.never)
        .quickLookPreview($previewed, in: attachments.compactMap(\.path).map { URL(filePath: $0) })
    }
}

private struct AttachmentChip: View {
    let attachment: Attachment
    let onOpen: () -> Void
    let onRemove: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) { content.contentShape(.rect) }
            .buttonStyle(.plain)
            .overlay(alignment: .topTrailing) {
                if isHovering {
                    Button("移除", systemImage: "xmark.circle.fill", action: onRemove)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.65))
                        .padding(3)
                }
            }
            .onHover { isHovering = $0 }
            .help("预览 \(attachment.name)")
    }

    @ViewBuilder
    private var content: some View {
        if attachment.kind == .image, let path = attachment.path, let image = NSImage(contentsOfFile: path) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 56, height: 56)
                .clipShape(.rect(cornerRadius: 9))
        } else {
            HStack(spacing: 6) {
                Image(systemName: "doc").foregroundStyle(.secondary)
                Text(attachment.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 180)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Theme.subtleFill, in: .rect(cornerRadius: 9))
        }
    }
}

struct PermissionMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let mode = app.activeSettings.permissionMode
        Menu {
            Picker("权限", selection: selection) {
                ForEach(PermissionMode.allCases) { mode in
                    Label {
                        Text(mode.displayName)
                        Text(mode.detail)
                    } icon: {
                        Image(systemName: mode.systemImage)
                    }
                    .tag(mode)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: mode.systemImage)
                Text(mode.displayName)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.7)
            }
            .foregroundStyle(mode == .fullAccess ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.quiet)
        .fixedSize()
        .help("权限模式：\(mode.detail)")
    }

    private var selection: Binding<PermissionMode> {
        Binding { app.activeSettings.permissionMode } set: { app.activeSettings.permissionMode = $0 }
    }
}

extension PermissionMode {
    var systemImage: String {
        switch self {
        case .plan: "list.bullet.clipboard"
        case .ask: "hand.raised"
        case .acceptEdits: "pencil.line"
        case .auto: "checkmark.shield"
        case .fullAccess: "exclamationmark.shield"
        }
    }
}
