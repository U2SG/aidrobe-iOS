import CryptoKit
import Foundation

// MARK: - Scope & Persisted Thread Record

/// Isolation key binding every persisted cursor, snapshot, and receipt to one
/// server, authenticated account, product, and Thread.
public struct DurableThreadScope: Codable, Sendable, Equatable, Hashable {
    public let serverURL: String
    public let accountId: String
    public let productCode: String
    public let threadId: String

    public init(
        serverURL: URL,
        accountId: String,
        productCode: String = DurableProtocol.productCode,
        threadId: String
    ) {
        self.serverURL = serverURL.absoluteString
        self.accountId = accountId
        self.productCode = productCode
        self.threadId = threadId
    }

    public init(
        serverURLString: String,
        accountId: String,
        productCode: String = DurableProtocol.productCode,
        threadId: String
    ) {
        self.serverURL = serverURLString
        self.accountId = accountId
        self.productCode = productCode
        self.threadId = threadId
    }

    public var storageKey: String {
        let raw = "\(serverURL)|\(accountId)|\(productCode)|\(threadId)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Persisted mapping from a business `ask_conversation` ID to its backing Durable Thread identity.
/// Prevents Ask history reopen or app relaunch from using a business conversation UUID as a Durable `thread_id`.
public struct DurableConversationThreadBinding: Codable, Sendable, Equatable {
    public let serverURL: String
    public let accountId: String
    public let productCode: String
    public let conversationId: String
    public let threadId: String
    public let threadGeneration: String?
    public let updatedAt: Date

    public init(
        serverURL: String,
        accountId: String,
        productCode: String = DurableProtocol.productCode,
        conversationId: String,
        threadId: String,
        threadGeneration: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.serverURL = serverURL
        self.accountId = accountId
        self.productCode = productCode
        self.conversationId = conversationId
        self.threadId = threadId
        self.threadGeneration = threadGeneration
        self.updatedAt = updatedAt
    }

    public static func storageKey(
        serverURL: String,
        accountId: String,
        productCode: String = DurableProtocol.productCode,
        conversationId: String
    ) -> String {
        let raw = "conversation|\(serverURL)|\(accountId)|\(productCode)|\(conversationId)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return "binding-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    public var storageKey: String {
        Self.storageKey(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
    }
}

/// Recorded execution outcome of a frontend tool call, keyed by `(threadGeneration, toolCallId)`.
public struct FrontendToolReceiptRecord: Codable, Sendable, Equatable {
    public let threadGeneration: String
    public let previousRunId: String
    public let toolCallId: String
    public let toolCallName: String
    public let argumentsJSON: String
    public let messageId: String
    public let content: String
    public let error: String?
    public let submitted: Bool

    public init(
        threadGeneration: String,
        previousRunId: String,
        toolCallId: String,
        toolCallName: String,
        argumentsJSON: String,
        messageId: String = UUID().uuidString,
        content: String,
        error: String? = nil,
        submitted: Bool = false
    ) {
        self.threadGeneration = threadGeneration
        self.previousRunId = previousRunId
        self.toolCallId = toolCallId
        self.toolCallName = toolCallName
        self.argumentsJSON = argumentsJSON
        self.messageId = messageId
        self.content = content
        self.error = error
        self.submitted = submitted
    }

    public var dedupeKey: String {
        "\(threadGeneration)|\(toolCallId)"
    }
}

/// Persisted in-flight run intent so a lost initial HTTP 202 response can safely
/// reuse the exact same `Idempotency-Key`, `runId`, and precondition.
public struct PendingRunIntent: Codable, Sendable, Equatable {
    public let threadGeneration: String?
    public let idempotencyKey: String
    public let runId: String
    public let requestBody: JSONValue
    public let ifMatch: String?

    public init(
        threadGeneration: String?,
        idempotencyKey: String,
        runId: String,
        requestBody: JSONValue,
        ifMatch: String?
    ) {
        self.threadGeneration = threadGeneration
        self.idempotencyKey = idempotencyKey
        self.runId = runId
        self.requestBody = requestBody
        self.ifMatch = ifMatch
    }
}

/// Single versioned atomic record holding cursor, generation, projection, and device receipts.
public struct PersistedThreadRecord: Codable, Sendable, Equatable {
    public static let currentStorageVersion = 2

    public var storageVersion: Int
    public var scope: DurableThreadScope
    public var threadGeneration: String?
    public var appliedSeq: Int64
    public var projection: ThreadProjectionState
    public var handledToolCalls: [String: FrontendToolReceiptRecord]
    public var pendingRunIntent: PendingRunIntent?

    public init(
        storageVersion: Int = PersistedThreadRecord.currentStorageVersion,
        scope: DurableThreadScope,
        threadGeneration: String? = nil,
        appliedSeq: Int64 = 0,
        projection: ThreadProjectionState = .empty,
        handledToolCalls: [String: FrontendToolReceiptRecord] = [:],
        pendingRunIntent: PendingRunIntent? = nil
    ) {
        self.storageVersion = storageVersion
        self.scope = scope
        self.threadGeneration = threadGeneration
        self.appliedSeq = appliedSeq
        self.projection = projection
        self.handledToolCalls = handledToolCalls
        self.pendingRunIntent = pendingRunIntent
    }

    /// Legacy storage with a nonzero cursor but no `threadGeneration` MUST install a
    /// server snapshot before subscribing or sending commands.
    public var requiresLegacySnapshotResync: Bool {
        appliedSeq > 0 && (threadGeneration?.isEmpty ?? true)
    }

    enum CodingKeys: String, CodingKey {
        case storageVersion = "storage_version"
        case scope
        case threadGeneration = "thread_generation"
        case appliedSeq = "applied_seq"
        case projection
        case handledToolCalls = "handled_tool_calls"
        case pendingRunIntent = "pending_run_intent"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.storageVersion = try container.decodeIfPresent(Int.self, forKey: .storageVersion) ?? 1
        self.scope = try container.decode(DurableThreadScope.self, forKey: .scope)
        self.threadGeneration = try container.decodeIfPresent(String.self, forKey: .threadGeneration)
        if let seqStr = try? container.decode(String.self, forKey: .appliedSeq) {
            self.appliedSeq = try DurableCursor.parse(seqStr, allowZero: true)
        } else {
            self.appliedSeq = try container.decode(Int64.self, forKey: .appliedSeq)
        }
        self.projection = try container.decodeIfPresent(ThreadProjectionState.self, forKey: .projection) ?? .empty
        self.handledToolCalls = try container.decodeIfPresent([String: FrontendToolReceiptRecord].self, forKey: .handledToolCalls) ?? [:]
        self.pendingRunIntent = try container.decodeIfPresent(PendingRunIntent.self, forKey: .pendingRunIntent)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(storageVersion, forKey: .storageVersion)
        try container.encode(scope, forKey: .scope)
        try container.encodeIfPresent(threadGeneration, forKey: .threadGeneration)
        try container.encode(DurableCursor.format(appliedSeq), forKey: .appliedSeq)
        try container.encode(projection, forKey: .projection)
        try container.encode(handledToolCalls, forKey: .handledToolCalls)
        try container.encodeIfPresent(pendingRunIntent, forKey: .pendingRunIntent)
    }
}

/// The active Ask tab's recovery pointer, independent of a business conversation
/// ID (the first Run may be admitted long before its domain commit exists).
/// The actual HTTP retry intent and cursor remain in PersistedThreadRecord.
public struct DurableAskRecoveryRecord: Codable, Sendable, Equatable {
    public let scope: DurableThreadScope
    public let runId: String
    public let question: String
    public let previousAnswerId: String?
    public let previousMessageIds: Set<String>
    public let previousCommitId: String?
    public let createdAt: Date

    public init(scope: DurableThreadScope, runId: String, question: String,
                previousAnswerId: String?, previousMessageIds: Set<String>,
                previousCommitId: String?, createdAt: Date) {
        self.scope = scope
        self.runId = runId
        self.question = question
        self.previousAnswerId = previousAnswerId
        self.previousMessageIds = previousMessageIds
        self.previousCommitId = previousCommitId
        self.createdAt = createdAt
    }

    public static func storageKey(serverURL: String, accountId: String, productCode: String) -> String {
        let raw = "active-ask|\(serverURL)|\(accountId)|\(productCode)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return "active-ask-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    public var storageKey: String {
        Self.storageKey(serverURL: scope.serverURL, accountId: scope.accountId, productCode: scope.productCode)
    }
}

// MARK: - Transactional Storage Protocol & Implementations

public protocol DurableThreadStorage: Sendable {
    func load(scope: DurableThreadScope) async throws -> PersistedThreadRecord?
    func save(_ record: PersistedThreadRecord) async throws
    func remove(scope: DurableThreadScope) async throws
    func clear(accountId: String) async throws
    func clearAll() async throws
    func loadActiveAsk(serverURL: String, accountId: String, productCode: String) async throws -> DurableAskRecoveryRecord?
    func saveActiveAsk(_ record: DurableAskRecoveryRecord) async throws
    func removeActiveAsk(serverURL: String, accountId: String, productCode: String, expectedRunId: String?) async throws
    func loadConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws -> DurableConversationThreadBinding?
    func saveConversationBinding(_ binding: DurableConversationThreadBinding) async throws
    func removeConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws
}

public extension DurableThreadStorage {
    func loadConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws -> DurableConversationThreadBinding? {
        nil
    }

    func saveConversationBinding(_ binding: DurableConversationThreadBinding) async throws {}

    func removeConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws {}
}

/// Atomic single-file-per-thread persistent store backed by `Data.write(..., options: .atomic)`.
public actor DurableThreadFileStore: DurableThreadStorage {
    private let directory: URL

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directory = base.appending(path: "AidrobeDurableThreads", directoryHint: .isDirectory)
        }
    }

    public static let shared = DurableThreadFileStore()

    private func fileURL(for scope: DurableThreadScope) -> URL {
        directory.appending(path: "\(scope.storageKey).json")
    }

    private func activeAskURL(serverURL: String, accountId: String, productCode: String) -> URL {
        let key = DurableAskRecoveryRecord.storageKey(serverURL: serverURL, accountId: accountId, productCode: productCode)
        return directory.appending(path: "\(key).json")
    }

    public func loadActiveAsk(serverURL: String, accountId: String, productCode: String) async throws -> DurableAskRecoveryRecord? {
        let url = activeAskURL(serverURL: serverURL, accountId: accountId, productCode: productCode)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let record = try JSONDecoder().decode(DurableAskRecoveryRecord.self, from: Data(contentsOf: url))
        guard record.scope.serverURL == serverURL, record.scope.accountId == accountId,
              record.scope.productCode == productCode else { return nil }
        return record
    }

    public func saveActiveAsk(_ record: DurableAskRecoveryRecord) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(record)
        try data.write(to: activeAskURL(serverURL: record.scope.serverURL, accountId: record.scope.accountId,
                                        productCode: record.scope.productCode), options: .atomic)
    }

    public func removeActiveAsk(serverURL: String, accountId: String, productCode: String, expectedRunId: String?) async throws {
        let url = activeAskURL(serverURL: serverURL, accountId: accountId, productCode: productCode)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if let expectedRunId {
            let record = try JSONDecoder().decode(DurableAskRecoveryRecord.self, from: Data(contentsOf: url))
            guard record.runId == expectedRunId else { return }
        }
        try FileManager.default.removeItem(at: url)
    }

    private func bindingURL(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) -> URL {
        let key = DurableConversationThreadBinding.storageKey(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
        return directory.appending(path: "\(key).json")
    }

    public func load(scope: DurableThreadScope) async throws -> PersistedThreadRecord? {
        let url = fileURL(for: scope)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let record = try JSONDecoder().decode(PersistedThreadRecord.self, from: data)
        guard record.scope == scope else { return nil }
        return record
    }

    public func save(_ record: PersistedThreadRecord) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        try data.write(to: fileURL(for: record.scope), options: .atomic)
    }

    public func remove(scope: DurableThreadScope) async throws {
        let url = fileURL(for: scope)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func loadConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws -> DurableConversationThreadBinding? {
        let url = bindingURL(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
        if FileManager.default.fileExists(atPath: url.path),
           let data = try? Data(contentsOf: url),
           let binding = try? JSONDecoder().decode(DurableConversationThreadBinding.self, from: data),
           binding.serverURL == serverURL,
           binding.accountId == accountId,
           binding.productCode == productCode,
           binding.conversationId == conversationId {
            return binding
        }
        // Fallback scan for already-persisted Thread records created before explicit bindings existed.
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return nil }
        var matched: PersistedThreadRecord?
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasPrefix("binding-") {
            guard let data = try? Data(contentsOf: file),
                  let record = try? JSONDecoder().decode(PersistedThreadRecord.self, from: data),
                  record.scope.serverURL == serverURL,
                  record.scope.accountId == accountId,
                  record.scope.productCode == productCode,
                  record.projection.domainCommit?.askConversationRevision?.aggregateId == conversationId else {
                continue
            }
            if let existing = matched {
                if record.appliedSeq > existing.appliedSeq ||
                    (record.appliedSeq == existing.appliedSeq && record.scope.threadId > existing.scope.threadId) {
                    matched = record
                }
            } else {
                matched = record
            }
        }
        guard let matched else { return nil }
        return DurableConversationThreadBinding(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId,
            threadId: matched.scope.threadId,
            threadGeneration: matched.threadGeneration
        )
    }

    public func saveConversationBinding(_ binding: DurableConversationThreadBinding) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(binding)
        let url = bindingURL(
            serverURL: binding.serverURL,
            accountId: binding.accountId,
            productCode: binding.productCode,
            conversationId: binding.conversationId
        )
        try data.write(to: url, options: .atomic)
    }

    public func removeConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws {
        let url = bindingURL(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    public func clear(accountId: String) async throws {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return }
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url) else { continue }
            if url.lastPathComponent.hasPrefix("active-ask-") {
                if let record = try? JSONDecoder().decode(DurableAskRecoveryRecord.self, from: data),
                   record.scope.accountId == accountId {
                    try? FileManager.default.removeItem(at: url)
                }
            } else if url.lastPathComponent.hasPrefix("binding-") {
                if let binding = try? JSONDecoder().decode(DurableConversationThreadBinding.self, from: data),
                   binding.accountId == accountId {
                    try? FileManager.default.removeItem(at: url)
                }
            } else if let record = try? JSONDecoder().decode(PersistedThreadRecord.self, from: data),
                      record.scope.accountId == accountId {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    public func clearAll() async throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// Synchronous convenience for `AccountLocalData.clear()` on MainActor during sign-out / clear-data.
    public nonisolated static func clearDefaultDirectorySynchronously() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appending(path: "AidrobeDurableThreads", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: dir)
    }
}

/// In-memory transactional store for unit tests (supports failure injection to verify atomic rollback).
public actor InMemoryDurableThreadStore: DurableThreadStorage {
    private var records: [DurableThreadScope: Data] = [:]
    private var bindings: [String: Data] = [:]
    private var activeAsks: [String: DurableAskRecoveryRecord] = [:]
    private var failNextSave = false

    public init() {}

    public func setFailNextSave(_ shouldFail: Bool) {
        failNextSave = shouldFail
    }

    /// Injects raw JSON bytes (e.g., to test legacy pre-generation stored records).
    public func seedRawJSON(_ data: Data, for scope: DurableThreadScope) {
        records[scope] = data
    }

    public func load(scope: DurableThreadScope) async throws -> PersistedThreadRecord? {
        guard let data = records[scope] else { return nil }
        let record = try JSONDecoder().decode(PersistedThreadRecord.self, from: data)
        guard record.scope == scope else { return nil }
        return record
    }

    public func save(_ record: PersistedThreadRecord) async throws {
        if failNextSave {
            failNextSave = false
            throw DurableError.protocolViolation("injected storage write failure")
        }
        let data = try JSONEncoder().encode(record)
        records[record.scope] = data
    }

    public func remove(scope: DurableThreadScope) async throws {
        records.removeValue(forKey: scope)
    }

    public func loadConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws -> DurableConversationThreadBinding? {
        let key = DurableConversationThreadBinding.storageKey(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
        if let data = bindings[key],
           let binding = try? JSONDecoder().decode(DurableConversationThreadBinding.self, from: data),
           binding.serverURL == serverURL,
           binding.accountId == accountId,
           binding.productCode == productCode,
           binding.conversationId == conversationId {
            return binding
        }
        var matched: PersistedThreadRecord?
        for (scope, data) in records
            where scope.serverURL == serverURL && scope.accountId == accountId && scope.productCode == productCode {
            guard let record = try? JSONDecoder().decode(PersistedThreadRecord.self, from: data),
                  record.projection.domainCommit?.askConversationRevision?.aggregateId == conversationId else {
                continue
            }
            if let existing = matched {
                if record.appliedSeq > existing.appliedSeq ||
                    (record.appliedSeq == existing.appliedSeq && record.scope.threadId > existing.scope.threadId) {
                    matched = record
                }
            } else {
                matched = record
            }
        }
        guard let matched else { return nil }
        return DurableConversationThreadBinding(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId,
            threadId: matched.scope.threadId,
            threadGeneration: matched.threadGeneration
        )
    }

    public func saveConversationBinding(_ binding: DurableConversationThreadBinding) async throws {
        bindings[binding.storageKey] = try JSONEncoder().encode(binding)
    }

    public func removeConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws {
        let key = DurableConversationThreadBinding.storageKey(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
        bindings.removeValue(forKey: key)
    }

    public func loadActiveAsk(serverURL: String, accountId: String, productCode: String) async throws -> DurableAskRecoveryRecord? {
        activeAsks[DurableAskRecoveryRecord.storageKey(serverURL: serverURL, accountId: accountId, productCode: productCode)]
    }

    public func saveActiveAsk(_ record: DurableAskRecoveryRecord) async throws {
        activeAsks[record.storageKey] = record
    }

    public func removeActiveAsk(serverURL: String, accountId: String, productCode: String, expectedRunId: String?) async throws {
        let key = DurableAskRecoveryRecord.storageKey(serverURL: serverURL, accountId: accountId, productCode: productCode)
        if let expectedRunId, activeAsks[key]?.runId != expectedRunId { return }
        activeAsks.removeValue(forKey: key)
    }

    public func clear(accountId: String) async throws {
        activeAsks = activeAsks.filter { $0.value.scope.accountId != accountId }
        records = records.filter { $0.key.accountId != accountId }
        bindings = bindings.filter { _, data in
            guard let binding = try? JSONDecoder().decode(DurableConversationThreadBinding.self, from: data) else {
                return false
            }
            return binding.accountId != accountId
        }
    }

    public func clearAll() async throws {
        records.removeAll()
        bindings.removeAll()
        activeAsks.removeAll()
    }

    public var count: Int { records.count }
    public var bindingCount: Int { bindings.count }
}

// MARK: - SequenceGuard

public enum SequenceGuardDecision: Sendable, Equatable {
    /// Frame was already applied (`seq <= appliedSeq`); safely ignored.
    case deduplicated(seqId: Int64)
    /// Frame (plus any contiguous buffered frames) applied atomically.
    case applied(appliedSeqs: [Int64], latestSeq: Int64)
    /// Frame arrived ahead of `appliedSeq + 1`; stored in bounded buffer; caller should reopen from `appliedSeq`.
    case gapDetected(expectedSeq: Int64, receivedSeq: Int64, bufferedCount: Int)
    /// Connection generation does not match local generation; caller must resync via snapshot.
    case generationMismatch(expected: String, received: String)
}

/// Enforces strict per-`(account, product, thread, generation)` monotonic event application,
/// deduplication, bounded out-of-order buffering, and atomic rollback on reducer or persistence errors.
public struct ThreadSequenceGuard: Sendable {
    public let maxOutOfOrderBuffer: Int
    public private(set) var record: PersistedThreadRecord
    private var outOfOrderBuffer: [Int64: DurableDeliveryFrame] = [:]

    public init(record: PersistedThreadRecord, maxOutOfOrderBuffer: Int = 256) {
        self.record = record
        self.maxOutOfOrderBuffer = maxOutOfOrderBuffer
    }

    public var appliedSeq: Int64 { record.appliedSeq }
    public var threadGeneration: String? { record.threadGeneration }
    public var projection: ThreadProjectionState { record.projection }
    public var bufferedCount: Int { outOfOrderBuffer.count }

    /// Installs an authoritative server snapshot atomically.
    /// If `threadGeneration` changed, discards stale pending intents, device receipts, and out-of-order buffer.
    public mutating func installSnapshot(
        threadGeneration newGeneration: String,
        throughSeqId: Int64,
        projection newProjection: ThreadProjectionState,
        persist: @Sendable (PersistedThreadRecord) async throws -> Void
    ) async throws {
        let generationChanged = record.threadGeneration != nil && record.threadGeneration != newGeneration
        var candidate = record
        candidate.threadGeneration = newGeneration
        candidate.appliedSeq = throughSeqId
        candidate.projection = newProjection
        if generationChanged {
            candidate.handledToolCalls = [:]
            candidate.pendingRunIntent = nil
        }
        try await persist(candidate)
        record = candidate
        outOfOrderBuffer.removeAll()
    }

    /// Processes a single incoming `DurableDeliveryFrame` under the stream's `connectionGeneration`.
    /// On reducer, projection validation, or persistence failure, both memory state and cursor remain untouched.
    public mutating func receive(
        _ frame: DurableDeliveryFrame,
        connectionGeneration: String?,
        persist: @Sendable (PersistedThreadRecord) async throws -> Void
    ) async throws -> SequenceGuardDecision {
        guard frame.threadId == record.scope.threadId else {
            throw DurableError.protocolViolation("frame thread_id \(frame.threadId) does not match \(record.scope.threadId)")
        }
        if let expectedGen = record.threadGeneration, let connGen = connectionGeneration, expectedGen != connGen {
            return .generationMismatch(expected: expectedGen, received: connGen)
        }
        let effectiveGeneration = record.threadGeneration ?? connectionGeneration

        if frame.seqId <= record.appliedSeq {
            return .deduplicated(seqId: frame.seqId)
        }

        if frame.seqId > record.appliedSeq + 1 {
            if outOfOrderBuffer.count < maxOutOfOrderBuffer {
                outOfOrderBuffer[frame.seqId] = frame
            } else {
                // Bounded buffer full: drop buffered future frames so gap recovery starts cleanly.
                outOfOrderBuffer.removeAll()
            }
            return .gapDetected(
                expectedSeq: record.appliedSeq + 1,
                receivedSeq: frame.seqId,
                bufferedCount: outOfOrderBuffer.count
            )
        }

        // Exact next sequence (`frame.seqId == appliedSeq + 1`):
        // Apply this frame and drain any contiguous buffered frames on a copy, committing atomically.
        var workingRecord = record
        workingRecord.threadGeneration = effectiveGeneration
        var appliedSeqs: [Int64] = []

        var nextFrame: DurableDeliveryFrame? = frame
        var consumedBufferedSeqs: [Int64] = []

        while let current = nextFrame {
            workingRecord.projection = try ThreadReducer.apply(frame: current, to: workingRecord.projection)
            workingRecord.appliedSeq = current.seqId
            appliedSeqs.append(current.seqId)

            let nextExpected = workingRecord.appliedSeq + 1
            if let buffered = outOfOrderBuffer[nextExpected] {
                consumedBufferedSeqs.append(nextExpected)
                nextFrame = buffered
            } else {
                nextFrame = nil
            }
        }

        // Commit state + cursor in one atomic storage transaction; failure preserves old state & cursor.
        try await persist(workingRecord)
        record = workingRecord
        for seq in consumedBufferedSeqs {
            outOfOrderBuffer.removeValue(forKey: seq)
        }
        return .applied(appliedSeqs: appliedSeqs, latestSeq: record.appliedSeq)
    }

    public mutating func updateRecord(
        _ mutate: (inout PersistedThreadRecord) -> Void,
        persist: @Sendable (PersistedThreadRecord) async throws -> Void
    ) async throws {
        var candidate = record
        mutate(&candidate)
        try await persist(candidate)
        record = candidate
    }

    public mutating func replaceCommittedRecord(_ newRecord: PersistedThreadRecord) {
        record = newRecord
    }

    public mutating func clearOutOfOrderBuffer() {
        outOfOrderBuffer.removeAll()
    }
}
