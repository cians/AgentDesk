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
                HexagonRing().stroke(.primary, style: StrokeStyle(lineWidth: size * 0.1, lineJoin: .round))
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

/// A hexagon with three spokes.
private struct HexagonRing: Shape {
    func path(in rect: CGRect) -> Path {
        let centre = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2 * 0.94
        let corners = (0..<6).map { index in
            centre.moved(by: radius, towards: Double(index) / 6 * 2 * .pi - .pi / 2)
        }
        var path = Path()
        path.addLines(corners)
        path.closeSubpath()
        for index in stride(from: 0, to: 6, by: 2) {
            path.move(to: corners[index])
            path.addLine(to: centre)
        }
        return path
    }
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
