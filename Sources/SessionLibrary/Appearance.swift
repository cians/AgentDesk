import Foundation

/// Typography of conversations and documents.
public struct Appearance: Codable, Sendable, Hashable {
    public enum Spacing: String, Codable, Sendable, Hashable, CaseIterable {
        case compact, standard, relaxed
    }

    public static let textSizes = 11.0...20.0

    /// Family names; `nil` uses the system's fonts.
    public var textFont: String?
    public var codeFont: String?
    public var textSize = 14.0
    public var spacing = Spacing.standard

    public init() {}

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        textFont = try? values.decodeIfPresent(String.self, forKey: .textFont)
        codeFont = try? values.decodeIfPresent(String.self, forKey: .codeFont)
        let size = (try? values.decodeIfPresent(Double.self, forKey: .textSize)) ?? 14
        textSize = min(max(size, Self.textSizes.lowerBound), Self.textSizes.upperBound)
        spacing = (try? values.decodeIfPresent(Spacing.self, forKey: .spacing)) ?? .standard
    }
}
