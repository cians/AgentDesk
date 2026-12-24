import Foundation

/// A lightweight, read-mostly view over a `JSONSerialization` tree.
///
/// The three clients speak loosely-versioned JSON dialects, so provider code navigates
/// messages dynamically instead of decoding them into rigid `Codable` types. Missing keys
/// yield `JSON.null`, which keeps lookups such as `message["content"][0]["text"].string` total.
public struct JSON: @unchecked Sendable {
    // Safe to share: trees come from JSONSerialization without mutable options, or from literals.
    public let raw: Any

    public static let null = JSON(raw: NSNull())

    public init(raw: Any) {
        self.raw = raw
    }

    public init(_ value: some JSONConvertible) {
        self = value.json
    }

    public init(parsing data: Data) throws {
        raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    public init(parsing string: String) throws {
        try self.init(parsing: Data(string.utf8))
    }

    // MARK: Reading

    public subscript(key: String) -> JSON {
        // NSDictionary avoids re-validating every key on each access.
        guard let value = (raw as? NSDictionary)?[key] else { return .null }
        return JSON(raw: value)
    }

    public subscript(index: Int) -> JSON {
        guard let array = raw as? NSArray, index >= 0, index < array.count else { return .null }
        return JSON(raw: array[index])
    }

    public var isNull: Bool { raw is NSNull }

    public var string: String? { raw as? String }

    public var bool: Bool? {
        guard let number = raw as? NSNumber, number.isBoolean else { return nil }
        return number.boolValue
    }

    public var int: Int? {
        guard let number = raw as? NSNumber, !number.isBoolean else { return nil }
        return number.intValue
    }

    public var double: Double? {
        guard let number = raw as? NSNumber, !number.isBoolean else { return nil }
        return number.doubleValue
    }

    public var array: [JSON]? {
        (raw as? [Any])?.map(JSON.init(raw:))
    }

    public var object: [String: JSON]? {
        (raw as? [String: Any])?.mapValues(JSON.init(raw:))
    }

    /// The value rendered as display text: strings verbatim, everything else as pretty JSON.
    public var displayText: String {
        if let string { return string }
        return isNull ? "" : prettyText
    }

    // MARK: Writing

    public func data(pretty: Bool = false) -> Data {
        var options: JSONSerialization.WritingOptions = [.fragmentsAllowed, .withoutEscapingSlashes]
        if pretty { options.formUnion([.prettyPrinted, .sortedKeys]) }
        return (try? JSONSerialization.data(withJSONObject: raw, options: options)) ?? Data("null".utf8)
    }

    public var text: String { String(decoding: data(), as: UTF8.self) }

    public var prettyText: String { String(decoding: data(pretty: true), as: UTF8.self) }

    /// Returns a copy with `key` set. A `nil` value removes the key.
    public func setting(_ key: String, to value: (any JSONConvertible)?) -> JSON {
        var object = raw as? [String: Any] ?? [:]
        object[key] = value?.json.raw
        return JSON(raw: object)
    }
}

extension NSNumber {
    fileprivate var isBoolean: Bool { CFGetTypeID(self) == CFBooleanGetTypeID() }
}

extension JSON: Hashable {
    public static func == (lhs: JSON, rhs: JSON) -> Bool {
        (lhs.raw as AnyObject).isEqual(rhs.raw as AnyObject)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine((raw as AnyObject).hash)
    }
}

extension JSON: CustomStringConvertible {
    public var description: String { text }
}

// MARK: - Building

/// Anything that can appear as a value in a `JSON` literal.
public protocol JSONConvertible {
    var json: JSON { get }
}

extension JSON: JSONConvertible { public var json: JSON { self } }
extension String: JSONConvertible { public var json: JSON { JSON(raw: self) } }
extension Int: JSONConvertible { public var json: JSON { JSON(raw: self) } }
extension Double: JSONConvertible { public var json: JSON { JSON(raw: self) } }
extension Bool: JSONConvertible { public var json: JSON { JSON(raw: self) } }

extension Array: JSONConvertible where Element: JSONConvertible {
    public var json: JSON { JSON(raw: map(\.json.raw)) }
}

extension Dictionary: JSONConvertible where Key == String, Value: JSONConvertible {
    public var json: JSON { JSON(raw: mapValues(\.json.raw)) }
}

extension JSON: ExpressibleByDictionaryLiteral {
    /// `nil` values are omitted, so optional settings can be written inline.
    /// Use `JSON.null` for an explicit null.
    public init(dictionaryLiteral elements: (String, (any JSONConvertible)?)...) {
        var object: [String: Any] = [:]
        for (key, value) in elements {
            if let value { object[key] = value.json.raw }
        }
        raw = object
    }
}

extension JSON: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: any JSONConvertible...) {
        raw = elements.map(\.json.raw)
    }
}

extension JSON: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { raw = value }
}

extension JSON: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { raw = value }
}

extension JSON: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { raw = value }
}

extension JSON: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { raw = value }
}
