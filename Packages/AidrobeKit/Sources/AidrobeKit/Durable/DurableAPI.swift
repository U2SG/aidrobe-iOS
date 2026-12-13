import Foundation

// MARK: - OpenAPI 3.1 Wire Models (All 13 Operations)

public struct ThreadCreateRequest: Encodable, Sendable, Equatable {
    public let threadId: String?
    public let productCode: String?

    public init(threadId: String? = nil, productCode: String? = nil) throws {
        if let threadId { try DurableIdentifier.validate(threadId) }
        self.threadId = threadId
        self.productCode = productCode
    }

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case productCode = "product_code"
    }
}

public struct ThreadInfo: Decodable, Sendable, Equatable {
    public let threadId: String
    public let productCode: String
    public let latestSeqId: Int64
    public let homeRegion: String
    public let status: String
    public let threadGeneration: String

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case productCode = "product_code"
        case latestSeqId = "latest_seq_id"
        case homeRegion = "home_region"
        case status
        case threadGeneration = "thread_generation"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.threadId = try c.decode(String.self, forKey: .threadId)
        self.productCode = try c.decode(String.self, forKey: .productCode)
        self.latestSeqId = try DurableCursor.parse(try c.decode(String.self, forKey: .latestSeqId), allowZero: true)
        self.homeRegion = try c.decode(String.self, forKey: .homeRegion)
        self.status = try c.decode(String.self, forKey: .status)
        self.threadGeneration = try c.decode(String.self, forKey: .threadGeneration)
    }
}

/// Page coverage reported by the native PDF text extractor. This does not
/// assert that the original page images or layout have been analyzed.
public struct AskPDFTextSource: Sendable, Equatable {
    public static let maxPages = 20
    public static let maxOCRPages = 4
    public let totalPages: Int
    public let textPages: [Int]
    public let ocrPages: [Int]

    public init(totalPages: Int, textPages: [Int], ocrPages: [Int] = []) throws {
        guard (1...Self.maxPages).contains(totalPages),
              !textPages.isEmpty || !ocrPages.isEmpty,
              textPages.count + ocrPages.count <= totalPages,
              ocrPages.count <= Self.maxOCRPages,
              textPages == Array(Set(textPages)).sorted(),
              ocrPages == Array(Set(ocrPages)).sorted(),
              Set(textPages).isDisjoint(with: ocrPages),
              (textPages + ocrPages).allSatisfy({ (1...totalPages).contains($0) }) else {
            throw DurableError.invalidRequest("Invalid PDF text/OCR page coverage")
        }
        self.totalPages = totalPages
        self.textPages = textPages
        self.ocrPages = ocrPages
    }

    public var coveredPageCount: Int { textPages.count + ocrPages.count }
    public var isComplete: Bool { coveredPageCount == totalPages }

    var metadata: JSONValue {
        var value: [String: JSONValue] = [
            "version": .number(ocrPages.isEmpty ? 1 : 2),
            "total_pages": .number(Double(totalPages)),
            "text_pages": .array(textPages.map { .number(Double($0)) }),
        ]
        if !ocrPages.isEmpty {
            value["ocr_pages"] = .array(ocrPages.map { .number(Double($0)) })
        }
        return .object(value)
    }
}

/// Bounded UTF-8 current-turn reference data over AG-UI document parts.
public struct AskTextMaterial: Sendable, Equatable {
    public static let maxCount = 3
    public static let maxBytes = 16 * 1024
    public static let maxCharacters = 6000
    public let bytes: Data
    public let mimeType: String
    public let pdfTextSource: AskPDFTextSource?
    public let docxTextSource: Bool

    public init(
        bytes: Data, mimeType: String,
        pdfTextSource: AskPDFTextSource? = nil, docxTextSource: Bool = false
    ) throws {
        guard ["text/plain", "text/markdown", "text/csv"].contains(mimeType),
              (pdfTextSource == nil && !docxTextSource) || mimeType == "text/plain",
              pdfTextSource == nil || !docxTextSource,
              bytes.count <= Self.maxBytes, let decoded = String(data: bytes, encoding: .utf8),
              !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              decoded.unicodeScalars.count <= Self.maxCharacters,
              decoded.unicodeScalars.allSatisfy({ $0.value >= 32 || [9, 10, 13].contains($0.value) }) else {
            throw DurableError.invalidRequest("Unsupported or oversized UTF-8 material")
        }
        self.bytes = bytes
        self.mimeType = mimeType
        self.pdfTextSource = pdfTextSource
        self.docxTextSource = docxTextSource
    }

    public static func validate(_ materials: [Self]) throws {
        guard materials.count <= maxCount,
              materials.reduce(0, { $0 + $1.bytes.count }) <= maxBytes,
              materials.reduce(0, {
                  $0 + (String(data: $1.bytes, encoding: .utf8)?.unicodeScalars.count ?? maxCharacters + 1)
              }) <= maxCharacters else {
            throw DurableError.invalidRequest("Too many or oversized text materials")
        }
    }

    public var contentPart: JSONValue {
        var part: [String: JSONValue] = [
            "type": .string("document"),
            "source": .object([
                "type": .string("data"), "mimeType": .string(mimeType),
                "value": .string(bytes.base64EncodedString())
            ])
        ]
        if let pdfTextSource {
            part["metadata"] = .object(["aidrobe_pdf_text": pdfTextSource.metadata])
        } else if docxTextSource {
            part["metadata"] = .object(["aidrobe_docx_text": .object([
                "version": .number(1), "coverage": .string("main_document_body")
            ])])
        }
        return .object(part)
    }
}

