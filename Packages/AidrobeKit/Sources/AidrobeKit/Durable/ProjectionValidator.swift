import Foundation

// MARK: - Typed Aidrobe State Projection Models

public enum DomainCommitStatus: String, Codable, Sendable, Equatable, Hashable {
    case pendingSync = "pending_sync"
    case confirmed = "confirmed"
    case reconciling = "reconciling"
    case failed = "failed"

    public var isTerminal: Bool {
        self == .confirmed || self == .failed
    }

    public var isSaved: Bool {
        self == .confirmed
    }

    /// Suppresses duplicate client-side write attempts while saving or reconciling.
    public var suppressesWrites: Bool {
        self == .pendingSync || self == .reconciling
    }

    /// Valid transitions for the same `domain_commit.id`.
    public func canTransition(to target: DomainCommitStatus) -> Bool {
        if self == target { return true }
        switch self {
        case .pendingSync:
            return target == .confirmed || target == .reconciling || target == .failed
        case .reconciling:
            return target == .confirmed || target == .failed
        case .confirmed, .failed:
            return false
        }
    }
}

public struct DomainRevision: Codable, Sendable, Equatable, Hashable {
    public let aggregateType: String
    public let aggregateId: String
    public let revision: Int64

    public init(aggregateType: String, aggregateId: String, revision: Int64) {
        self.aggregateType = aggregateType
        self.aggregateId = aggregateId
        self.revision = revision
    }

    enum CodingKeys: String, CodingKey {
        case aggregateType = "aggregate_type"
        case aggregateId = "aggregate_id"
        case revision
    }
}

public struct DomainCommitProjection: Codable, Sendable, Equatable, Hashable {
    public let id: String
    public let status: DomainCommitStatus
    public let domainRevisions: [DomainRevision]

    public init(id: String, status: DomainCommitStatus, domainRevisions: [DomainRevision]) {
        self.id = id
        self.status = status
        self.domainRevisions = domainRevisions
    }

    enum CodingKeys: String, CodingKey {
        case id
        case status
        case domainRevisions = "domain_revisions"
    }

    /// Returns the authoritative `ask_conversation` aggregate revision if present.
    public var askConversationRevision: DomainRevision? {
        domainRevisions.first { $0.aggregateType == "ask_conversation" }
    }
}

public struct AidrobeDomainProjection: Codable, Sendable, Equatable, Hashable {
    public let itemIds: [String]
    public let answerId: String?

    public init(itemIds: [String] = [], answerId: String? = nil) {
        self.itemIds = itemIds
        self.answerId = answerId
    }

    enum CodingKeys: String, CodingKey {
        case itemIds = "item_ids"
        case answerId = "answer_id"
    }
}

public struct AidrobeStateProjection: Sendable, Equatable, Hashable {
    public let projectionVersion: Int64
    public let domainCommit: DomainCommitProjection?
    public let aidrobe: AidrobeDomainProjection

    public init(
        projectionVersion: Int64 = DurableProtocol.projectionVersion,
        domainCommit: DomainCommitProjection? = nil,
        aidrobe: AidrobeDomainProjection = AidrobeDomainProjection()
    ) {
        self.projectionVersion = projectionVersion
        self.domainCommit = domainCommit
        self.aidrobe = aidrobe
    }

    public static let empty = AidrobeStateProjection()

    public func toJSON() -> JSONValue {
        var durableObj: [String: JSONValue] = [
            "projection_version": .int(projectionVersion),
        ]
        if let commit = domainCommit {
            let revs: [JSONValue] = commit.domainRevisions.map { rev in
                .object([
                    "aggregate_type": .string(rev.aggregateType),
                    "aggregate_id": .string(rev.aggregateId),
                    "revision": .int(rev.revision),
                ])
            }
            durableObj["domain_commit"] = .object([
                "id": .string(commit.id),
                "status": .string(commit.status.rawValue),
                "domain_revisions": .array(revs),
            ])
        }
        var aidrobeObj: [String: JSONValue] = [
            "item_ids": .array(aidrobe.itemIds.map(JSONValue.string)),
        ]
        if let answerId = aidrobe.answerId {
            aidrobeObj["answer_id"] = .string(answerId)
        }
        return .object([
            "com.example.durable": .object(durableObj),
            "aidrobe": .object(aidrobeObj),
        ])
    }
}

// MARK: - Strict Schema & Transition Validator

/// Validates `state_projection` against `contracts/projections/aidrobe.schema.json`,
/// `domain_commit_status.schema.json`, and Durable Agent OS state-transition invariants.
public enum ProjectionValidator {
    private static let allowedRootKeys: Set<String> = ["com.example.durable", "aidrobe"]
    private static let allowedDurableKeys: Set<String> = ["projection_version", "domain_commit"]
    private static let allowedCommitKeys: Set<String> = ["id", "status", "domain_revisions"]
    private static let allowedRevisionKeys: Set<String> = ["aggregate_type", "aggregate_id", "revision"]
    private static let allowedAidrobeKeys: Set<String> = ["item_ids", "answer_id"]

