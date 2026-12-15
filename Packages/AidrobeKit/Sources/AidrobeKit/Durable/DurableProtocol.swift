import Foundation

/// Pinned protocol constants for AG-UI 1.0 + Aidrobe Durable Agent OS v2.1.
public enum DurableProtocol {
    public static let productCode = "aidrobe"
    public static let protocolVersion = "1.0"
    public static let deliveryProfile = "durable/1"
    public static let envelopeVersion: UInt32 = 1
    public static let projectionVersion: Int64 = 1
    public static let pinnedSchemaDigest = "4b5c93226838a0e72d88e6c5df20633c686c49fcb75d9be2815c6cbf9e48e71a"

    public static let sseMediaType = "text/event-stream"
    public static let standardProtoMediaType = "application/vnd.ag-ui.event+proto"
    public static let durableProtoMediaType = "application/vnd.durable-ag-ui.event+proto"

    /// Maximum accepted length-prefixed binary frame size (16 MiB).
    public static let maxFrameSize = 16 * 1024 * 1024
    /// Maximum safe JSON integer (2^53 - 1), matching ETag / revision / occurred_at bounds.
    public static let maxSafeJSONInteger: Int64 = 9_007_199_254_740_991
    /// Maximum UTF-8 byte length for opaque domain identifiers.
    public static let maxIdentifierUTF8Bytes = 512
    /// Maximum length for printable ASCII `Idempotency-Key` headers.
    public static let maxIdempotencyKeyLength = 160
}

// MARK: - Opaque Identifiers & Path Encoding

public enum DurableIdentifier {
    /// Validates an opaque Thread/Run/Interrupt identifier (1..512 UTF-8 bytes, no NUL).
    @discardableResult
    public static func validate(_ value: String) throws -> String {
        guard !value.isEmpty,
              !value.contains("\0"),
              value.utf8.count <= DurableProtocol.maxIdentifierUTF8Bytes else {
            throw DurableError.invalidRequest("identifier must be 1..512 non-NUL UTF-8 bytes")
        }
        return value
    }

    /// Encodes an opaque identifier for a URL path segment.
    /// Matches `[A-Za-z0-9_-][A-Za-z0-9._-]*` directly; all others become `~` + base64url(utf8, no padding).
    public static func encodePathSegment(_ value: String) throws -> String {
        try validate(value)
        if isPlainPathSegment(value) {
            return value
        }
        let base64 = Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "~" + base64
    }

    /// Decodes a path segment encoded by `encodePathSegment(_:)`.
    public static func decodePathSegment(_ segment: String) throws -> String {
        if segment.hasPrefix("~") {
            let body = String(segment.dropFirst())
            var base64 = body
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            let pad = (4 - (base64.count % 4)) % 4
            if pad > 0 { base64 += String(repeating: "=", count: pad) }
            guard let data = Data(base64Encoded: base64),
                  let decoded = String(data: data, encoding: .utf8),
                  (try? encodePathSegment(decoded)) == segment else {
                throw DurableError.invalidRequest("invalid opaque path identifier encoding")
            }
            return try validate(decoded)
        }
        return try validate(segment)
    }

    /// Validates `Idempotency-Key` (1..160 printable ASCII chars, non-blank).
    @discardableResult
    public static func validateIdempotencyKey(_ key: String) throws -> String {
        guard !key.isEmpty,
              key.count <= DurableProtocol.maxIdempotencyKeyLength,
              !key.trimmingCharacters(in: .whitespaces).isEmpty,
              key.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else {
            throw DurableError.invalidRequest("Idempotency-Key must be 1..160 printable ASCII characters")
        }
        return key
    }

    private static func isPlainPathSegment(_ value: String) -> Bool {
        guard let first = value.unicodeScalars.first, isInitialPlain(first) else { return false }
        return value.unicodeScalars.dropFirst().allSatisfy(isSubsequentPlain)
    }