/// One private source set retained by the owning Thread. No raw contents
/// or material identifiers other than its exact confirmed source Run.
public struct AskMaterialScopeSummary: Decodable, Sendable, Equatable {
    public let sourceRunID: String?
    public let inputRunID: String?
    public let available: Bool
    public let count: Int
    public let imageCount: Int?
    public let pdfTextCount: Int?
    public let pdfPartialCount: Int?
    public let pdfOCRCount: Int?
    public let docxTextCount: Int?

    enum CodingKeys: String, CodingKey {
        case sourceRunID = "source_run_id"
        case inputRunID = "input_run_id"
        case available, count
        case imageCount = "image_count"
        case pdfTextCount = "pdf_text_count"
        case pdfPartialCount = "pdf_partial_count"
        case pdfOCRCount = "pdf_ocr_count"
        case docxTextCount = "docx_text_count"
    }

    func validate() throws {
        if let sourceRunID { try DurableIdentifier.validate(sourceRunID) }
        if let inputRunID {
            try DurableIdentifier.validate(inputRunID)
            guard sourceRunID != nil else {
                throw DurableError.protocolViolation("Material input without source")
            }
        }
        let images = imageCount ?? 0
        let pdf = pdfTextCount ?? 0
        let partial = pdfPartialCount ?? 0
        let ocr = pdfOCRCount ?? 0
        let word = docxTextCount ?? 0
        guard (0...3).contains(count), (0...2).contains(images),
              (0...count).contains(pdf), (0...pdf).contains(partial),
              (0...pdf).contains(ocr), (0...count).contains(word),
              images + pdf + word <= count,
              available ? (sourceRunID != nil && count > 0) : count == 0 else {
            throw DurableError.protocolViolation("Invalid material scope summary")
        }
    }
}

/// Metadata-only history. A row is not a grant to read or reuse original files.
public struct AskMaterialHistoryEntry: Decodable, Sendable, Equatable, Identifiable {
    public enum State: String, Decodable, Sendable, Equatable { case retained, historical, revoked, reset }
    public let inputRunID: String
    public let createdAt: String
    public let count: Int
    public let imageCount: Int
    public let isCurrent: Bool
    public let state: State

    public var id: String { inputRunID }
    public var date: Date? {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: createdAt) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: createdAt)
    }

    enum CodingKeys: String, CodingKey {
        case inputRunID = "input_run_id"
        case createdAt = "created_at"
        case count, state
        case imageCount = "image_count"
        case isCurrent = "is_current"
    }

    func validate() throws {
        try DurableIdentifier.validate(inputRunID)
        guard date != nil, (1...3).contains(count), (0...2).contains(imageCount),
              imageCount <= count, state != .retained || isCurrent,
              state != .historical || !isCurrent, state != .revoked || !isCurrent else {
            throw DurableError.protocolViolation("Invalid material history entry")
        }
    }
}

public struct AskMaterialHistoryPage: Decodable, Sendable, Equatable {
    public let sources: [AskMaterialHistoryEntry]
    public let nextBeforeRunID: String?

    enum CodingKeys: String, CodingKey {
        case sources
        case nextBeforeRunID = "next_before_run_id"
    }

    func validate() throws {
        guard sources.count <= 20, Set(sources.map(\.id)).count == sources.count,
              sources.filter(\.isCurrent).count <= 1 else {
            throw DurableError.protocolViolation("Invalid material history page")
        }
        for source in sources { try source.validate() }
        if let nextBeforeRunID {
            try DurableIdentifier.validate(nextBeforeRunID)
            guard sources.count == 20, sources.last?.id == nextBeforeRunID else {
                throw DurableError.protocolViolation("Invalid material history cursor")
            }
        }
    }
}

public struct AskMaterialRevocationReceipt: Decodable, Sendable, Equatable {
    public let inputRunID: String
    public let revoked: Bool
    public let sourceRunID: String?

    enum CodingKeys: String, CodingKey {
        case inputRunID = "input_run_id"
        case revoked
        case sourceRunID = "source_run_id"
    }

    func validate(expected: String) throws {
        guard inputRunID == expected, revoked else {
            throw DurableError.protocolViolation("Material revocation receipt mismatch")
        }
        if let sourceRunID { try DurableIdentifier.validate(sourceRunID) }
    }
}

public struct AskMaterialScopeCommand: Sendable, Equatable {
    public enum Mode: String, Sendable { case retain, reuse, clear }
    public let mode: Mode
    public let expectedSource: String?

    public init(mode: Mode, expectedSource: String?) throws {
        if let expectedSource { try DurableIdentifier.validate(expectedSource) }
        guard mode == .retain || expectedSource != nil else {
            throw DurableError.invalidRequest("Material source required")
        }
        self.mode = mode
        self.expectedSource = expectedSource
    }

    var payload: JSONValue {
        .object([
            "version": .number(1), "mode": .string(mode.rawValue),
            "expected_source": expectedSource.map(JSONValue.string) ?? .null
        ])
    }
}

/// Aidrobe product extension, gated independently of the frozen AG-UI profile.
public struct AskHistoryBinding: Decodable, Sendable, Equatable {
    public let threadId: String
    public let threadGeneration: String
    public let runId: String
    public let answerId: String

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case threadGeneration = "thread_generation"
        case runId = "run_id"
        case answerId = "answer_id"
    }
}

public enum ObserveKind: String, Codable, Sendable, Equatable {
    case `import` = "import"
    case tryon = "tryon"
}

public struct ObserveTarget: Codable, Sendable, Equatable {
    public let kind: ObserveKind
    public let resourceId: String

    public init(kind: ObserveKind, resourceId: String) throws {
        guard UUID(uuidString: resourceId) != nil else {
            throw DurableError.invalidRequest("observe.resource_id must be a valid UUID")
        }
        self.kind = kind
        self.resourceId = resourceId
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case resourceId = "resource_id"
    }
}

