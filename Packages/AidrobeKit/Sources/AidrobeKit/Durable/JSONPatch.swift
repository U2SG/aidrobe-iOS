import Foundation

/// RFC 6901 JSON Pointer with prototype-pollution and strict index guards.
public struct JSONPointer: Sendable, Equatable, Hashable {
    public let tokens: [String]

    private static let forbiddenSegments: Set<String> = ["__proto__", "constructor", "prototype"]

    public init(tokens: [String]) throws {
        for token in tokens {
            if Self.forbiddenSegments.contains(token) {
                throw DurableError.patchRejected("forbidden pointer segment: \(token)")
            }
        }
        self.tokens = tokens
    }

    public init(_ raw: String) throws {
        if raw.isEmpty {
            self.tokens = []
            return
        }
        guard raw.hasPrefix("/") else {
            throw DurableError.patchRejected("JSON Pointer must start with '/'")
        }
        let segments = raw.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        var parsed: [String] = []
        parsed.reserveCapacity(segments.count)
        for segment in segments {
            let unescaped = try Self.unescape(String(segment))
            if Self.forbiddenSegments.contains(unescaped) {
                throw DurableError.patchRejected("forbidden pointer segment: \(unescaped)")
            }
            parsed.append(unescaped)
        }
        self.tokens = parsed
    }

    public var rawValue: String {
        if tokens.isEmpty { return "" }
        return "/" + tokens.map(Self.escape).joined(separator: "/")
    }

    public func isProperPrefix(of other: JSONPointer) -> Bool {
        tokens.count < other.tokens.count && Array(other.tokens.prefix(tokens.count)) == tokens
    }

    /// Reads the value addressed by this pointer inside `document`, or returns `nil` if absent.
    public func resolve(in document: JSONValue) -> JSONValue? {
        var current = document
        for token in tokens {
            switch current {
            case let .object(dict):
                guard let next = dict[token] else { return nil }
                current = next
            case let .array(items):
                guard let index = Self.parseArrayIndex(token), index < items.count else { return nil }
                current = items[index]
            default:
                return nil
            }
        }
        return current
    }

    static func parseArrayIndex(_ token: String) -> Int? {
        guard !token.isEmpty else { return nil }
        if token == "0" { return 0 }
        guard let first = token.first, first >= "1" && first <= "9",
              token.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            return nil
        }
        return Int(token)
    }

    private static func escape(_ token: String) -> String {
        token
            .replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
    }

    private static func unescape(_ segment: String) throws -> String {
        var result = ""
        result.reserveCapacity(segment.count)
        var index = segment.startIndex
        while index < segment.endIndex {
            let ch = segment[index]
            if ch == "~" {
                let next = segment.index(after: index)
                guard next < segment.endIndex else {
                    throw DurableError.patchRejected("dangling '~' in JSON Pointer")
                }
                switch segment[next] {
                case "0": result.append("~")
                case "1": result.append("/")
                default:
                    throw DurableError.patchRejected("invalid escape sequence in JSON Pointer")
                }
                index = segment.index(after: next)
            } else {
                result.append(ch)
                index = segment.index(after: index)
            }
        }
        return result
    }
}

/// RFC 6902 JSON Patch operation.
public struct JSONPatchOperation: Sendable, Equatable {
    public enum Op: String, Sendable, Equatable, Codable {
        case add, remove, replace, move, copy, test
    }

    public let op: Op
    public let path: JSONPointer
    public let from: JSONPointer?
    public let value: JSONValue?

    public init(op: Op, path: JSONPointer, from: JSONPointer? = nil, value: JSONValue? = nil) {
        self.op = op
        self.path = path
        self.from = from
        self.value = value
    }

    /// Parses a single RFC 6902 operation from a JSON object.
    /// When `strictMembers` is true, rejects unexpected extra keys (matching Durable public deltas).
    public init(json: JSONValue, strictMembers: Bool = false) throws {
        guard case let .object(dict) = json else {
            throw DurableError.patchRejected("patch operation must be an object")
        }
        guard let opRaw = dict["op"]?.stringValue, let op = Op(rawValue: opRaw) else {
            throw DurableError.patchRejected("unknown or missing patch op")
        }
        guard let pathRaw = dict["path"]?.stringValue else {
            throw DurableError.patchRejected("missing patch path")
        }
        let path = try JSONPointer(pathRaw)

        let expectedKeys: Set<String>
        var fromPointer: JSONPointer?
        var valuePayload: JSONValue?

        switch op {
        case .add, .replace, .test:
            guard let val = dict["value"] else {
                throw DurableError.patchRejected("\(op.rawValue) requires value")
            }
            valuePayload = val
            expectedKeys = ["op", "path", "value"]
        case .move, .copy:
            guard let fromRaw = dict["from"]?.stringValue else {
                throw DurableError.patchRejected("\(op.rawValue) requires from")
            }
            fromPointer = try JSONPointer(fromRaw)
            expectedKeys = ["op", "path", "from"]
        case .remove:
            expectedKeys = ["op", "path"]
        }

        if strictMembers, Set(dict.keys) != expectedKeys {
            throw DurableError.patchRejected("unexpected member in patch operation")
        }

        self.init(op: op, path: path, from: fromPointer, value: valuePayload)
    }
}

/// Applies RFC 6902 JSON Patch arrays atomically to a copy of a `JSONValue`.
public enum JSONPatch {
    public static let maxOperations = 64

    /// Parses an array of RFC 6902 operations.
    public static func parse(_ value: JSONValue, strictMembers: Bool = false, maxCount: Int? = nil) throws -> [JSONPatchOperation] {
        guard case let .array(items) = value else {
            throw DurableError.patchRejected("patch must be a JSON array")
        }
        if let maxCount, items.count > maxCount {
            throw DurableError.patchRejected("patch exceeds maximum operation count (\(maxCount))")
        }
        return try items.map { try JSONPatchOperation(json: $0, strictMembers: strictMembers) }
    }