    private static func isInitialPlain(_ s: UnicodeScalar) -> Bool {
        (s >= "A" && s <= "Z") || (s >= "a" && s <= "z") || (s >= "0" && s <= "9") || s == "_" || s == "-"
    }

    private static func isSubsequentPlain(_ s: UnicodeScalar) -> Bool {
        isInitialPlain(s) || s == "."
    }
}

// MARK: - 64-bit Decimal Cursor

public enum DurableCursor {
    /// Parses a canonical nonnegative PostgreSQL BIGINT decimal string (`0` or `[1-9][0-9]{0,18}`).
    public static func parse(_ raw: String, allowZero: Bool = true) throws -> Int64 {
        guard !raw.isEmpty, raw.count <= 19 else {
            throw DurableError.protocolViolation("invalid cursor: \(raw)")
        }
        if raw == "0" {
            guard allowZero else {
                throw DurableError.protocolViolation("cursor must be positive")
            }
            return 0
        }
        guard let first = raw.first, first >= "1" && first <= "9",
              raw.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int64(raw), value >= 0 else {
            throw DurableError.protocolViolation("invalid cursor: \(raw)")
        }
        return value
    }

    public static func format(_ value: Int64) -> String {
        String(value)
    }
}

// MARK: - Domain Precondition & ETag

public struct DomainPrecondition: Codable, Sendable, Equatable, Hashable {
    public let aggregateType: String
    public let aggregateId: String
    public let expectedRevision: Int64

    public init(aggregateType: String = "ask_conversation", aggregateId: String, expectedRevision: Int64) throws {
        try DurableIdentifier.validate(aggregateType)
        try DurableIdentifier.validate(aggregateId)
        guard expectedRevision >= 0, expectedRevision <= DurableProtocol.maxSafeJSONInteger else {
            throw DurableError.invalidRequest("revision out of safe JSON integer range")
        }
        self.aggregateType = aggregateType
        self.aggregateId = aggregateId
        self.expectedRevision = expectedRevision
    }

    enum CodingKeys: String, CodingKey {
        case aggregateType = "aggregate_type"
        case aggregateId = "aggregate_id"
        case expectedRevision = "expected_revision"
    }

    public var etagHeaderValue: String {
        "\"\(expectedRevision)\""
    }
}

public enum DurableETag {
    /// Formats a canonical strong ETag (`"0"`, `"12"`, ...).
    public static func format(revision: Int64) throws -> String {
        guard revision >= 0, revision <= DurableProtocol.maxSafeJSONInteger else {
            throw DurableError.invalidRequest("ETag revision out of safe JSON integer range")
        }
        return "\"\(revision)\""
    }

    /// Parses a canonical strong ETag (`"0"` or `"[1-9][0-9]{0,15}"`).
    public static func parse(_ header: String) throws -> Int64 {
        guard header.count >= 3, header.hasPrefix("\""), header.hasSuffix("\"") else {
            throw DurableError.invalidRequest("malformed If-Match ETag")
        }
        let inner = String(header.dropFirst().dropLast())
        if inner == "0" { return 0 }
        guard let first = inner.first, first >= "1" && first <= "9",
              inner.count <= 16,
              inner.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let value = Int64(inner),
              value <= DurableProtocol.maxSafeJSONInteger else {
            throw DurableError.invalidRequest("malformed If-Match revision")
        }
        return value
    }
}

// MARK: - Structured Errors

/// Platform refusal payload returned as bare `{code, message, data}` (or numeric code / null data from edge).
public struct DurableHTTPFailure: Sendable, Equatable {
    public let status: Int
    public let code: String?
    public let numericCode: Int?
    public let message: String
    public let data: [String: JSONValue]

    public init(
        status: Int,
        code: String? = nil,
        numericCode: Int? = nil,
        message: String = "",
        data: [String: JSONValue] = [:]
    ) {
        self.status = status
        self.code = code
        self.numericCode = numericCode
        self.message = message
        self.data = data
    }

