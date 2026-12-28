/// Typography of the web pages. The defaults match the style sheet.
public struct TranscriptStyle: Encodable, Sendable, Hashable {
    /// Family names; `nil` uses the system's fonts.
    public var textFont: String?
    public var codeFont: String?
    /// Size of body text in points; everything else scales with it.
    public var textSize: Double
    public var lineHeight: Double
    /// Scales the space between paragraphs, rows and cards.
    public var gap: Double

    public init(
        textFont: String? = nil, codeFont: String? = nil, textSize: Double = 14, lineHeight: Double = 1.5,
        gap: Double = 0.75
    ) {
        self.textFont = textFont
        self.codeFont = codeFont
        self.textSize = textSize
        self.lineHeight = lineHeight
        self.gap = gap
    }
}
