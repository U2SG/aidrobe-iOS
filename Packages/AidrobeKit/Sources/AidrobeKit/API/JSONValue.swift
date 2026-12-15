import Foundation

/// Untyped JSON value with lossless Int64 / Double support and full Codable conformance.
public enum JSONValue: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        if let container = try? decoder.container(keyedBy: AnyKey.self) {
            var object: [String: JSONValue] = [:]
            for key in container.allKeys {
                object[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
            }
            self = .object(object)
        } else if var container = try? decoder.unkeyedContainer() {
            var array: [JSONValue] = []
            while !container.isAtEnd { array.append(try container.decode(JSONValue.self)) }
            self = .array(array)
        } else {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() { self = .null }
            else if let value = try? container.decode(Bool.self) { self = .bool(value) }
            else if let value = try? container.decode(Int64.self) { self = .int(value) }
            else if let value = try? container.decode(Double.self) {
                guard value.isFinite else {
                    throw DecodingError.dataCorruptedError(
                        in: container,
                        debugDescription: "Non-finite JSON number"
                    )
                }
                self = .number(value)
            }
            else { self = .string(try container.decode(String.self)) }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case let .bool(value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case let .int(value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case let .number(value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(codingPath: encoder.codingPath, debugDescription: "Non-finite JSON number")
                )
            }
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case let .string(value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case let .array(values):
            var container = encoder.unkeyedContainer()
            for value in values {
                try container.encode(value)
            }
        case let .object(dict):
            var container = encoder.container(keyedBy: AnyKey.self)
            for (key, value) in dict {
                try container.encode(value, forKey: AnyKey(stringValue: key))
            }
        }
    }

    public static func == (lhs: JSONValue, rhs: JSONValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case let (.bool(a), .bool(b)):
            return a == b
        case let (.int(a), .int(b)):
            return a == b
        case let (.number(a), .number(b)):
            return a == b
        case let (.int(a), .number(b)), let (.number(b), .int(a)):
            guard b.isFinite, b.rounded(.towardZero) == b else { return false }
            guard b >= Double(Int64.min), b < 9_223_372_036_854_775_808.0 else { return false }
            return Int64(b) == a
        case let (.string(a), .string(b)):
            return a == b
        case let (.array(a), .array(b)):
            return a == b
        case let (.object(a), .object(b)):
            return a == b
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null:
            hasher.combine(0 as UInt8)
        case let .bool(value):
            hasher.combine(1 as UInt8)
            hasher.combine(value)
        case let .int(value):
            hasher.combine(2 as UInt8)
            hasher.combine(value)
        case let .number(value):
            if value.isFinite, value.rounded(.towardZero) == value,
               value >= Double(Int64.min), value < 9_223_372_036_854_775_808.0 {
                hasher.combine(2 as UInt8)
                hasher.combine(Int64(value))
            } else {
                hasher.combine(3 as UInt8)
                hasher.combine(value)
            }
        case let .string(value):
            hasher.combine(4 as UInt8)
            hasher.combine(value)
        case let .array(values):
            hasher.combine(5 as UInt8)
            hasher.combine(values)
        case let .object(dict):
            hasher.combine(6 as UInt8)
            hasher.combine(dict.count)
            for key in dict.keys.sorted() {
                hasher.combine(key)
                hasher.combine(dict[key])
            }
        }
    }

    // MARK: - Accessors

    public subscript(key: String) -> JSONValue? {
        get {
            if case let .object(object) = self { return object[key] }
            return nil
        }
        set {
            guard case var .object(object) = self else { return }
            object[key] = newValue
            self = .object(object)
        }
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case let .bool(value) = self { return value }
        return nil
    }

    public var int64Value: Int64? {
        switch self {
        case let .int(value):
            return value
        case let .number(value):
            guard value.isFinite, value.rounded(.towardZero) == value,
                  value >= Double(Int64.min), value < 9_223_372_036_854_775_808.0 else { return nil }
            return Int64(value)
        default:
            return nil
        }
    }

    public var intValue: Int? {
        int64Value.flatMap(Int.init(exactly:))
    }

    public var doubleValue: Double? {
        switch self {
        case let .int(value): Double(value)
        case let .number(value): value
        default: nil
        }
    }

    public var stringValue: String? {
        if case let .string(string) = self { return string }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case let .array(array) = self { return array }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case let .object(object) = self { return object }
        return nil
    }

    // MARK: - Helpers

    public static func parse(_ data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public static func parse(_ string: String) throws -> JSONValue {
        try parse(Data(string.utf8))
    }

    public func encodedData(sortedKeys: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        if sortedKeys {
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        } else {
            encoder.outputFormatting = [.withoutEscapingSlashes]
        }
        return try encoder.encode(self)
    }

    public func encodedString(sortedKeys: Bool = false) throws -> String {
        let data = try encodedData(sortedKeys: sortedKeys)
        guard let string = String(data: data, encoding: .utf8) else {
            throw DurableError.protocolViolation("JSON encoding produced non-UTF8 bytes")
        }
        return string
    }

    /// Creates a `JSONValue` from an integral-preserving `Double` (used when converting
    /// `google.protobuf.Value` numbers, which protobuf encodes as IEEE-754 doubles).
    public static func fromProtobufNumber(_ value: Double) -> JSONValue {
        if value.isFinite, value.rounded(.towardZero) == value,
           abs(value) <= Double(DurableProtocol.maxSafeJSONInteger) {
            return .int(Int64(value))
        }
        return .number(value)
    }

    /// Validates that no string (or object key) anywhere in the value contains a NUL scalar.
    public var containsNUL: Bool {
        switch self {
        case let .string(value):
            return value.contains("\0")
        case let .array(items):
            return items.contains { $0.containsNUL }
        case let .object(dict):
            return dict.contains { $0.key.contains("\0") || $0.value.containsNUL }
        case .null, .bool, .int, .number:
            return false
        }
    }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}
