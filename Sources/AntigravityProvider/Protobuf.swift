import Foundation

/// Just enough of the protobuf wire format to pick single fields out of `raw_summary`, whose schema
/// is not published.
enum Protobuf {
    enum Value {
        case number(UInt64)
        case bytes(Data)

        var number: UInt64? { if case .number(let value) = self { value } else { nil } }
        var string: String? { if case .bytes(let data) = self { String(data: data, encoding: .utf8) } else { nil } }
    }

    /// The first field at `path`, descending through embedded messages. `nil` when the message has
    /// no such field or is not what we expect.
    static func field(_ path: [Int], in message: Data) -> Value? {
        var value = Value.bytes(message)
        for number in path {
            guard case .bytes(let data) = value, let found = first(number, in: [UInt8](data)) else { return nil }
            value = found
        }
        return value
    }

    private static func first(_ number: Int, in bytes: [UInt8]) -> Value? {
        var index = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard index < bytes.count else { return nil }
                let byte = bytes[index]
                index += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return result }
            }
            return nil
        }
        while index < bytes.count {
            guard let key = varint() else { return nil }
            let value: Value
            switch key & 7 {
            case 0:
                guard let number = varint() else { return nil }
                value = .number(number)
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - index) else { return nil }
                value = .bytes(Data(bytes[index..<index + Int(length)]))
                index += Int(length)
            case 1, 5:
                let length = key & 7 == 1 ? 8 : 4
                guard length <= bytes.count - index else { return nil }
                value = .bytes(Data(bytes[index..<index + length]))
                index += length
            default:
                return nil
            }
            if key >> 3 == UInt64(number) { return value }
        }
        return nil
    }
}
