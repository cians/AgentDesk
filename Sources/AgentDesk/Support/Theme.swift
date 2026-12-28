import SwiftUI

enum Theme {
    /// Width of the conversation column; the web transcript uses the same value.
    static let contentWidth: CGFloat = 760

    /// Must match the transcript's assumptions about its backdrop.
    static let background = dynamic(light: 0xFFFFFF, dark: 0x1C1C1E)
    static let composer = dynamic(light: 0xFFFFFF, dark: 0x262628)
    /// Height of a row's content; the list adds `sidebarRowPadding` above and below.
    static let sidebarRowHeight: CGFloat = 21
    static let sidebarRowPadding: CGFloat = 4
    static let sidebarFont = Font.system(size: 13.5)
    static let sidebarCaption = Font.system(size: 12)
    static let sidebarHeader = Font.system(size: 12, weight: .semibold)

    static let hairline = Color.primary.opacity(0.1)
    static let subtleFill = Color.primary.opacity(0.06)
    static let hoverFill = Color.primary.opacity(0.045)

    private static func dynamic(light: Int, dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(rgb: isDark ? dark : light)
        })
    }
}

extension NSColor {
    convenience init(rgb: Int) {
        self.init(
            srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255,
            green: CGFloat(rgb >> 8 & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension Color {
    init(rgb: Int) { self.init(nsColor: NSColor(rgb: rgb)) }
}

/// Borderless button with a rounded hover background, used throughout the composer and sidebar.
struct QuietButtonStyle: ButtonStyle {
    var padding = EdgeInsets(top: 4, leading: 7, bottom: 4, trailing: 7)
    var isActive = false

    func makeBody(configuration: Configuration) -> some View {
        QuietButton(configuration: configuration, padding: padding, isActive: isActive)
    }

    private struct QuietButton: View {
        let configuration: Configuration
        let padding: EdgeInsets
        let isActive: Bool
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .padding(padding)
                .contentShape(.rect(cornerRadius: 7))
                .background(fill, in: .rect(cornerRadius: 7))
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { isHovering = $0 }
        }

        private var fill: Color {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return .primary.opacity(0.12) }
            return isHovering || isActive ? .primary.opacity(0.07) : .clear
        }
    }
}

extension ButtonStyle where Self == QuietButtonStyle {
    static var quiet: QuietButtonStyle { QuietButtonStyle() }
    static var quietIcon: QuietButtonStyle {
        QuietButtonStyle(padding: EdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 5))
    }
}
