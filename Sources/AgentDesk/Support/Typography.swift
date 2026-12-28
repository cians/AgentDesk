import AppKit
import SessionLibrary
import TranscriptUI

extension TranscriptStyle {
    init(_ appearance: Appearance) {
        let (lineHeight, gap) = switch appearance.spacing {
        case .compact: (1.4, 0.55)
        case .standard: (1.5, 0.75)
        case .relaxed: (1.65, 1.0)
        }
        self.init(
            textFont: appearance.textFont, codeFont: appearance.codeFont, textSize: appearance.textSize,
            lineHeight: lineHeight, gap: gap
        )
    }
}

extension Appearance {
    /// Body text in native views.
    var nativeFont: NSFont {
        textFont.flatMap { NSFontManager.shared.font(withFamily: $0, traits: [], weight: 5, size: textSize) }
            ?? .systemFont(ofSize: textSize)
    }
}

extension Appearance.Spacing {
    var displayName: String {
        switch self {
        case .compact: "紧凑"
        case .standard: "标准"
        case .relaxed: "宽松"
        }
    }
}

/// An installed font family.
struct FontFamily: Identifiable, Hashable {
    let name: String
    let displayName: String
    var id: String { name }

    static let all = families(NSFontManager.shared.availableFontFamilies)

    static let monospaced: [FontFamily] = {
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        return families(Array(Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName })))
    }()

    private static func families(_ names: [String]) -> [FontFamily] {
        names.filter { !$0.hasPrefix(".") }
            .map { FontFamily(name: $0, displayName: NSFontManager.shared.localizedName(forFamily: $0, face: nil)) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}

/// The web page's line height in terms of native text, for the preview in the settings.
enum TranscriptStyleMetrics {
    static func lineSpacing(for appearance: Appearance) -> (extra: CGFloat, gap: CGFloat) {
        let style = TranscriptStyle(appearance)
        let font = appearance.nativeFont
        let natural = font.ascender - font.descender + font.leading
        return (max(0, appearance.textSize * style.lineHeight - natural), style.gap)
    }
}