    public var snapshotURLPath: String? {
        data["snapshot_url"]?.stringValue
    }

    public static func parse(status: Int, body: Data) -> DurableHTTPFailure {
        guard let json = try? JSONValue.parse(body), case let .object(dict) = json else {
            return DurableHTTPFailure(status: status)
        }
        let stringCode = dict["code"]?.stringValue
        let intCode = dict["code"]?.intValue
        let message = dict["message"]?.stringValue ?? dict["detail"]?.stringValue ?? ""
        let payload = dict["data"]?.objectValue ?? [:]
        return DurableHTTPFailure(
            status: status,
            code: stringCode,
            numericCode: intCode,
            message: message,
            data: payload
        )
    }
}

/// Complete typed failure surface for Durable Agent OS v2.1 client operations.
public enum DurableError: Error, Sendable, Equatable {
    case invalidRequest(String)
    case unauthorized(deactivated: Bool)
    case notFound(DurableHTTPFailure)
    case unsupportedProfileOrBinding(DurableHTTPFailure)
    case conflict(DurableHTTPFailure)
    /// HTTP 410: stale cursor or thread_generation mismatch; install snapshot from `snapshotURLPath`.
    case cursorExpired(snapshotURLPath: String?, failure: DurableHTTPFailure)
    /// HTTP 412: stale If-Match or missing conversation binding.
    case preconditionMismatch(DurableHTTPFailure)
    /// HTTP 413: payload exceeds 256 KiB.
    case payloadTooLarge(DurableHTTPFailure)
    /// HTTP 421: route request to home region.
    case misdirectedRegion(DurableHTTPFailure)
    /// HTTP 429: rate-limited; retry with backoff.
    case rateLimited(retryAfterSeconds: TimeInterval?, failure: DurableHTTPFailure)
    /// HTTP 503: `ledger_unavailable`, `snapshot_unavailable`, `archive_unavailable`, `adapter_disabled`.
    case serviceUnavailable(code: String?, failure: DurableHTTPFailure)
    /// Other HTTP refusal (400 / 415 / 422 / 5xx).
    case http(DurableHTTPFailure)
    /// Server schema digest does not match client's pinned AG-UI 1.0 digest.
    case schemaDigestMismatch(expected: String, actual: String)
    /// Incompatible AG-UI major protocol version.
    case incompatibleProtocolVersion(String)
    case frameTooLarge(Int)
    case truncatedStream
    case protocolViolation(String)
    case patchRejected(String)
    case projectionInvalid(String)
    case network(URLError.Code)
    case decoding(String)

    public static func classify(status: Int, body: Data, headers: [AnyHashable: Any] = [:]) -> DurableError {
        let failure = DurableHTTPFailure.parse(status: status, body: body)
        switch status {
        case 401:
            return .unauthorized(deactivated: failure.message.localizedCaseInsensitiveContains("deactivated"))
        case 404:
            return .notFound(failure)
        case 406:
            return .unsupportedProfileOrBinding(failure)
        case 409:
            return .conflict(failure)
        case 410:
            return .cursorExpired(snapshotURLPath: failure.snapshotURLPath, failure: failure)
        case 412:
            return .preconditionMismatch(failure)
        case 413:
            return .payloadTooLarge(failure)
        case 421:
            return .misdirectedRegion(failure)
        case 429:
            let retryAfter = headerValue("Retry-After", in: headers).flatMap(TimeInterval.init)
            return .rateLimited(retryAfterSeconds: retryAfter, failure: failure)
        case 503:
            return .serviceUnavailable(code: failure.code, failure: failure)
        default:
            return .http(failure)
        }
    }

    public var isLedgerOrSnapshotUnavailable: Bool {
        if case let .serviceUnavailable(code, _) = self {
            return code == "ledger_unavailable" || code == "snapshot_unavailable" || code == "archive_unavailable"
        }
        return false
    }