    /// Validates a `JSONValue` against the pinned Aidrobe state projection schema.
    /// When `partial` is true, missing required keys are tolerated during intermediate
    /// atomic RFC 6902 steps while type, enum, bounds and `additionalProperties: false`
    /// restrictions remain enforced.
    @discardableResult
    public static func validate(_ value: JSONValue, partial: Bool = false) throws -> AidrobeStateProjection {
        guard case let .object(root) = value else {
            throw DurableError.projectionInvalid("state_projection must be an object")
        }
        let unknownRoot = Set(root.keys).subtracting(allowedRootKeys)
        guard unknownRoot.isEmpty else {
            throw DurableError.projectionInvalid("unexpected root keys in state_projection: \(unknownRoot.sorted())")
        }

        // 1. Validate `com.example.durable`
        var version: Int64 = DurableProtocol.projectionVersion
        var commit: DomainCommitProjection?
        if let durableValue = root["com.example.durable"] {
            guard case let .object(durable) = durableValue else {
                throw DurableError.projectionInvalid("com.example.durable must be an object")
            }
            let unknownDurable = Set(durable.keys).subtracting(allowedDurableKeys)
            guard unknownDurable.isEmpty else {
                throw DurableError.projectionInvalid("unexpected keys in com.example.durable")
            }
            if let versionVal = durable["projection_version"] {
                guard let v = versionVal.int64Value, v == DurableProtocol.projectionVersion else {
                    throw DurableError.projectionInvalid("projection_version must be 1")
                }
                version = v
            } else if !partial {
                throw DurableError.projectionInvalid("com.example.durable missing projection_version")
            }
            if let commitVal = durable["domain_commit"] {
                commit = try validateDomainCommit(commitVal, partial: partial)
            }
        } else if !partial {
            throw DurableError.projectionInvalid("state_projection missing com.example.durable")
        }

        // 2. Validate `aidrobe`
        var itemIds: [String] = []
        var answerId: String?
        if let aidrobeValue = root["aidrobe"] {
            guard case let .object(aidrobe) = aidrobeValue else {
                throw DurableError.projectionInvalid("aidrobe projection must be an object")
            }
            let unknownAidrobe = Set(aidrobe.keys).subtracting(allowedAidrobeKeys)
            guard unknownAidrobe.isEmpty else {
                throw DurableError.projectionInvalid("unexpected keys in aidrobe projection")
            }
            if let itemsVal = aidrobe["item_ids"] {
                guard case let .array(arr) = itemsVal else {
                    throw DurableError.projectionInvalid("aidrobe.item_ids must be an array")
                }
                for entry in arr {
                    guard let id = entry.stringValue, !id.isEmpty, id.utf8.count <= DurableProtocol.maxIdentifierUTF8Bytes else {
                        throw DurableError.projectionInvalid("invalid item_id in aidrobe.item_ids")
                    }
                    itemIds.append(id)
                }
            } else if !partial {
                throw DurableError.projectionInvalid("aidrobe projection missing item_ids")
            }
            if let ansVal = aidrobe["answer_id"] {
                guard let ans = ansVal.stringValue, !ans.isEmpty, ans.utf8.count <= DurableProtocol.maxIdentifierUTF8Bytes else {
                    throw DurableError.projectionInvalid("invalid aidrobe.answer_id")
                }
                answerId = ans
            }
        } else if !partial {
            throw DurableError.projectionInvalid("state_projection missing aidrobe")
        }

        return AidrobeStateProjection(
            projectionVersion: version,
            domainCommit: commit,
            aidrobe: AidrobeDomainProjection(itemIds: itemIds, answerId: answerId)
        )
    }

