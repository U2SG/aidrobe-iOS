import Foundation

// MARK: - Incremental UTF-8 Decoder

/// Decodes arbitrary byte chunks into UTF-8 text without corrupting multi-byte scalars
/// (Chinese characters, emoji, etc.) split across chunk boundaries.
public struct IncrementalUTF8Decoder: Sendable {
    private var pending: [UInt8] = []

    public init() {}

    public mutating func decode(_ chunk: Data) throws -> String {
        guard !chunk.isEmpty else { return "" }
        var bytes: [UInt8]
        if pending.isEmpty {
            bytes = Array(chunk)
        } else {
            bytes = pending
            bytes.append(contentsOf: chunk)
            pending.removeAll(keepingCapacity: true)
        }

        // Split off any valid but incomplete trailing UTF-8 sequence so we wait for the next chunk.
        let tailCount = incompleteUTF8TailLength(bytes)
        let splitIndex = bytes.count - tailCount
        if tailCount > 0 {
            pending = Array(bytes[splitIndex...])
        }
        guard splitIndex > 0 else { return "" }

        let prefix = bytes[..<splitIndex]
        guard let text = String(bytes: prefix, encoding: .utf8) else {
            throw DurableError.protocolViolation("invalid UTF-8 byte sequence in SSE stream")
        }
        return text
    }

    public mutating func finish() throws {
        if !pending.isEmpty {
            pending.removeAll()
            throw DurableError.truncatedStream
        }
    }

    /// Returns the number of trailing bytes (0..3) that form the prefix of an incomplete
    /// multi-byte UTF-8 sequence. Invalid leading/continuation bytes return 0 so strict
    /// decoding catches them immediately.
    private func incompleteUTF8TailLength(_ bytes: [UInt8]) -> Int {
        let count = bytes.count
        guard count > 0 else { return 0 }
        let maxLookback = min(3, count)
        for back in 1...maxLookback {
            let lead = bytes[count - back]
            if lead < 0x80 {
                // ASCII byte terminates any prior sequence.
                return 0
            }
            if (lead & 0xC0) == 0x80 {
                // Continuation byte: keep looking back for its leading byte.
                continue
            }
            let expectedLength: Int
            if (lead & 0xE0) == 0xC0 { expectedLength = 2 }
            else if (lead & 0xF0) == 0xE0 { expectedLength = 3 }
            else if (lead & 0xF8) == 0xF0 { expectedLength = 4 }
            else { return 0 }

            // Check that all bytes after lead are valid continuation bytes (10xxxxxx).
            let trailing = bytes[(count - back + 1)..<count]
            guard trailing.allSatisfy({ ($0 & 0xC0) == 0x80 }) else { return 0 }
            return back < expectedLength ? back : 0
        }
        return 0
    }
}

// MARK: - Line-Buffered SSE Event Block Parser

private struct SSEBlock: Sendable {
    var id: String?
    var durable: String?
    var dataLines: [String] = []
    var hasFields: Bool { id != nil || durable != nil || !dataLines.isEmpty }
}

private struct SSEBlockParser: Sendable {
    private var utf8 = IncrementalUTF8Decoder()
    private var lineBuffer = ""
    private var current = SSEBlock()
    private var seenLeadingBOM = false

    mutating func push(_ chunk: Data) throws -> [SSEBlock] {
        var text = try utf8.decode(chunk)
        if !seenLeadingBOM {
            seenLeadingBOM = true
            if text.hasPrefix("\u{FEFF}") {
                text.removeFirst()
            }
        }
        guard !text.isEmpty else { return [] }

        var blocks: [SSEBlock] = []
        lineBuffer.append(text)

        while let newlineIndex = lineBuffer.firstIndex(of: "\n") {
            var line = String(lineBuffer[..<newlineIndex])
            lineBuffer.removeSubrange(...newlineIndex)
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            if line.isEmpty {
                if current.hasFields {
                    blocks.append(current)
                    current = SSEBlock()
                }
            } else {
                processLine(line)
            }
        }
        return blocks
    }

    mutating func finish() throws -> [SSEBlock] {
        try utf8.finish()
        // Per SSE spec, only an empty line dispatches a block; non-empty leftover text or
        // an unterminated block means the stream ended mid-event.
        if !lineBuffer.isEmpty || current.hasFields {
            throw DurableError.truncatedStream
        }
        return []
    }

    private mutating func processLine(_ line: String) {
        // Comment lines (`: keep-alive`) are ignored.
        if line.hasPrefix(":") { return }

        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var after = line.index(after: colon)
            if after < line.endIndex, line[after] == " " {
                after = line.index(after: after)
            }
            value = String(line[after...])
        } else {
            field = line
            value = ""
        }