public struct DurableExecutionOptions: Encodable, Sendable, Equatable {
    public let domainPreconditions: [DomainPrecondition]?
    public let observe: ObserveTarget?

    public init(domainPreconditions: [DomainPrecondition]? = nil, observe: ObserveTarget? = nil) {
        self.domainPreconditions = domainPreconditions
        self.observe = observe
    }

    enum CodingKeys: String, CodingKey {
        case domainPreconditions = "domain_preconditions"
        case observe
    }

    public var isEmpty: Bool {
        (domainPreconditions?.isEmpty ?? true) && observe == nil
    }
}

public struct DurableRunRequest: Encodable, Sendable, Equatable {
    public let input: JSONValue
    public let execution: DurableExecutionOptions?

    public init(input: JSONValue, execution: DurableExecutionOptions? = nil) throws {
        let sanitized = try AGUICompatibility.sanitizeRunAgentInput(input)
        self.input = sanitized
        self.execution = (execution?.isEmpty == true) ? nil : execution
    }

    public func toJSON() throws -> JSONValue {
        let data = try JSONEncoder().encode(self)
        return try JSONValue.parse(data)
    }
}

public struct AcceptedRunResponse: Decodable, Sendable, Equatable {
    public let threadId: String
    public let runId: String
    public let status: String
    public let eventsURL: String
    public let snapshotURL: String
    public let acceptedSeqId: Int64
    public let protocolVersion: String
    public let deliveryProfile: String

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case runId = "run_id"
        case status
        case eventsURL = "events_url"
        case snapshotURL = "snapshot_url"
        case acceptedSeqId = "accepted_seq_id"
        case protocolVersion = "protocol_version"
        case deliveryProfile = "delivery_profile"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.threadId = try c.decode(String.self, forKey: .threadId)
        self.runId = try c.decode(String.self, forKey: .runId)
        self.status = try c.decode(String.self, forKey: .status)
        self.eventsURL = try c.decode(String.self, forKey: .eventsURL)
        self.snapshotURL = try c.decode(String.self, forKey: .snapshotURL)
        self.acceptedSeqId = try DurableCursor.parse(try c.decode(String.self, forKey: .acceptedSeqId), allowZero: true)
        self.protocolVersion = try c.decode(String.self, forKey: .protocolVersion)
        self.deliveryProfile = try c.decode(String.self, forKey: .deliveryProfile)
    }
}

public struct RunStatusInfo: Decodable, Sendable, Equatable {
    public let threadId: String
    public let runId: String
    public let status: String
    public let outcomeCode: String?
    public let startSeqId: Int64
    public let endSeqId: Int64?

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case runId = "run_id"
        case status
        case outcomeCode = "outcome_code"
        case startSeqId = "start_seq_id"
        case endSeqId = "end_seq_id"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.threadId = try c.decode(String.self, forKey: .threadId)
        self.runId = try c.decode(String.self, forKey: .runId)
        self.status = try c.decode(String.self, forKey: .status)
        self.outcomeCode = try c.decodeIfPresent(String.self, forKey: .outcomeCode)
        self.startSeqId = try DurableCursor.parse(try c.decode(String.self, forKey: .startSeqId), allowZero: true)
        if let endRaw = try c.decodeIfPresent(String.self, forKey: .endSeqId) {
            self.endSeqId = try DurableCursor.parse(endRaw, allowZero: true)
        } else {
            self.endSeqId = nil
        }
    }
}

public struct ThreadSnapshotResponse: Decodable, Sendable, Equatable {
    public let threadId: String
    public let threadGeneration: String
    public let throughSeqId: Int64
    public let projection: ThreadProjectionState

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case threadGeneration = "thread_generation"
        case throughSeqId = "through_seq_id"
        case stateProjection = "state_projection"
        case messagesProjection = "messages_projection"
        case runtimeProjection = "runtime_projection"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.threadId = try c.decode(String.self, forKey: .threadId)
        self.threadGeneration = try c.decode(String.self, forKey: .threadGeneration)
        self.throughSeqId = try DurableCursor.parse(try c.decode(String.self, forKey: .throughSeqId), allowZero: true)
        let state = try c.decode(JSONValue.self, forKey: .stateProjection)
        let messages = try c.decode([JSONValue].self, forKey: .messagesProjection)
        let runtime = try c.decode(JSONValue.self, forKey: .runtimeProjection)
        self.projection = try ThreadProjectionState.validated(
            stateProjection: state,
            messagesProjection: messages,
            runtimeProjection: runtime
        )
    }
}

public struct InterruptInfo: Decodable, Sendable, Equatable {
    public let threadId: String
    public let runId: String
    public let interruptId: String
    public let reason: String
    public let responseSchema: JSONValue
    public let status: String
    public let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case threadId = "thread_id"
        case runId = "run_id"
        case interruptId = "interrupt_id"
        case reason
        case responseSchema = "response_schema"
        case status
        case expiresAt = "expires_at"
    }

    public var isExpired: Bool {
        guard let date = JSONCoding.parseDate(expiresAt) else { return false }
        return date <= Date()
    }

    /// Supported `decision` enum values extracted from `response_schema.properties.decision.enum`.
    public var supportedDecisions: [String] {
        responseSchema["properties"]?["decision"]?["enum"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }
}

public struct CheckpointInfo: Decodable, Sendable, Equatable {
    public let checkpointId: String
    public let throughSeqId: Int64
    public let schemaVersion: String
    public let createdAt: String

