import AgentCore
import SwiftUI

/// Small glyph that tells model families apart at a glance.
struct FamilyIcon: View {
    let family: ModelFamily
    var size: CGFloat = 14

    var body: some View {
        Group {
            switch family {
            case .claude:
                Burst().stroke(Color(rgb: 0xD97757), style: StrokeStyle(lineWidth: size * 0.13, lineCap: .round))
            case .gpt:
                Image(nsImage: OpenAIMark.image(size: size)).foregroundStyle(.primary)
            case .gemini:
                Sparkle().fill(
                    LinearGradient(
                        colors: [Color(rgb: 0x4C8DF6), Color(rgb: 0x9A6BE8)],
                        startPoint: .bottomLeading, endPoint: .topTrailing
                    )
                )
            case .other:
                Image(systemName: "cube").resizable().scaledToFit().fontWeight(.medium).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension ProviderID {
    /// The family a client is best known for; used where no specific model is at hand.
    var family: ModelFamily {
        switch self {
        case .claude: .claude
        case .codex: .gpt
        case .antigravity: .gemini
        case .api: .other
        }
    }
}

/// Rays around an open centre.
private struct Burst: Shape {
    func path(in rect: CGRect) -> Path {
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        var path = Path()
        for index in 0..<8 {
            let angle = Double(index) / 8 * 2 * .pi + .pi / 8
            path.move(to: centre.moved(by: radius * 0.28, towards: angle))
            path.addLine(to: centre.moved(by: radius * 0.92, towards: angle))
        }
        return path
    }
}

/// OpenAI's own mark, as distributed by Simple Icons 13.0.0 (CC0; the mark is OpenAI's trademark).
private enum OpenAIMark {
    private static var images: [CGFloat: NSImage] = [:]

    /// A template image. Made for the exact size, so that the vector is never scaled as a bitmap.
    static func image(size: CGFloat) -> NSImage {
        if let image = images[size] { return image }
        let svg = "<svg viewBox=\"0 0 24 24\" xmlns=\"http://www.w3.org/2000/svg\"><path d=\"\(path)\"/></svg>"
        let image = NSImage(data: Data(svg.utf8)) ?? NSImage()
        image.size = NSSize(width: size, height: size)
        image.isTemplate = true
        images[size] = image
        return image
    }

    private static let path = """
        M22.2819 9.8211a5.9847 5.9847 0 0 0-.5157-4.9108 6.0462 6.0462 0 0 0-6.5098-2.9 \
        A6.0651 6.0651 0 0 0 4.9807 4.1818 \
        a5.9847 5.9847 0 0 0-3.9977 2.9 6.0462 6.0462 0 0 0 .7427 7.0966 5.98 5.98 0 0 0 .511 4.9107 6.051 6.051 0 0 0 6.5146 2.9001 \
        A5.9847 5.9847 0 0 0 13.2599 24 \
        a6.0557 6.0557 0 0 0 5.7718-4.2058 5.9894 5.9894 0 0 0 3.9977-2.9001 6.0557 6.0557 0 0 0-.7475-7.0729 \
        zm-9.022 12.6081a4.4755 4.4755 0 0 1-2.8764-1.0408l.1419-.0804 4.7783-2.7582 \
        a.7948.7948 0 0 0 .3927-.6813v-6.7369l2.02 1.1686a.071.071 0 0 1 .038.052v5.5826 \
        a4.504 4.504 0 0 1-4.4945 4.4944zm-9.6607-4.1254a4.4708 4.4708 0 0 1-.5346-3.0137 \
        l.142.0852 4.783 2.7582a.7712.7712 0 0 0 .7806 0l5.8428-3.3685v2.3324a.0804.0804 0 0 1-.0332.0615 \
        L9.74 19.9502a4.4992 4.4992 0 0 1-6.1408-1.6464zM2.3408 7.8956a4.485 4.485 0 0 1 2.3655-1.9728V11.6 \
        a.7664.7664 0 0 0 .3879.6765l5.8144 3.3543-2.0201 1.1685a.0757.0757 0 0 1-.071 0l-4.8303-2.7865 \
        A4.504 4.504 0 0 1 2.3408 7.872zm16.5963 3.8558L13.1038 8.364 15.1192 7.2a.0757.0757 0 0 1 .071 0 \
        l4.8303 2.7913a4.4944 4.4944 0 0 1-.6765 8.1042v-5.6772a.79.79 0 0 0-.407-.667zm2.0107-3.0231 \
        l-.142-.0852-4.7735-2.7818a.7759.7759 0 0 0-.7854 0L9.409 9.2297V6.8974a.0662.0662 0 0 1 .0284-.0615 \
        l4.8303-2.7866a4.4992 4.4992 0 0 1 6.6802 4.66zM8.3065 12.863l-2.02-1.1638 \
        a.0804.0804 0 0 1-.038-.0567V6.0742a4.4992 4.4992 0 0 1 7.3757-3.4537l-.142.0805L8.704 5.459 \
        a.7948.7948 0 0 0-.3927.6813zm1.0976-2.3654l2.602-1.4998 2.6069 1.4998v2.9994 \
        l-2.5974 1.4997-2.6067-1.4997Z
        """
}

/// A four-pointed star with concave sides.
private struct Sparkle: Shape {
    func path(in rect: CGRect) -> Path {
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let tips = [
            CGPoint(x: centre.x, y: centre.y - radius), CGPoint(x: centre.x + radius, y: centre.y),
            CGPoint(x: centre.x, y: centre.y + radius), CGPoint(x: centre.x - radius, y: centre.y),
        ]
        var path = Path()
        path.move(to: tips[0])
        for index in 1...4 { path.addQuadCurve(to: tips[index % 4], control: centre) }
        path.closeSubpath()
        return path
    }
}

extension CGPoint {
    nonisolated fileprivate func moved(by distance: CGFloat, towards angle: Double) -> CGPoint {
        CGPoint(x: x + cos(angle) * distance, y: y + sin(angle) * distance)
    }
}