        switch field {
        case "data":
            current.dataLines.append(value)
        case "id":
            if !value.contains("\0") { current.id = value }
        case "durable":
            current.durable = value
        default:
            // Standard SSE ignores unknown fields (event, retry, etc.).
            break
        }
    }
}

// MARK: - 1. Standard SSE Decoder (`text/event-stream` on `/agui/v1/agent`)

public struct StandardSSEDecoder: Sendable {
    private var parser = SSEBlockParser()

    public init() {}

    public mutating func push(_ chunk: Data) throws -> [JSONValue] {
        let blocks = try parser.push(chunk)
        return try blocks.compactMap(decodeBlock)
    }

    public mutating func finish() throws -> [JSONValue] {
        let blocks = try parser.finish()
        return try blocks.compactMap(decodeBlock)
    }

    private func decodeBlock(_ block: SSEBlock) throws -> JSONValue? {
        guard !block.dataLines.isEmpty else { return nil }
        let payload = block.dataLines.joined(separator: "\n")
        let json: JSONValue
        do {
            json = try JSONValue.parse(payload)
        } catch {
            throw DurableError.decoding("invalid JSON in standard SSE data: \(error)")
        }
        return try AGUICompatibility.validateEventCompatibility(json)
    }
}

// MARK: - 2. Durable SSE Decoder (`text/event-stream` + `X-AGUI-Delivery-Profile: durable/1`)

public struct DurableSSEDecoder: Sendable {
    private var parser = SSEBlockParser()

    public init() {}

    public mutating func push(_ chunk: Data) throws -> [DurableDeliveryFrame] {
        let blocks = try parser.push(chunk)
        return try blocks.compactMap(decodeBlock)
    }

    public mutating func finish() throws -> [DurableDeliveryFrame] {
        let blocks = try parser.finish()
        return try blocks.compactMap(decodeBlock)
    }

    private func decodeBlock(_ block: SSEBlock) throws -> DurableDeliveryFrame? {
        guard !block.dataLines.isEmpty else { return nil }
        guard let idRaw = block.id else {
            throw DurableError.protocolViolation("durable SSE event missing id: cursor")
        }
        guard let durableRaw = block.durable else {
            throw DurableError.protocolViolation("durable SSE event missing durable: metadata line")
        }
        let seqId = try DurableCursor.parse(idRaw, allowZero: false)

        let metaJSON: JSONValue
        do {
            metaJSON = try JSONValue.parse(durableRaw)
        } catch {
            throw DurableError.decoding("invalid JSON in durable: line: \(error)")
        }
        guard case let .object(meta) = metaJSON else {
            throw DurableError.protocolViolation("durable: metadata must be a JSON object")
        }
        guard let envelopeInt = meta["envelope_version"]?.int64Value,
              let envelopeVersion = UInt32(exactly: envelopeInt),
              let threadId = meta["thread_id"]?.stringValue,
              let runId = meta["run_id"]?.stringValue,
              let occurredAt = meta["occurred_at_unix_ms"]?.int64Value,
              let schemaDigest = meta["schema_digest"]?.stringValue else {
            throw DurableError.protocolViolation("durable: metadata missing required fields")
        }
        let primaryRev: Int64?
        if let rawRev = meta["primary_domain_revision"], !rawRev.isNull {
            guard let revStr = rawRev.stringValue else {
                throw DurableError.protocolViolation("primary_domain_revision must be decimal text")
            }
            primaryRev = try DurableCursor.parse(revStr, allowZero: true)
        } else {
            primaryRev = nil
        }
        let domainCommitId: String?
        if let rawCommit = meta["domain_commit_id"], !rawCommit.isNull {
            guard let commitStr = rawCommit.stringValue else {
                throw DurableError.protocolViolation("domain_commit_id must be a string")
            }
            domainCommitId = commitStr
        } else {
            domainCommitId = nil
        }

        let eventPayload = block.dataLines.joined(separator: "\n")
        let eventJSON: JSONValue
        do {
            eventJSON = try JSONValue.parse(eventPayload)
        } catch {
            throw DurableError.decoding("invalid JSON in durable SSE data: \(error)")
        }

        return try DurableDeliveryFrame(
            envelopeVersion: envelopeVersion,
            threadId: threadId,
            runId: runId,
            seqId: seqId,
            occurredAtUnixMs: occurredAt,
            primaryDomainRevision: primaryRev,
            domainCommitId: domainCommitId,
            schemaDigest: schemaDigest,
            event: eventJSON
        )
    }
}

// MARK: - Binary Length-Prefixed Frame Reader (4-byte Big-Endian uint32)

/// Stateful reader for uint32 big-endian length-prefixed binary frames.
/// Handles arbitrary segmentation (partial headers, partial bodies, multi-frame chunks, 1-byte chunks)
/// and enforces the 16 MiB frame ceiling and EOF truncation detection.
public struct LengthPrefixedFrameReader: Sendable {
    private enum State: Sendable {
        case readingHeader
        case readingBody(expectedLength: Int)
    }

