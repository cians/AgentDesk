import Foundation

/// How much agents may do in other sessions while the user is not looking.
public struct SessionToolLimits: Codable, Sendable, Hashable {
    public static let range = 1...9_999

    public static func clamp(_ limit: Int) -> Int { min(max(limit, range.lowerBound), range.upperBound) }

    /// How often a watching session is woken before the watch ends.
    public var wakeUps = 20
    /// Actions in other sessions between two messages of the user.
    public var actions = 20
    /// Whether deciding on requests of other sessions, and being woken for it, counts as well.
    public var countsApprovals = true

    public init() {}

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func limit(_ key: CodingKeys) -> Int {
            (try? values.decodeIfPresent(Int.self, forKey: key)).flatMap { Self.range.contains($0) ? $0 : nil } ?? 20
        }
        wakeUps = limit(.wakeUps)
        actions = limit(.actions)
        countsApprovals = (try? values.decodeIfPresent(Bool.self, forKey: .countsApprovals)) ?? true
    }
}