    public var isAdapterDisabled: Bool {
        if case let .serviceUnavailable(code, _) = self {
            return code == "adapter_disabled"
        }
        return false
    }

    private static func headerValue(_ name: String, in headers: [AnyHashable: Any]) -> String? {
        for (key, value) in headers {
            if let keyString = key as? String, keyString.caseInsensitiveCompare(name) == .orderedSame {
                return value as? String
            }
        }
        return nil
    }
}

// MARK: - AG-UI 1.0 Versioning & Input Compatibility

public enum AGUICompatibility {
    /// Returns true if the peer version is compatible with AG-UI 1.x:
    /// absent, "1.0", newer 1.x minors, or uninterpretable strings are accepted;
    /// explicit different majors (e.g. "2.0") are rejected.
    public static func acceptsPeerVersion(_ version: String?) -> Bool {
        guard let version else { return true }
        if version == DurableProtocol.protocolVersion { return true }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].allSatisfy(\.isASCIIDigit),
              parts[1].allSatisfy(\.isASCIIDigit) else {
            // Uninterpretable declarations are accepted per AG-UI 1.0 versioning rules.
            return true
        }
        let trimmedMajor = parts[0].drop(while: { $0 == "0" })
        return trimmedMajor == "1"
    }

    private static let knownInputFields: Set<String> = [
        "threadId", "runId", "parentRunId", "state", "messages",
        "tools", "context", "forwardedProps", "resume", "protocolVersion",
    ]

    private static let knownMessageRoles: Set<String> = [
        "developer", "system", "assistant", "user", "tool", "activity", "reasoning",
    ]

    /// Projects a received `RunAgentInput` JSON object through the AG-UI 1.0 compatibility boundary:
    /// - strips unknown top-level / message / content-part properties;
    /// - drops unrecognized message roles, content part types, and media source types;
    /// - preserves open JSON fields (`state`, `metadata`, `forwardedProps`, `activity.content`, etc.);
    /// - throws `DurableError.protocolViolation` on any known field with a malformed type.
    public static func sanitizeRunAgentInput(_ value: JSONValue) throws -> JSONValue {
        guard case let .object(dict) = value else {
            throw DurableError.protocolViolation("RunAgentInput must be a JSON object")
        }
        guard let threadId = dict["threadId"]?.stringValue,
              let runId = dict["runId"]?.stringValue else {
            throw DurableError.protocolViolation("RunAgentInput requires string threadId and runId")
        }
        guard case let .array(rawMessages)? = dict["messages"] else {
            throw DurableError.protocolViolation("RunAgentInput requires array messages")
        }

        var out: [String: JSONValue] = [
            "threadId": .string(threadId),
            "runId": .string(runId),
        ]

        if let parentRunId = dict["parentRunId"] {
            guard case .string = parentRunId else {
                throw DurableError.protocolViolation("parentRunId must be a string")
            }
            out["parentRunId"] = parentRunId
        }
        if let protocolVersion = dict["protocolVersion"] {
            guard case let .string(ver) = protocolVersion else {
                throw DurableError.protocolViolation("protocolVersion must be a string")
            }
            guard acceptsPeerVersion(ver) else {
                throw DurableError.incompatibleProtocolVersion(ver)
            }
            out["protocolVersion"] = protocolVersion
        }
        if let state = dict["state"] {
            out["state"] = state
        }
        if let forwardedProps = dict["forwardedProps"] {
            out["forwardedProps"] = forwardedProps
        }
        if let tools = dict["tools"] {
            out["tools"] = try sanitizeTools(tools)
        }
        if let context = dict["context"] {
            out["context"] = try sanitizeContexts(context)
        }
        if let resume = dict["resume"] {
            out["resume"] = try sanitizeResumes(resume)
        }

        var retainedMessages: [JSONValue] = []
        for rawMessage in rawMessages {
            if let sanitized = try sanitizeMessage(rawMessage) {
                retainedMessages.append(sanitized)
            }
        }
        out["messages"] = .array(retainedMessages)
        return .object(out)
    }

    /// Sanitizes an incoming AG-UI event on the consumer side (preserving known fields and
    /// verifying known field types; throws if a known field has the wrong type).
    public static func validateEventCompatibility(_ event: JSONValue) throws -> JSONValue {
        guard case let .object(dict) = event,
              let type = dict["type"]?.stringValue, !type.isEmpty else {
            throw DurableError.protocolViolation("AG-UI event must be an object with string 'type'")
        }
        if let ts = dict["timestamp"], ts.int64Value == nil {
            throw DurableError.protocolViolation("event.timestamp must be an integer")
        }
        if let meta = dict["metadata"], meta.objectValue == nil {
            throw DurableError.protocolViolation("event.metadata must be an object")
        }
        if type == "RUN_STARTED", let ver = dict["protocolVersion"] {
            guard case let .string(verString) = ver else {
                throw DurableError.protocolViolation("RUN_STARTED.protocolVersion must be a string")
            }
            guard acceptsPeerVersion(verString) else {
                throw DurableError.incompatibleProtocolVersion(verString)
            }
        }
        return event
    }

    private static func sanitizeMessage(_ value: JSONValue) throws -> JSONValue? {
        guard case let .object(dict) = value else {
            throw DurableError.protocolViolation("message must be an object")
        }
        guard let role = dict["role"]?.stringValue else {
            throw DurableError.protocolViolation("message.role must be a string")
        }
        guard let id = dict["id"]?.stringValue else {
            throw DurableError.protocolViolation("message.id must be a string")
        }
        guard knownMessageRoles.contains(role) else {
            return nil
        }

        var out: [String: JSONValue] = [
            "id": .string(id),
            "role": .string(role),
        ]

        if let name = dict["name"] {
            guard case .string = name else {
                throw DurableError.protocolViolation("message.name must be a string")
            }
            out["name"] = name
        }
        if let subagentRunId = dict["subagentRunId"] {
            guard case .string = subagentRunId else {
                throw DurableError.protocolViolation("message.subagentRunId must be a string")
            }
            out["subagentRunId"] = subagentRunId
        }
        if let metadata = dict["metadata"] {
            guard case .object = metadata else {
                throw DurableError.protocolViolation("message.metadata must be an object")
            }
            out["metadata"] = metadata
        }
        if let encryptedValue = dict["encryptedValue"] {
            guard case .string = encryptedValue else {
                throw DurableError.protocolViolation("message.encryptedValue must be a string")
            }
            out["encryptedValue"] = encryptedValue
        }

        switch role {
        case "developer", "system", "reasoning":
            guard let content = dict["content"], case .string = content else {
                throw DurableError.protocolViolation("\(role) message requires string content")
            }
            out["content"] = content

        case "user":
            guard let content = dict["content"] else {
                throw DurableError.protocolViolation("user message requires content")
            }
            out["content"] = try sanitizeMultimodalOrStringContent(content)

        case "assistant":
            if let content = dict["content"] {
                guard case .string = content else {
                    throw DurableError.protocolViolation("assistant.content must be a string")
                }
                out["content"] = content
            }
            if let toolCalls = dict["toolCalls"] {
                out["toolCalls"] = try sanitizeToolCalls(toolCalls)
            }

        case "tool":
            guard let toolCallId = dict["toolCallId"], case .string = toolCallId else {
                throw DurableError.protocolViolation("tool message requires string toolCallId")
            }
            out["toolCallId"] = toolCallId
            guard let content = dict["content"] else {
                throw DurableError.protocolViolation("tool message requires content")
            }
            out["content"] = try sanitizeMultimodalOrStringContent(content)
            if let error = dict["error"] {
                guard case .string = error else {
                    throw DurableError.protocolViolation("tool.error must be a string")
                }
                out["error"] = error
            }

        case "activity":
            guard let activityType = dict["activityType"], case .string = activityType else {
                throw DurableError.protocolViolation("activity message requires string activityType")
            }
            guard let content = dict["content"], case .object = content else {
                throw DurableError.protocolViolation("activity message requires object content")
            }
            out["activityType"] = activityType
            out["content"] = content

        default:
            return nil
        }

        return .object(out)
    }

    private static func sanitizeMultimodalOrStringContent(_ value: JSONValue) throws -> JSONValue {
        switch value {
        case .string:
            return value
        case let .array(parts):
            var retained: [JSONValue] = []
            for part in parts {
                if let sanitized = try sanitizeContentPart(part) {
                    retained.append(sanitized)
                }
            }
            return .array(retained)
        default:
            throw DurableError.protocolViolation("content must be a string or an array of parts")
        }
    }

    private static func sanitizeContentPart(_ value: JSONValue) throws -> JSONValue? {
        guard case let .object(dict) = value else {
            throw DurableError.protocolViolation("content part must be an object")
        }
        guard let type = dict["type"]?.stringValue else {
            throw DurableError.protocolViolation("content part requires string type")
        }

        // Validate known sibling fields even if a nested union discriminator turns out unknown.
        var out: [String: JSONValue] = ["type": .string(type)]
        if let id = dict["id"] {
            guard case .string = id else {
                throw DurableError.protocolViolation("content part id must be a string")
            }
            out["id"] = id
        }
        if let metadata = dict["metadata"] {
            out["metadata"] = metadata
        }

        switch type {
        case "text":
            guard let text = dict["text"], case .string = text else {
                throw DurableError.protocolViolation("text content part requires string text")
            }
            out["text"] = text
            return .object(out)

        case "image", "audio", "video", "document":
            guard let source = dict["source"] else {
                throw DurableError.protocolViolation("\(type) content part requires source")
            }
            guard let sanitizedSource = try sanitizeContentSource(source) else {
                // Unknown future source removes its containing media part after siblings validated.
                return nil
            }
            out["source"] = sanitizedSource
            return .object(out)

        default:
            return nil
        }
    }

    private static func sanitizeContentSource(_ value: JSONValue) throws -> JSONValue? {
        guard case let .object(dict) = value else {
            throw DurableError.protocolViolation("content source must be an object")
        }
        guard let type = dict["type"]?.stringValue else {
            throw DurableError.protocolViolation("content source requires string type")
        }
        switch type {
        case "data":
            guard let val = dict["value"], case .string = val,
                  let mime = dict["mimeType"], case .string = mime else {
                throw DurableError.protocolViolation("data source requires string value and mimeType")
            }
            return .object(["type": .string("data"), "value": val, "mimeType": mime])
        case "url":
            guard let val = dict["value"], case .string = val else {
                throw DurableError.protocolViolation("url source requires string value")
            }
            var out: [String: JSONValue] = ["type": .string("url"), "value": val]
            if let mime = dict["mimeType"] {
                guard case .string = mime else {
                    throw DurableError.protocolViolation("url source mimeType must be a string")
                }
                out["mimeType"] = mime
            }
            return .object(out)
        case "file":
            guard let val = dict["value"], case .string = val else {
                throw DurableError.protocolViolation("file source requires string value")
            }
            var out: [String: JSONValue] = ["type": .string("file"), "value": val]
            if let provider = dict["provider"] {
                guard case .string = provider else {
                    throw DurableError.protocolViolation("file source provider must be a string")
                }
                out["provider"] = provider
            }
            if let mime = dict["mimeType"] {
                guard case .string = mime else {
                    throw DurableError.protocolViolation("file source mimeType must be a string")
                }
                out["mimeType"] = mime
            }
            return .object(out)
        default:
            return nil
        }
    }

    private static func sanitizeToolCalls(_ value: JSONValue) throws -> JSONValue {
        guard case let .array(calls) = value else {
            throw DurableError.protocolViolation("toolCalls must be an array")
        }
        var out: [JSONValue] = []
        for call in calls {
            guard case let .object(dict) = call,
                  let id = dict["id"], case .string = id,
                  let type = dict["type"]?.stringValue, type == "function",
                  let fn = dict["function"]?.objectValue,
                  let name = fn["name"], case .string = name,
                  let arguments = fn["arguments"], case .string = arguments else {
                throw DurableError.protocolViolation("malformed toolCall entry")
            }
            var sanitized: [String: JSONValue] = [
                "id": id,
                "type": .string("function"),
                "function": .object(["name": name, "arguments": arguments]),
            ]
            if let metadata = dict["metadata"] {
                guard case .object = metadata else {
                    throw DurableError.protocolViolation("toolCall.metadata must be an object")
                }
                sanitized["metadata"] = metadata
            }
            if let encrypted = dict["encryptedValue"] {
                guard case .string = encrypted else {
                    throw DurableError.protocolViolation("toolCall.encryptedValue must be a string")
                }
                sanitized["encryptedValue"] = encrypted
            }
            out.append(.object(sanitized))
        }
        return .array(out)
    }

    private static func sanitizeTools(_ value: JSONValue) throws -> JSONValue {
        guard case let .array(tools) = value else {
            throw DurableError.protocolViolation("tools must be an array")
        }
        var out: [JSONValue] = []
        for tool in tools {
            guard case let .object(dict) = tool,
                  let name = dict["name"], case .string = name,
                  let description = dict["description"], case .string = description else {
                throw DurableError.protocolViolation("tool requires string name and description")
            }
            var sanitized: [String: JSONValue] = ["name": name, "description": description]
            if let parameters = dict["parameters"] { sanitized["parameters"] = parameters }
            if let metadata = dict["metadata"] {
                guard case .object = metadata else {
                    throw DurableError.protocolViolation("tool.metadata must be an object")
                }
                sanitized["metadata"] = metadata
            }
            out.append(.object(sanitized))
        }
        return .array(out)
    }

    private static func sanitizeContexts(_ value: JSONValue) throws -> JSONValue {
        guard case let .array(contexts) = value else {
            throw DurableError.protocolViolation("context must be an array")
        }
        var out: [JSONValue] = []
        for item in contexts {
            guard case let .object(dict) = item,
                  let description = dict["description"], case .string = description,
                  let val = dict["value"], case .string = val else {
                throw DurableError.protocolViolation("context entry requires string description and value")
            }
            out.append(.object(["description": description, "value": val]))
        }
        return .array(out)
    }

    private static func sanitizeResumes(_ value: JSONValue) throws -> JSONValue {
        guard case let .array(entries) = value else {
            throw DurableError.protocolViolation("resume must be an array")
        }
        var out: [JSONValue] = []
        for item in entries {
            guard case let .object(dict) = item,
                  let interruptId = dict["interruptId"], case .string = interruptId,
                  let status = dict["status"]?.stringValue,
                  status == "resolved" || status == "cancelled" else {
                throw DurableError.protocolViolation("resume entry requires interruptId and status resolved|cancelled")
            }
            var sanitized: [String: JSONValue] = [
                "interruptId": interruptId,
                "status": .string(status),
            ]
            if let payload = dict["payload"] { sanitized["payload"] = payload }
            if let metadata = dict["metadata"] {
                guard case .object = metadata else {
                    throw DurableError.protocolViolation("resume.metadata must be an object")
                }
                sanitized["metadata"] = metadata
            }
            out.append(.object(sanitized))
        }
        return .array(out)
    }
}

private extension Character {
    var isASCIIDigit: Bool {
        self >= "0" && self <= "9"
    }
}