    enum CodingKeys: String, CodingKey {
        case checkpointId = "checkpoint_id"
        case throughSeqId = "through_seq_id"
        case schemaVersion = "schema_version"
        case createdAt = "created_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.checkpointId = try c.decode(String.self, forKey: .checkpointId)
        self.throughSeqId = try DurableCursor.parse(try c.decode(String.self, forKey: .throughSeqId), allowZero: true)
        self.schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        self.createdAt = try c.decode(String.self, forKey: .createdAt)
    }
}

public struct CheckpointListResponse: Decodable, Sendable, Equatable {
    public let checkpoints: [CheckpointInfo]
}

public struct ReplayRequest: Encodable, Sendable, Equatable {
    public let afterSeq: String?
    public let throughSeq: String?
    public let limit: Int?
    public let allowArchive: Bool?

    public init(
        afterSeq: Int64? = nil,
        throughSeq: Int64? = nil,
        limit: Int? = nil,
        allowArchive: Bool? = nil
    ) throws {
        if let afterSeq, afterSeq < 0 { throw DurableError.invalidRequest("after_seq must be >= 0") }
        if let throughSeq, throughSeq < 0 { throw DurableError.invalidRequest("through_seq must be >= 0") }
        if let limit, !(1...256).contains(limit) {
            throw DurableError.invalidRequest("replay limit must be in 1..256")
        }
        self.afterSeq = afterSeq.map(DurableCursor.format)
        self.throughSeq = throughSeq.map(DurableCursor.format)
        self.limit = limit
        self.allowArchive = allowArchive
    }

    enum CodingKeys: String, CodingKey {
        case afterSeq = "after_seq"
        case throughSeq = "through_seq"
        case limit
        case allowArchive = "allow_archive"
    }
}

public struct ReplayResponse: Decodable, Sendable, Equatable {
    public let throughSeq: Int64
    public let nextAfterSeq: Int64
    public let hasMore: Bool
    public let events: [DurableDeliveryFrame]
    public let threadGeneration: String

    enum CodingKeys: String, CodingKey {
        case throughSeq = "through_seq"
        case nextAfterSeq = "next_after_seq"
        case hasMore = "has_more"
        case events
        case threadGeneration = "thread_generation"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.throughSeq = try DurableCursor.parse(try c.decode(String.self, forKey: .throughSeq), allowZero: true)
        self.nextAfterSeq = try DurableCursor.parse(try c.decode(String.self, forKey: .nextAfterSeq), allowZero: true)
        self.hasMore = try c.decode(Bool.self, forKey: .hasMore)
        self.events = try c.decode([DurableDeliveryFrame].self, forKey: .events)
        self.threadGeneration = try c.decode(String.self, forKey: .threadGeneration)
    }
}

public struct ToolManifest: Decodable, Sendable, Equatable {
    public let name: String
    public let version: String
    public let productCode: String?
    public let description: String
    public let executionTarget: String
    public let sideEffectClass: String?
    public let permissionScopes: [String]?
    public let idempotencyPolicy: String?
    public let timeoutMs: Int?
    public let parameters: JSONValue?
    public let resultSchema: JSONValue?

    enum CodingKeys: String, CodingKey {
        case name
        case version
        case productCode = "product_code"
        case description
        case executionTarget = "execution_target"
        case sideEffectClass = "side_effect_class"
        case permissionScopes = "permission_scopes"
        case idempotencyPolicy = "idempotency_policy"
        case timeoutMs = "timeout_ms"
        case parameters
        case resultSchema = "result_schema"
    }

    public var isFrontendTool: Bool {
        executionTarget == "frontend"
    }

    /// AG-UI 1.0 `Tool` declaration for `RunAgentInput.tools`.
    public func toAGUIToolDeclaration() -> JSONValue {
        var obj: [String: JSONValue] = [
            "name": .string(name),
            "description": .string(description),
        ]
        if let parameters {
            obj["parameters"] = parameters
        }
        return .object(obj)
    }
}

public struct ToolCatalogResponse: Decodable, Sendable, Equatable {
    public let tools: [ToolManifest]
}

public struct CapabilitiesResponse: Decodable, Sendable, Equatable {
    public let productCode: String
    public let protocolVersion: String
    public let deliveryProfile: String
    public let schemaDigest: String
    public let bindings: [String]
    public let capabilities: [String]

    enum CodingKeys: String, CodingKey {
        case productCode = "product_code"
        case protocolVersion = "protocol_version"
        case deliveryProfile = "delivery_profile"
        case schemaDigest = "schema_digest"
        case bindings
        case capabilities
    }

    public var isSchemaDigestCompatible: Bool {
        schemaDigest == DurableProtocol.pinnedSchemaDigest
    }

    public var supportsAsk: Bool {
        capabilities.contains("aidrobe.ask")
    }

    /// New Ask runs publish the committed answer as replayable text events.
    /// This is a writer capability and may be disabled independently of the reader.
    public var supportsCanonicalAnswerStream: Bool {
        capabilities.contains("aidrobe.canonical_answer_stream/1")
    }

    /// The server can safely hydrate historical reference-backed answers.
    /// This remains advertised when new canonical writes are rolled back.
    public var supportsCanonicalAnswerReader: Bool {
        capabilities.contains("aidrobe.canonical_answer_reader/1")
    }

    public var supportsAskHistoryBinding: Bool {
        capabilities.contains("aidrobe.ask_history_binding/1")
    }

    public var supportsAskTextMaterials: Bool {
        capabilities.contains("aidrobe.ask_text_materials/1")
    }

    public var supportsAskPDFText: Bool {
        supportsAskTextMaterials && capabilities.contains("aidrobe.ask_pdf_text/1")
    }