    private static func validateDomainCommit(_ value: JSONValue, partial: Bool) throws -> DomainCommitProjection? {
        guard case let .object(dict) = value else {
            throw DurableError.projectionInvalid("domain_commit must be an object")
        }
        let unknown = Set(dict.keys).subtracting(allowedCommitKeys)
        guard unknown.isEmpty else {
            throw DurableError.projectionInvalid("unexpected keys in domain_commit")
        }

        var id = ""
        if let idVal = dict["id"] {
            guard let str = idVal.stringValue, !str.isEmpty, str.utf8.count <= DurableProtocol.maxIdentifierUTF8Bytes else {
                throw DurableError.projectionInvalid("invalid domain_commit.id")
            }
            id = str
        } else if !partial {
            throw DurableError.projectionInvalid("domain_commit missing id")
        }

        var status: DomainCommitStatus = .pendingSync
        if let statusVal = dict["status"] {
            guard let str = statusVal.stringValue, let parsed = DomainCommitStatus(rawValue: str) else {
                throw DurableError.projectionInvalid("invalid domain_commit.status")
            }
            status = parsed
        } else if !partial {
            throw DurableError.projectionInvalid("domain_commit missing status")
        }

        var revisions: [DomainRevision] = []
        if let revsVal = dict["domain_revisions"] {
            guard case let .array(arr) = revsVal else {
                throw DurableError.projectionInvalid("domain_revisions must be an array")
            }
            for item in arr {
                guard case let .object(revDict) = item else {
                    throw DurableError.projectionInvalid("domain_revisions entry must be an object")
                }
                let unknownRev = Set(revDict.keys).subtracting(allowedRevisionKeys)
                guard unknownRev.isEmpty else {
                    throw DurableError.projectionInvalid("unexpected keys in domain_revisions entry")
                }
                guard let aggType = revDict["aggregate_type"]?.stringValue, !aggType.isEmpty, aggType.count <= 96,
                      let aggId = revDict["aggregate_id"]?.stringValue, !aggId.isEmpty, aggId.count <= 200,
                      let revNum = revDict["revision"]?.int64Value,
                      revNum >= 0, revNum <= DurableProtocol.maxSafeJSONInteger else {
                    throw DurableError.projectionInvalid("invalid domain_revisions entry")
                }
                revisions.append(DomainRevision(aggregateType: aggType, aggregateId: aggId, revision: revNum))
            }
        } else if !partial {
            throw DurableError.projectionInvalid("domain_commit missing domain_revisions")
        }

        if partial, (dict["id"] == nil || dict["status"] == nil || dict["domain_revisions"] == nil) {
            return nil
        }
        return DomainCommitProjection(id: id, status: status, domainRevisions: revisions)
    }

    /// Validates business invariants & `domain_commit` state transitions between consecutive projections.
    public static func validateTransition(from previous: AidrobeStateProjection?, to updated: AidrobeStateProjection) throws {
        let prevCommit = previous?.domainCommit
        let nextCommit = updated.domainCommit

        if nextCommit == nil, (!updated.aidrobe.itemIds.isEmpty || updated.aidrobe.answerId != nil) {
            throw DurableError.projectionInvalid("business data requires a domain_commit")
        }
        if prevCommit != nil, nextCommit == nil {
            throw DurableError.projectionInvalid("domain_commit cannot disappear from projection")
        }
        if let previous, let prevCommit, let nextCommit, prevCommit.id == nextCommit.id {
            guard prevCommit.domainRevisions == nextCommit.domainRevisions,
                  previous.aidrobe == updated.aidrobe else {
                throw DurableError.projectionInvalid("immutable domain revisions or aidrobe payload changed for same commit")
            }
            guard prevCommit.status.canTransition(to: nextCommit.status) else {
                throw DurableError.projectionInvalid(
                    "illegal domain_commit transition: \(prevCommit.status.rawValue) -> \(nextCommit.status.rawValue)"
                )
            }
        }
    }

    /// Validates that every RFC 6902 patch operation targets an allowlisted writable path.
    public static func validateWritablePatchPaths(_ operations: [JSONPatchOperation]) throws {
        guard !operations.isEmpty, operations.count <= JSONPatch.maxOperations else {
            throw DurableError.patchRejected("state delta must have 1..\(JSONPatch.maxOperations) operations")
        }
        for op in operations {
            guard let root = op.path.tokens.first, allowedRootKeys.contains(root) else {
                throw DurableError.patchRejected("unrecognized writable projection path: \(op.path.rawValue)")
            }
            if let from = op.from {
                guard let fromRoot = from.tokens.first, allowedRootKeys.contains(fromRoot) else {
                    throw DurableError.patchRejected("unrecognized source projection path: \(from.rawValue)")
                }
            }
        }
    }

    /// Applies an RFC 6902 `STATE_DELTA` onto a copy of `current`, verifying writable paths,
    /// intermediate & final schema validity, and domain commit state transitions.
    public static func applyStateDelta(
        _ deltaJSON: JSONValue,
        to current: JSONValue,
        previousTyped: AidrobeStateProjection?
    ) throws -> (json: JSONValue, typed: AidrobeStateProjection) {
        let operations = try JSONPatch.parse(deltaJSON, strictMembers: true, maxCount: JSONPatch.maxOperations)
        try validateWritablePatchPaths(operations)

        let updatedJSON = try JSONPatch.apply(operations, to: current) { candidate, isFinal in
            _ = try validate(candidate, partial: !isFinal)
        }
        let updatedTyped = try validate(updatedJSON, partial: false)
        try validateTransition(from: previousTyped, to: updatedTyped)
        return (updatedJSON, updatedTyped)
    }
}