    private let maxFrameSize: Int
    private var state: State = .readingHeader
    private var buffer = Data()

    public init(maxFrameSize: Int = DurableProtocol.maxFrameSize) {
        self.maxFrameSize = maxFrameSize
    }

    public mutating func push(_ chunk: Data) throws -> [Data] {
        guard !chunk.isEmpty else { return [] }
        var frames: [Data] = []
        var offset = chunk.startIndex

        while offset < chunk.endIndex {
            let needed: Int
            switch state {
            case .readingHeader: needed = 4
            case let .readingBody(length): needed = length
            }

            let remainingNeeded = needed - buffer.count
            let available = chunk.distance(from: offset, to: chunk.endIndex)
            let toTake = min(remainingNeeded, available)
            let end = chunk.index(offset, offsetBy: toTake)
            buffer.append(chunk[offset..<end])
            offset = end

            guard buffer.count == needed else { continue }

            switch state {
            case .readingHeader:
                let length = Int(UInt32(buffer[buffer.startIndex]) << 24
                    | UInt32(buffer[buffer.startIndex + 1]) << 16
                    | UInt32(buffer[buffer.startIndex + 2]) << 8
                    | UInt32(buffer[buffer.startIndex + 3]))
                buffer.removeAll(keepingCapacity: true)
                guard length > 0 else {
                    throw DurableError.protocolViolation("zero-length binary frame is invalid")
                }
                guard length <= maxFrameSize else {
                    throw DurableError.frameTooLarge(length)
                }
                state = .readingBody(expectedLength: length)

            case .readingBody:
                frames.append(buffer)
                buffer = Data()
                state = .readingHeader
            }
        }
        return frames
    }

    public mutating func finish() throws {
        switch state {
        case .readingHeader:
            if !buffer.isEmpty {
                buffer.removeAll()
                throw DurableError.truncatedStream
            }
        case .readingBody:
            buffer.removeAll()
            state = .readingHeader
            throw DurableError.truncatedStream
        }
    }
}

// MARK: - 3. Standard Protobuf Decoder (`application/vnd.ag-ui.event+proto`)

public struct StandardProtobufDecoder: Sendable {
    private var reader: LengthPrefixedFrameReader

    public init(maxFrameSize: Int = DurableProtocol.maxFrameSize) {
        self.reader = LengthPrefixedFrameReader(maxFrameSize: maxFrameSize)
    }

    public mutating func push(_ chunk: Data) throws -> [JSONValue] {
        let payloads = try reader.push(chunk)
        return try payloads.map { payload in
            let event = try AGUIProtoAdapter.decodeStandardEvent(serializedBytes: payload)
            return try AGUICompatibility.validateEventCompatibility(event)
        }
    }

    public mutating func finish() throws {
        try reader.finish()
    }
}

// MARK: - 4. Durable Protobuf Decoder (`application/vnd.durable-ag-ui.event+proto`)

public struct DurableProtobufDecoder: Sendable {
    private var reader: LengthPrefixedFrameReader

    public init(maxFrameSize: Int = DurableProtocol.maxFrameSize) {
        self.reader = LengthPrefixedFrameReader(maxFrameSize: maxFrameSize)
    }

    public mutating func push(_ chunk: Data) throws -> [DurableDeliveryFrame] {
        let payloads = try reader.push(chunk)
        return try payloads.map(AGUIProtoAdapter.decodeDurableFrame(serializedBytes:))
    }

    public mutating func finish() throws {
        try reader.finish()
    }
}

// MARK: - Media-Type Dispatch Helpers

public enum StandardStreamBinding: Sendable, Equatable {
    case sse
    case protobuf

    public static func from(contentType: String?) throws -> StandardStreamBinding {
        let mime = normalizedMime(contentType)
        switch mime {
        case DurableProtocol.sseMediaType: return .sse
        case DurableProtocol.standardProtoMediaType: return .protobuf
        default:
            throw DurableError.protocolViolation("unexpected standard stream Content-Type: \(contentType ?? "<nil>")")
        }
    }
}

public enum DurableStreamBinding: Sendable, Equatable {
    case sse
    case protobuf

    public static func from(contentType: String?) throws -> DurableStreamBinding {
        let mime = normalizedMime(contentType)
        switch mime {
        case DurableProtocol.sseMediaType: return .sse
        case DurableProtocol.durableProtoMediaType: return .protobuf
        default:
            throw DurableError.protocolViolation("unexpected durable stream Content-Type: \(contentType ?? "<nil>")")
        }
    }
}

private func normalizedMime(_ header: String?) -> String {
    guard let header else { return "" }
    return header.split(separator: ";").first?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased() ?? ""
}