    public var supportsAskPDFOCR: Bool {
        supportsAskPDFText && capabilities.contains("aidrobe.ask_pdf_ocr/1")
    }

    public var supportsAskDOCXText: Bool {
        supportsAskTextMaterials && capabilities.contains("aidrobe.ask_docx_text/1")
    }

    public var supportsAskMaterialScope: Bool {
        supportsAskTextMaterials && capabilities.contains("aidrobe.ask_material_scope/1")
    }

    public var supportsAskMaterialLifecycle: Bool {
        supportsAskMaterialScope && capabilities.contains("aidrobe.ask_material_lifecycle/1")
    }

    public var supportsAskImageMaterials: Bool {
        supportsAskTextMaterials && capabilities.contains("aidrobe.ask_image_materials/1")
    }

    public var supportsAskMultiImageMaterials: Bool {
        supportsAskImageMaterials && capabilities.contains("aidrobe.ask_multi_image_materials/1")
    }

    public var supportsObserveImport: Bool {
        capabilities.contains("observe.import")
    }

    public var supportsObserveTryOn: Bool {
        capabilities.contains("observe.tryon")
    }

    public var supportsDurableProtobuf: Bool {
        bindings.contains(DurableProtocol.durableProtoMediaType)
    }

    public var supportsStandardProtobuf: Bool {
        bindings.contains(DurableProtocol.standardProtoMediaType)
    }

    public func requireCompatibleSchema() throws {
        guard isSchemaDigestCompatible else {
            throw DurableError.schemaDigestMismatch(
                expected: DurableProtocol.pinnedSchemaDigest,
                actual: schemaDigest
            )
        }
        guard AGUICompatibility.acceptsPeerVersion(protocolVersion) else {
            throw DurableError.incompatibleProtocolVersion(protocolVersion)
        }
    }
}

// MARK: - Stream Handles

public struct DurableSubscriptionStream: Sendable {
    public let threadGeneration: String
    public let binding: DurableStreamBinding
    public let frames: AsyncThrowingStream<DurableDeliveryFrame, any Error>
}

public struct StandardAgentStream: Sendable {
    public let binding: StandardStreamBinding
    public let events: AsyncThrowingStream<JSONValue, any Error>
}

// MARK: - Durable HTTP + Stream API Client

/// Implements all 13 operations in `contracts/durable-profile/api.openapi.yaml`,
/// reusing `APIClient`'s authentication, dev `X-User-Id`, session generation checks,
/// and single-flight 401 token refresh.
public struct DurableAPIClient: Sendable {
    public enum SubscriptionAcceptPreference: Sendable, Equatable {
        /// Prefers Durable Protobuf with SSE fallback (matches native SwiftUI target).
        case preferProtobuf
        /// Explicitly requests Durable SSE (`text/event-stream`).
        case sseOnly
        /// Explicitly requests Durable Protobuf only.
        case protobufOnly

        var headerValue: String {
            switch self {
            case .preferProtobuf:
                "\(DurableProtocol.durableProtoMediaType), \(DurableProtocol.sseMediaType);q=0.9"
            case .sseOnly:
                DurableProtocol.sseMediaType
            case .protobufOnly:
                DurableProtocol.durableProtoMediaType
            }
        }
    }

    public enum StandardAcceptPreference: Sendable, Equatable {
        case sseOnly
        case preferProtobuf

        var headerValue: String {
            switch self {
            case .sseOnly:
                DurableProtocol.sseMediaType
            case .preferProtobuf:
                "\(DurableProtocol.standardProtoMediaType), \(DurableProtocol.sseMediaType);q=0.9"
            }
        }
    }

    public let api: APIClient
    public let streamingTransport: any HTTPStreamingTransport

    public init(
        api: APIClient,
        streamingTransport: any HTTPStreamingTransport = URLSessionStreamingTransport()
    ) {
        self.api = api
        self.streamingTransport = streamingTransport
    }

    // 1. GET /platform/v1/products/{code}/capabilities
    public func getCapabilities(productCode: String = DurableProtocol.productCode) async throws -> CapabilitiesResponse {
        let encoded = try DurableIdentifier.encodePathSegment(productCode)
        let request = try makeJSONRequest(method: "GET", path: "/platform/v1/products/\(encoded)/capabilities")
        return try await sendJSON(request, expectedStatus: 200)
    }

    public func getAskHistoryBinding(conversationId: String) async throws -> AskHistoryBinding {
        guard UUID(uuidString: conversationId) != nil else {
            throw DurableError.invalidRequest("Expected an Ask conversation UUID")
        }
        let encoded = try DurableIdentifier.encodePathSegment(conversationId)
        let request = try makeJSONRequest(
            method: "GET", path: "/platform/v1/aidrobe/conversations/\(encoded)/binding",
            headers: ["Cache-Control": "no-cache"]
        )
        let binding: AskHistoryBinding = try await sendJSON(request, expectedStatus: 200)
        try DurableIdentifier.validate(binding.threadId)
        try DurableIdentifier.validate(binding.runId)
        guard UUID(uuidString: binding.threadGeneration) != nil, UUID(uuidString: binding.answerId) != nil else {
            throw DurableError.protocolViolation("Invalid Ask history binding")
        }
        return binding
    }

    public func getAskMaterialScope(threadId: String) async throws -> AskMaterialScopeSummary {
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        let request = try makeJSONRequest(
            method: "GET", path: "/platform/v1/aidrobe/threads/\(encoded)/materials",
            headers: ["Cache-Control": "no-cache"]
        )
        let summary: AskMaterialScopeSummary = try await sendJSON(request, expectedStatus: 200)
        try summary.validate()
        return summary
    }