    /// Applies `operations` atomically onto a copy of `document`.
    /// Optional `validateStep` runs after each intermediate operation (`isFinal` = true on last op).
    public static func apply(
        _ operations: [JSONPatchOperation],
        to document: JSONValue,
        validateStep: ((JSONValue, _ isFinal: Bool) throws -> Void)? = nil
    ) throws -> JSONValue {
        var working = document
        for (index, operation) in operations.enumerated() {
            working = try applySingle(operation, to: working)
            if let validateStep {
                try validateStep(working, index == operations.count - 1)
            }
        }
        return working
    }

    public static func applySingle(_ operation: JSONPatchOperation, to document: JSONValue) throws -> JSONValue {
        switch operation.op {
        case .add:
            guard let value = operation.value else {
                throw DurableError.patchRejected("add missing value")
            }
            return try setValue(value, at: operation.path.tokens, in: document, mode: .add)

        case .replace:
            guard let value = operation.value else {
                throw DurableError.patchRejected("replace missing value")
            }
            return try setValue(value, at: operation.path.tokens, in: document, mode: .replace)

        case .remove:
            return try removeValue(at: operation.path.tokens, in: document).document

        case .move:
            guard let from = operation.from else {
                throw DurableError.patchRejected("move missing from")
            }
            if from.isProperPrefix(of: operation.path) {
                throw DurableError.patchRejected("move 'from' cannot be a proper prefix of 'path'")
            }
            if from == operation.path {
                guard from.resolve(in: document) != nil else {
                    throw DurableError.patchRejected("move source does not exist")
                }
                return document
            }
            let removed = try removeValue(at: from.tokens, in: document)
            return try setValue(removed.removed, at: operation.path.tokens, in: removed.document, mode: .add)

        case .copy:
            guard let from = operation.from else {
                throw DurableError.patchRejected("copy missing from")
            }
            guard let copied = from.resolve(in: document) else {
                throw DurableError.patchRejected("copy source does not exist")
            }
            return try setValue(copied, at: operation.path.tokens, in: document, mode: .add)

        case .test:
            guard let expected = operation.value else {
                throw DurableError.patchRejected("test missing value")
            }
            guard let actual = operation.path.resolve(in: document), actual == expected else {
                throw DurableError.patchRejected("test operation failed at \(operation.path.rawValue)")
            }
            return document
        }
    }

    private enum WriteMode { case add, replace }

    private static func setValue(
        _ value: JSONValue,
        at tokens: [String],
        in document: JSONValue,
        mode: WriteMode
    ) throws -> JSONValue {
        guard let head = tokens.first else {
            return value
        }
        let tail = Array(tokens.dropFirst())

        switch document {
        case var .object(dict):
            if tail.isEmpty {
                if mode == .replace, dict[head] == nil {
                    throw DurableError.patchRejected("replace target does not exist: \(head)")
                }
                dict[head] = value
                return .object(dict)
            } else {
                guard let child = dict[head] else {
                    throw DurableError.patchRejected("missing parent object key: \(head)")
                }
                dict[head] = try setValue(value, at: tail, in: child, mode: mode)
                return .object(dict)
            }

        case var .array(items):
            if tail.isEmpty {
                if mode == .add {
                    if head == "-" {
                        items.append(value)
                        return .array(items)
                    }
                    guard let index = JSONPointer.parseArrayIndex(head), index <= items.count else {
                        throw DurableError.patchRejected("array index out of bounds for add: \(head)")
                    }
                    items.insert(value, at: index)
                    return .array(items)
                } else {
                    guard let index = JSONPointer.parseArrayIndex(head), index < items.count else {
                        throw DurableError.patchRejected("array index out of bounds for replace: \(head)")
                    }
                    items[index] = value
                    return .array(items)
                }
            } else {
                guard let index = JSONPointer.parseArrayIndex(head), index < items.count else {
                    throw DurableError.patchRejected("missing parent array index: \(head)")
                }
                items[index] = try setValue(value, at: tail, in: items[index], mode: mode)
                return .array(items)
            }

        default:
            throw DurableError.patchRejected("cannot traverse primitive at segment: \(head)")
        }
    }

    private static func removeValue(
        at tokens: [String],
        in document: JSONValue
    ) throws -> (document: JSONValue, removed: JSONValue) {
        guard let head = tokens.first else {
            throw DurableError.patchRejected("cannot remove root document")
        }
        let tail = Array(tokens.dropFirst())

        switch document {
        case var .object(dict):
            if tail.isEmpty {
                guard let removed = dict.removeValue(forKey: head) else {
                    throw DurableError.patchRejected("remove target does not exist: \(head)")
                }
                return (.object(dict), removed)
            } else {
                guard let child = dict[head] else {
                    throw DurableError.patchRejected("missing parent object key: \(head)")
                }
                let updated = try removeValue(at: tail, in: child)
                dict[head] = updated.document
                return (.object(dict), updated.removed)
            }

        case var .array(items):
            guard let index = JSONPointer.parseArrayIndex(head), index < items.count else {
                throw DurableError.patchRejected("array index out of bounds for remove: \(head)")
            }
            if tail.isEmpty {
                let removed = items.remove(at: index)
                return (.array(items), removed)
            } else {
                let updated = try removeValue(at: tail, in: items[index])
                items[index] = updated.document
                return (.array(items), updated.removed)
            }

        default:
            throw DurableError.patchRejected("cannot remove from primitive at segment: \(head)")
        }
    }
}
