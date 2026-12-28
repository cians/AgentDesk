import SessionLibrary
import SwiftUI

struct AppearanceSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        Form {
            Section {
                FontPicker(title: "正文字体", families: FontFamily.all, selection: $app.appearance.textFont)
                FontPicker(title: "代码字体", families: FontFamily.monospaced, selection: $app.appearance.codeFont)
                LabeledContent("字号") {
                    HStack(spacing: 10) {
                        Slider(value: $app.appearance.textSize, in: Appearance.textSizes, step: 1).frame(width: 200)
                        Text("\(Int(app.appearance.textSize))").monospacedDigit().frame(width: 22, alignment: .trailing)
                    }
                }
                Picker("行距", selection: $app.appearance.spacing) {
                    ForEach(Appearance.Spacing.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                HStack {
                    Text("用于对话、文档和输入框，改动立即生效。字号也可以用 ⌘+ 和 ⌘− 调整。")
                    Spacer()
                    Button("恢复默认") { app.appearance = Appearance() }
                        .disabled(app.appearance == Appearance())
                }
            }
            Section("预览") { preview }
        }
        .formStyle(.grouped)
    }

    private var preview: some View {
        let appearance = app.appearance
        let lineHeight = TranscriptStyleMetrics.lineSpacing(for: appearance)
        let code = appearance.codeFont.map { Font.custom($0, fixedSize: appearance.textSize * 0.9) }
            ?? .system(size: appearance.textSize * 0.9, design: .monospaced)
        return VStack(alignment: .leading, spacing: 10 * lineHeight.gap) {
            Text("登录流程已经改好，失败时会给出明确的提示。The quick brown fox jumps over the lazy dog, 0123456789.")
                .font(Font(appearance.nativeFont))
                .lineSpacing(lineHeight.extra)
            Text("let token = try await fetch()").font(code)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
}

private struct FontPicker: View {
    let title: String
    let families: [FontFamily]
    @Binding var selection: String?

    var body: some View {
        Picker(title, selection: $selection) {
            Text("系统默认").tag(String?.none)
            Divider()
            ForEach(families) { Text($0.displayName).tag(String?.some($0.name)) }
            // Chosen on another day, removed since.
            if let selection, !families.contains(where: { $0.name == selection }) {
                Text("\(selection)（未安装）").tag(String?.some(selection))
            }
        }
    }
}