    public func listAskMaterialHistory(
        threadId: String, beforeRunID: String? = nil
    ) async throws -> AskMaterialHistoryPage {
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        var query: [URLQueryItem] = []
        if let beforeRunID {
            try DurableIdentifier.validate(beforeRunID)
            query.append(URLQueryItem(name: "before_run_id", value: beforeRunID))
        }
        let url = try buildURL(path: "/platform/v1/aidrobe/threads/\(encoded)/materials/history", query: query)
        let request = try makeJSONRequest(
            method: "GET", rawPathOrURL: url.absoluteString, headers: ["Cache-Control": "no-cache"]
        )
        let page: AskMaterialHistoryPage = try await sendJSON(request, expectedStatus: 200)
        try page.validate()
        return page
    }

    public func revokeAskMaterial(
        threadId: String, inputRunID: String, threadGeneration: String
    ) async throws -> AskMaterialRevocationReceipt {
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        try DurableIdentifier.validate(inputRunID)
        guard UUID(uuidString: threadGeneration) != nil else {
            throw DurableError.invalidRequest("Thread generation required")
        }
        let request = try makeRawJSONRequest(
            method: "POST", path: "/platform/v1/aidrobe/threads/\(encoded)/materials/revoke",
            jsonBody: .object(["input_run_id": .string(inputRunID)]),
            headers: ["X-Durable-Thread-Generation": threadGeneration]
        )
        let receipt: AskMaterialRevocationReceipt = try await sendJSON(request, expectedStatus: 200)
        try receipt.validate(expected: inputRunID)
        return receipt
    }

    // 2. GET /platform/v1/tools
    public func listTools() async throws -> ToolCatalogResponse {
        let request = try makeJSONRequest(method: "GET", path: "/platform/v1/tools")
        return try await sendJSON(request, expectedStatus: 200)
    }

    // 3. POST /platform/v1/threads
    public func createThread(
        threadId: String? = nil,
        productCode: String? = nil
    ) async throws -> ThreadInfo {
        let body = try ThreadCreateRequest(threadId: threadId, productCode: productCode)
        let request = try makeJSONRequest(method: "POST", path: "/platform/v1/threads", body: body)
        return try await sendJSON(request, expectedStatus: 201)
    }

    // 4. GET /platform/v1/threads/{thread_id}
    public func getThread(threadId: String) async throws -> ThreadInfo {
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        let request = try makeJSONRequest(method: "GET", path: "/platform/v1/threads/\(encoded)")
        return try await sendJSON(request, expectedStatus: 200)
    }

    // 5. POST /platform/v1/threads/{thread_id}/runs
    public func acceptRun(
        threadId: String,
        body: JSONValue,
        idempotencyKey: String,
        ifMatch: String? = nil,
        threadGeneration: String? = nil
    ) async throws -> AcceptedRunResponse {
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        try DurableIdentifier.validateIdempotencyKey(idempotencyKey)
        if let ifMatch {
            _ = try DurableETag.parse(ifMatch)
        }
        var headers: [String: String] = ["Idempotency-Key": idempotencyKey]
        if let ifMatch { headers["If-Match"] = ifMatch }
        if let threadGeneration { headers["X-Durable-Thread-Generation"] = threadGeneration }
        let request = try makeRawJSONRequest(
            method: "POST",
            path: "/platform/v1/threads/\(encoded)/runs",
            jsonBody: body,
            headers: headers
        )
        return try await sendJSON(request, expectedStatus: 202)
    }

    public func acceptRun(
        threadId: String,
        request payload: DurableRunRequest,
        idempotencyKey: String,
        ifMatch: String? = nil,
        threadGeneration: String? = nil
    ) async throws -> AcceptedRunResponse {
        if let ifMatch, let conditions = payload.execution?.domainPreconditions, !conditions.isEmpty {
            let parsed = try DurableETag.parse(ifMatch)
            guard conditions.count == 1, conditions[0].expectedRevision == parsed else {
                throw DurableError.invalidRequest("If-Match must agree with execution.domain_preconditions")
            }
        }
        if payload.execution?.observe != nil {
            let messagesEmpty = payload.input["messages"]?.arrayValue?.isEmpty == true
            guard messagesEmpty,
                  ifMatch == nil,
                  payload.execution?.domainPreconditions == nil,
                  payload.input["tools"] == nil,
                  payload.input["resume"] == nil else {
                throw DurableError.invalidRequest("observe runs require empty messages and no tools/resume/preconditions")
            }
        }
        return try await acceptRun(
            threadId: threadId,
            body: try payload.toJSON(),
            idempotencyKey: idempotencyKey,
            ifMatch: ifMatch,
            threadGeneration: threadGeneration
        )
    }

    // 6. GET /platform/v1/threads/{thread_id}/events
    public func subscribeThread(
        threadId: String,
        afterSeq: Int64,
        useLastEventIDHeader: Bool = false,
        threadGeneration: String? = nil,
        preference: SubscriptionAcceptPreference = .preferProtobuf
    ) async throws -> DurableSubscriptionStream {
        guard afterSeq >= 0 else {
            throw DurableError.invalidRequest("after_seq must be >= 0")
        }
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        let cursorText = DurableCursor.format(afterSeq)
        let query = useLastEventIDHeader ? [] : [URLQueryItem(name: "after_seq", value: cursorText)]
        var headers: [String: String] = [
            "Accept": preference.headerValue,
            "X-AGUI-Delivery-Profile": DurableProtocol.deliveryProfile,
        ]
        if useLastEventIDHeader {
            headers["Last-Event-ID"] = cursorText
        }
        if let threadGeneration {
            headers["X-Durable-Thread-Generation"] = threadGeneration
        }

        let request = try makeStreamRequest(
            method: "GET",
            path: "/platform/v1/threads/\(encoded)/events",
            query: query,
            headers: headers
        )
        let (byteStream, response) = try await openAuthorizedStream(request)

        guard response.statusCode == 200 else {
            let body = try await drainStream(byteStream)
            throw DurableError.classify(status: response.statusCode, body: body, headers: response.allHeaderFields)
        }

        if let profile = response.value(forHTTPHeaderField: "X-AGUI-Delivery-Profile"),
           profile != DurableProtocol.deliveryProfile {
            throw DurableError.protocolViolation("unsupported delivery profile header: \(profile)")
        }
        if let digest = response.value(forHTTPHeaderField: "X-AGUI-Schema-Digest"),
           digest != DurableProtocol.pinnedSchemaDigest {
            throw DurableError.schemaDigestMismatch(
                expected: DurableProtocol.pinnedSchemaDigest,
                actual: digest
            )
        }
        guard let connGeneration = response.value(forHTTPHeaderField: "X-Durable-Thread-Generation"),
              !connGeneration.isEmpty else {
            throw DurableError.protocolViolation("subscription response missing X-Durable-Thread-Generation header")
        }

        let binding = try DurableStreamBinding.from(contentType: response.value(forHTTPHeaderField: "Content-Type"))
        let frames = AsyncThrowingStream<DurableDeliveryFrame, any Error> { continuation in
            let task = Task {
                do {
                    switch binding {
                    case .sse:
                        var decoder = DurableSSEDecoder()
                        for try await chunk in byteStream {
                            for frame in try decoder.push(chunk) {
                                continuation.yield(frame)
                            }
                        }
                        for frame in try decoder.finish() {
                            continuation.yield(frame)
                        }
                    case .protobuf:
                        var decoder = DurableProtobufDecoder()
                        for try await chunk in byteStream {
                            for frame in try decoder.push(chunk) {
                                continuation.yield(frame)
                            }
                        }
                        try decoder.finish()
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let urlError as URLError {
                    continuation.finish(throwing: DurableError.network(urlError.code))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }

        return DurableSubscriptionStream(
            threadGeneration: connGeneration,
            binding: binding,
            frames: frames
        )
    }

    // 7. GET /platform/v1/threads/{thread_id}/snapshot (or server-returned `snapshot_url`)
    public func getSnapshot(threadId: String) async throws -> ThreadSnapshotResponse {
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        return try await getSnapshot(urlPath: "/platform/v1/threads/\(encoded)/snapshot")
    }

    public func getSnapshot(urlPath: String) async throws -> ThreadSnapshotResponse {
        let request = try makeJSONRequest(method: "GET", rawPathOrURL: urlPath)
        return try await sendJSON(request, expectedStatus: 200)
    }

    // 8. POST /platform/v1/threads/{thread_id}/replay
    public func replayThread(
        threadId: String,
        request payload: ReplayRequest,
        threadGeneration: String? = nil
    ) async throws -> ReplayResponse {
        let encoded = try DurableIdentifier.encodePathSegment(threadId)
        var headers: [String: String] = [:]
        if let threadGeneration { headers["X-Durable-Thread-Generation"] = threadGeneration }
        let request = try makeJSONRequest(
            method: "POST",
            path: "/platform/v1/threads/\(encoded)/replay",
            body: payload,
            headers: headers
        )
        return try await sendJSON(request, expectedStatus: 200)
    }

    // 9. GET /platform/v1/runs/{run_id}
    public func getRun(runId: String) async throws -> RunStatusInfo {
        let encoded = try DurableIdentifier.encodePathSegment(runId)
        let request = try makeJSONRequest(method: "GET", path: "/platform/v1/runs/\(encoded)")
        return try await sendJSON(request, expectedStatus: 200)
    }

    // 10. POST /platform/v1/runs/{run_id}/cancel
    public func cancelRun(runId: String, threadGeneration: String? = nil) async throws -> RunStatusInfo {
        let encoded = try DurableIdentifier.encodePathSegment(runId)
        var headers: [String: String] = [:]
        if let threadGeneration { headers["X-Durable-Thread-Generation"] = threadGeneration }
        let request = try makeJSONRequest(
            method: "POST",
            path: "/platform/v1/runs/\(encoded)/cancel",
            headers: headers
        )
        return try await sendJSON(request, expectedStatus: 202)
    }

    // 11. GET /platform/v1/runs/{run_id}/checkpoints
    public func listCheckpoints(runId: String) async throws -> [CheckpointInfo] {
        let encoded = try DurableIdentifier.encodePathSegment(runId)
        let request = try makeJSONRequest(method: "GET", path: "/platform/v1/runs/\(encoded)/checkpoints")
        let response: CheckpointListResponse = try await sendJSON(request, expectedStatus: 200)
        return response.checkpoints
    }

    // 12. GET /platform/v1/interrupts/{interrupt_id}
    public func getInterrupt(interruptId: String) async throws -> InterruptInfo {
        let encoded = try DurableIdentifier.encodePathSegment(interruptId)
        let request = try makeJSONRequest(method: "GET", path: "/platform/v1/interrupts/\(encoded)")
        return try await sendJSON(request, expectedStatus: 200)
    }

    // 13. POST /agui/v1/agent (Standard AG-UI 1.0 stream: SSE or Protobuf)
    public func runStandardAgent(
        input: JSONValue,
        preference: StandardAcceptPreference = .preferProtobuf
    ) async throws -> StandardAgentStream {
        let sanitized = try AGUICompatibility.sanitizeRunAgentInput(input)
        let bodyData = try sanitized.encodedData()
        let request = try makeStreamRequest(
            method: "POST",
            path: "/agui/v1/agent",
            body: bodyData,
            headers: [
                "Accept": preference.headerValue,
                "Content-Type": "application/json",
            ]
        )
        let (byteStream, response) = try await openAuthorizedStream(request)

        guard response.statusCode == 200 else {
            let body = try await drainStream(byteStream)
            throw DurableError.classify(status: response.statusCode, body: body, headers: response.allHeaderFields)
        }

        let binding = try StandardStreamBinding.from(contentType: response.value(forHTTPHeaderField: "Content-Type"))
        let events = AsyncThrowingStream<JSONValue, any Error> { continuation in
            let task = Task {
                do {
                    switch binding {
                    case .sse:
                        var decoder = StandardSSEDecoder()
                        for try await chunk in byteStream {
                            for event in try decoder.push(chunk) {
                                continuation.yield(event)
                            }
                        }
                        for event in try decoder.finish() {
                            continuation.yield(event)
                        }
                    case .protobuf:
                        var decoder = StandardProtobufDecoder()
                        for try await chunk in byteStream {
                            for event in try decoder.push(chunk) {
                                continuation.yield(event)
                            }
                        }
                        try decoder.finish()
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let urlError as URLError {
                    continuation.finish(throwing: DurableError.network(urlError.code))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }

        return StandardAgentStream(binding: binding, events: events)
    }

    // MARK: - Internal HTTP Helpers

    private func buildURL(path: String, query: [URLQueryItem] = []) throws -> URL {
        // Preserve already-encoded opaque path segments (e.g., `~...`) without double-escaping.
        let baseString = api.apiBaseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        guard var components = URLComponents(string: baseString + normalizedPath) else {
            throw DurableError.invalidRequest("invalid URL path: \(path)")
        }
        if !query.isEmpty {
            components.queryItems = query
            if let encodedQuery = components.percentEncodedQuery {
                components.percentEncodedQuery = encodedQuery.replacingOccurrences(of: "+", with: "%2B")
            }
        }
        guard let url = components.url else {
            throw DurableError.invalidRequest("failed to build URL for path: \(path)")
        }
        return url
    }

    private func resolveURL(_ rawPathOrURL: String) throws -> URL {
        if rawPathOrURL.hasPrefix("http://") || rawPathOrURL.hasPrefix("https://") {
            guard let url = URL(string: rawPathOrURL) else {
                throw DurableError.invalidRequest("invalid URL: \(rawPathOrURL)")
            }
            return url
        }
        return try buildURL(path: rawPathOrURL)
    }

    private func makeJSONRequest(
        method: String,
        path: String,
        headers: [String: String] = [:]
    ) throws -> URLRequest {
        try makeJSONRequest(method: method, rawPathOrURL: path, headers: headers)
    }

    private func makeJSONRequest(
        method: String,
        rawPathOrURL: String,
        headers: [String: String] = [:]
    ) throws -> URLRequest {
        var request = URLRequest(url: try resolveURL(rawPathOrURL), timeoutInterval: Endpoint<EmptyResponse>.slowTimeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        return request
    }

    private func makeJSONRequest<Body: Encodable>(
        method: String,
        path: String,
        body: Body,
        headers: [String: String] = [:]
    ) throws -> URLRequest {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(body)
        var request = try makeJSONRequest(method: method, path: path, headers: headers)
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func makeRawJSONRequest(
        method: String,
        path: String,
        jsonBody: JSONValue,
        headers: [String: String] = [:]
    ) throws -> URLRequest {
        guard !jsonBody.containsNUL else {
            throw DurableError.invalidRequest("JSON payload cannot contain NUL scalar")
        }
        let data = try jsonBody.encodedData()
        var request = try makeJSONRequest(method: method, path: path, headers: headers)
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    private func makeStreamRequest(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil,
        headers: [String: String] = [:]
    ) throws -> URLRequest {
        var request = URLRequest(url: try buildURL(path: path, query: query), timeoutInterval: 300)
        request.httpMethod = method
        request.httpBody = body
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        return request
    }

    private func sendJSON<T: Decodable>(_ request: URLRequest, expectedStatus: Int) async throws -> T {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await api.sendRaw(request)
        } catch let apiError as APIError {
            throw mapAPIError(apiError)
        } catch let urlError as URLError {
            throw DurableError.network(urlError.code)
        }

        guard response.statusCode == expectedStatus || (200..<300).contains(response.statusCode) else {
            throw DurableError.classify(status: response.statusCode, body: data, headers: response.allHeaderFields)
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch let durable as DurableError {
            throw durable
        } catch {
            throw DurableError.decoding("failed to decode \(T.self): \(error)")
        }
    }

    private func openAuthorizedStream(
        _ request: URLRequest
    ) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse) {
        do {
            return try await api.openStream(request, via: streamingTransport)
        } catch let apiError as APIError {
            throw mapAPIError(apiError)
        } catch let urlError as URLError {
            throw DurableError.network(urlError.code)
        }
    }

    private func drainStream(_ stream: AsyncThrowingStream<Data, any Error>) async throws -> Data {
        var out = Data()
        for try await chunk in stream {
            out.append(chunk)
            if out.count > 256 * 1024 { break }
        }
        return out
    }

    private func mapAPIError(_ error: APIError) -> DurableError {
        switch error {
        case let .unauthorized(deactivated):
            return .unauthorized(deactivated: deactivated)
        case let .network(code):
            return .network(code)
        case let .decoding(msg):
            return .decoding(msg)
        case let .business(code, message):
            return .http(DurableHTTPFailure(status: 200, numericCode: code, message: message))
        case let .http(status, code, message, _):
            return .http(DurableHTTPFailure(status: status, numericCode: code, message: message ?? ""))
        }
    }
}
