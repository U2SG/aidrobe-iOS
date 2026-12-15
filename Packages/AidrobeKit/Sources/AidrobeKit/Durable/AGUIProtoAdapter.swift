import Foundation
import SwiftProtobuf

/// Normalized delivery record matching `contracts/durable-profile/delivery-profile.schema.json`.
/// Produced identically by Durable SSE, Durable Protobuf, and POST `/replay`.
public struct DurableDeliveryFrame: Sendable, Equatable, Codable {
    public let envelopeVersion: UInt32
    public let threadId: String
    public let runId: String
    public let seqId: Int64
    public let occurredAtUnixMs: Int64
    public let primaryDomainRevision: Int64?
    public let domainCommitId: String?
    public let schemaDigest: String
    public let event: JSONValue

    public init(
        envelopeVersion: UInt32,
        threadId: String,
        runId: String,
        seqId: Int64,
        occurredAtUnixMs: Int64,
        primaryDomainRevision: Int64? = nil,
        domainCommitId: String? = nil,
        schemaDigest: String,
        event: JSONValue
    ) throws {
        guard envelopeVersion == DurableProtocol.envelopeVersion else {
            throw DurableError.protocolViolation("unsupported durable envelope_version: \(envelopeVersion)")
        }
        guard schemaDigest == DurableProtocol.pinnedSchemaDigest else {
            throw DurableError.schemaDigestMismatch(
                expected: DurableProtocol.pinnedSchemaDigest,
                actual: schemaDigest
            )
        }
        try DurableIdentifier.validate(threadId)
        try DurableIdentifier.validate(runId)
        guard seqId > 0 else {
            throw DurableError.protocolViolation("durable seq_id must be > 0")
        }
        guard occurredAtUnixMs >= 0, occurredAtUnixMs <= DurableProtocol.maxSafeJSONInteger else {
            throw DurableError.protocolViolation("occurred_at_unix_ms out of range")
        }
        if let rev = primaryDomainRevision, rev < 0 {
            throw DurableError.protocolViolation("primary_domain_revision must be nonnegative")
        }
        if let commitId = domainCommitId {
            try DurableIdentifier.validate(commitId)
        }
        let validatedEvent = try AGUICompatibility.validateEventCompatibility(event)
        if let eventThread = validatedEvent["threadId"]?.stringValue, eventThread != threadId {
            throw DurableError.protocolViolation("event.threadId mismatches envelope.thread_id")
        }
        if let eventRun = validatedEvent["runId"]?.stringValue, eventRun != runId {
            throw DurableError.protocolViolation("event.runId mismatches envelope.run_id")
        }
        self.envelopeVersion = envelopeVersion
        self.threadId = threadId
        self.runId = runId
        self.seqId = seqId
        self.occurredAtUnixMs = occurredAtUnixMs
        self.primaryDomainRevision = primaryDomainRevision
        self.domainCommitId = domainCommitId
        self.schemaDigest = schemaDigest
        self.event = validatedEvent
    }

    enum CodingKeys: String, CodingKey {
        case envelopeVersion = "envelope_version"
        case threadId = "thread_id"
        case runId = "run_id"
        case seqId = "seq_id"
        case occurredAtUnixMs = "occurred_at_unix_ms"
        case primaryDomainRevision = "primary_domain_revision"
        case domainCommitId = "domain_commit_id"
        case schemaDigest = "schema_digest"
        case event
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let envelopeVersion = try container.decode(UInt32.self, forKey: .envelopeVersion)
        let threadId = try container.decode(String.self, forKey: .threadId)
        let runId = try container.decode(String.self, forKey: .runId)
        let seqString = try container.decode(String.self, forKey: .seqId)
        let seqId = try DurableCursor.parse(seqString, allowZero: false)
        let occurredAtUnixMs = try container.decode(Int64.self, forKey: .occurredAtUnixMs)
        let primaryRevString = try container.decodeIfPresent(String.self, forKey: .primaryDomainRevision)
        let primaryDomainRevision = try primaryRevString.map { try DurableCursor.parse($0, allowZero: true) }
        let domainCommitId = try container.decodeIfPresent(String.self, forKey: .domainCommitId)
        let schemaDigest = try container.decode(String.self, forKey: .schemaDigest)
        let event = try container.decode(JSONValue.self, forKey: .event)
        try self.init(
            envelopeVersion: envelopeVersion,
            threadId: threadId,
            runId: runId,
            seqId: seqId,
            occurredAtUnixMs: occurredAtUnixMs,
            primaryDomainRevision: primaryDomainRevision,
            domainCommitId: domainCommitId,
            schemaDigest: schemaDigest,
            event: event
        )
    }

    public func encode(to encoder: any Swift.Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(envelopeVersion, forKey: .envelopeVersion)
        try container.encode(threadId, forKey: .threadId)
        try container.encode(runId, forKey: .runId)
        try container.encode(DurableCursor.format(seqId), forKey: .seqId)
        try container.encode(occurredAtUnixMs, forKey: .occurredAtUnixMs)
        if let primaryDomainRevision {
            try container.encode(DurableCursor.format(primaryDomainRevision), forKey: .primaryDomainRevision)
        }
        try container.encodeIfPresent(domainCommitId, forKey: .domainCommitId)
        try container.encode(schemaDigest, forKey: .schemaDigest)
        try container.encode(event, forKey: .event)
    }

    /// Returns the JSON representation matching `delivery-profile.schema.json`.
    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "envelope_version": .int(Int64(envelopeVersion)),
            "thread_id": .string(threadId),
            "run_id": .string(runId),
            "seq_id": .string(DurableCursor.format(seqId)),
            "occurred_at_unix_ms": .int(occurredAtUnixMs),
            "schema_digest": .string(schemaDigest),
            "event": event,
        ]
        if let primaryDomainRevision {
            obj["primary_domain_revision"] = .string(DurableCursor.format(primaryDomainRevision))
        }
        if let domainCommitId {
            obj["domain_commit_id"] = .string(domainCommitId)
        }
        return .object(obj)
    }
}

/// Converts pinned AG-UI 1.0 Protobuf messages into canonical AG-UI 1.0 JSON events
/// so that Protobuf and SSE streams feed the exact same reducer.
public enum AGUIProtoAdapter {
    /// Decodes an unframed `durable.agui.v1.DurableEventFrame` payload into a validated `DurableDeliveryFrame`.
    public static func decodeDurableFrame(serializedBytes: Data) throws -> DurableDeliveryFrame {
        let outer: Durable_Agui_V1_DurableEventFrame
        do {
            outer = try Durable_Agui_V1_DurableEventFrame(serializedBytes: serializedBytes)
        } catch {
            throw DurableError.decoding("failed to decode DurableEventFrame protobuf: \(error)")
        }
        // Validate outer envelope before touching inner event bytes.
        guard outer.envelopeVersion == DurableProtocol.envelopeVersion else {
            throw DurableError.protocolViolation("unsupported durable envelope_version: \(outer.envelopeVersion)")
        }
        guard outer.schemaDigest == DurableProtocol.pinnedSchemaDigest else {
            throw DurableError.schemaDigestMismatch(
                expected: DurableProtocol.pinnedSchemaDigest,
                actual: outer.schemaDigest
            )
        }
        guard !outer.aguiEventProtobuf.isEmpty else {
            throw DurableError.protocolViolation("DurableEventFrame missing agui_event_protobuf payload")
        }
        let innerEvent = try decodeStandardEvent(serializedBytes: outer.aguiEventProtobuf)
        return try DurableDeliveryFrame(
            envelopeVersion: outer.envelopeVersion,
            threadId: outer.threadID,
            runId: outer.runID,
            seqId: outer.seqID,
            occurredAtUnixMs: outer.occurredAtUnixMs,
            primaryDomainRevision: outer.hasPrimaryDomainRevision ? outer.primaryDomainRevision : nil,
            domainCommitId: outer.domainCommitID.isEmpty ? nil : outer.domainCommitID,
            schemaDigest: outer.schemaDigest,
            event: innerEvent
        )
    }

    /// Decodes an unframed `ag_ui.Event` payload into canonical AG-UI 1.0 JSON.
    public static func decodeStandardEvent(serializedBytes: Data) throws -> JSONValue {
        let proto: AgUi_Event
        do {
            proto = try AgUi_Event(serializedBytes: serializedBytes)
        } catch {
            throw DurableError.decoding("failed to decode ag_ui.Event protobuf: \(error)")
        }
        return try toJSON(proto)
    }

    /// Converts a decoded `AgUi_Event` message to its canonical AG-UI 1.0 JSON representation.
    public static func toJSON(_ wrapper: AgUi_Event) throws -> JSONValue {
        guard let arm = wrapper.event else {
            throw DurableError.protocolViolation("ag_ui.Event oneof is empty")
        }
        switch arm {
        case let .textMessageStart(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TEXT_MESSAGE_START")
            out["messageId"] = .string(e.messageID)
            if e.hasRole { out["role"] = .string(e.role) }
            if e.hasName { out["name"] = .string(e.name) }
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .textMessageContent(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TEXT_MESSAGE_CONTENT")
            out["messageId"] = .string(e.messageID)
            out["delta"] = .string(e.delta)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .textMessageEnd(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TEXT_MESSAGE_END")
            out["messageId"] = .string(e.messageID)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .textMessageChunk(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TEXT_MESSAGE_CHUNK")
            if e.hasMessageID { out["messageId"] = .string(e.messageID) }
            if e.hasRole { out["role"] = .string(e.role) }
            if e.hasDelta { out["delta"] = .string(e.delta) }
            if e.hasName { out["name"] = .string(e.name) }
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .toolCallStart(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TOOL_CALL_START")
            out["toolCallId"] = .string(e.toolCallID)
            out["toolCallName"] = .string(e.toolCallName)
            if e.hasParentMessageID { out["parentMessageId"] = .string(e.parentMessageID) }
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .toolCallArgs(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TOOL_CALL_ARGS")
            out["toolCallId"] = .string(e.toolCallID)
            out["delta"] = .string(e.delta)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .toolCallEnd(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TOOL_CALL_END")
            out["toolCallId"] = .string(e.toolCallID)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .toolCallChunk(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TOOL_CALL_CHUNK")
            if e.hasToolCallID { out["toolCallId"] = .string(e.toolCallID) }
            if e.hasToolCallName { out["toolCallName"] = .string(e.toolCallName) }
            if e.hasParentMessageID { out["parentMessageId"] = .string(e.parentMessageID) }
            if e.hasDelta { out["delta"] = .string(e.delta) }
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .toolCallResult(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "TOOL_CALL_RESULT")
            out["messageId"] = .string(e.messageID)
            out["toolCallId"] = .string(e.toolCallID)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            if e.hasRole { out["role"] = .string(e.role) }
            if e.hasContent {
                out["content"] = .string(e.content)
            } else {
                out["content"] = .array(try e.contentParts.map(convertInputContent))
            }
            return .object(out)

        case let .stateSnapshot(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "STATE_SNAPSHOT")
            out["snapshot"] = e.hasSnapshot ? convertValue(e.snapshot) : .null
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .stateDelta(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "STATE_DELTA")
            out["delta"] = .array(try e.delta.map(convertPatchOperation))
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .messagesSnapshot(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "MESSAGES_SNAPSHOT")
            out["messages"] = .array(try e.messages.map(convertMessage))
            return .object(out)

        case let .activitySnapshot(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "ACTIVITY_SNAPSHOT")
            out["messageId"] = .string(e.messageID)
            out["activityType"] = .string(e.activityType)
            out["content"] = e.hasContent ? convertStruct(e.content) : .object([:])
            if e.hasReplace { out["replace"] = .bool(e.replace) }
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .activityDelta(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "ACTIVITY_DELTA")
            out["messageId"] = .string(e.messageID)
            out["activityType"] = .string(e.activityType)
            out["patch"] = .array(try e.patch.map(convertPatchOperation))
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .raw(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "RAW")
            out["event"] = e.hasEvent ? convertValue(e.event) : .null
            if e.hasSource { out["source"] = .string(e.source) }
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .custom(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "CUSTOM")
            out["name"] = .string(e.name)
            out["value"] = e.hasValue ? convertValue(e.value) : .null
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .runStarted(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "RUN_STARTED")
            out["threadId"] = .string(e.threadID)
            out["runId"] = .string(e.runID)
            if e.hasParentRunID { out["parentRunId"] = .string(e.parentRunID) }
            if e.hasInput { out["input"] = try convertRunAgentInput(e.input) }
            if e.hasProtocolVersion { out["protocolVersion"] = .string(e.protocolVersion) }
            return .object(out)

        case let .runFinished(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "RUN_FINISHED")
            out["threadId"] = .string(e.threadID)
            out["runId"] = .string(e.runID)
            if e.hasResult { out["result"] = convertValue(e.result) }
            if !e.outcome.isEmpty || !e.interrupts.isEmpty || !e.pendingToolCallIds.isEmpty {
                let kind = e.outcome.isEmpty ? "success" : e.outcome
                var outcomeObj: [String: JSONValue] = ["type": .string(kind)]
                if !e.interrupts.isEmpty {
                    outcomeObj["interrupts"] = .array(e.interrupts.map(convertInterrupt))
                }
                if !e.pendingToolCallIds.isEmpty {
                    outcomeObj["pendingToolCallIds"] = .array(e.pendingToolCallIds.map(JSONValue.string))
                }
                out["outcome"] = .object(outcomeObj)
            }
            if !e.usage.isEmpty {
                out["usage"] = .array(e.usage.map(convertUsage))
            }
            return .object(out)

        case let .runError(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "RUN_ERROR")
            out["message"] = .string(e.message)
            if e.hasCode { out["code"] = .string(e.code) }
            if !e.usage.isEmpty { out["usage"] = .array(e.usage.map(convertUsage)) }
            return .object(out)

        case let .stepStarted(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "STEP_STARTED")
            out["stepName"] = .string(e.stepName)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .stepFinished(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "STEP_FINISHED")
            out["stepName"] = .string(e.stepName)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .reasoningStart(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "REASONING_START")
            out["messageId"] = .string(e.messageID)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .reasoningMessageStart(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "REASONING_MESSAGE_START")
            out["messageId"] = .string(e.messageID)
            out["role"] = .string(e.role)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .reasoningMessageContent(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "REASONING_MESSAGE_CONTENT")
            out["messageId"] = .string(e.messageID)
            out["delta"] = .string(e.delta)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .reasoningMessageEnd(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "REASONING_MESSAGE_END")
            out["messageId"] = .string(e.messageID)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .reasoningMessageChunk(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "REASONING_MESSAGE_CHUNK")
            if e.hasMessageID { out["messageId"] = .string(e.messageID) }
            if e.hasDelta { out["delta"] = .string(e.delta) }
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .reasoningEnd(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "REASONING_END")
            out["messageId"] = .string(e.messageID)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .reasoningEncryptedValue(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "REASONING_ENCRYPTED_VALUE")
            out["subtype"] = .string(e.subtype)
            out["entityId"] = .string(e.entityID)
            out["encryptedValue"] = .string(e.encryptedValue)
            if e.hasSubagentRunID { out["subagentRunId"] = .string(e.subagentRunID) }
            return .object(out)

        case let .subagentStarted(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "SUBAGENT_STARTED")
            out["subagentRunId"] = .string(e.subagentRunID)
            out["name"] = .string(e.name)
            if e.hasDescription_p { out["description"] = .string(e.description_p) }
            if e.hasParentSubagentRunID { out["parentSubagentRunId"] = .string(e.parentSubagentRunID) }
            if e.hasParentToolCallID { out["parentToolCallId"] = .string(e.parentToolCallID) }
            if e.hasParentMessageID { out["parentMessageId"] = .string(e.parentMessageID) }
            return .object(out)

        case let .subagentFinished(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "SUBAGENT_FINISHED")
            out["subagentRunId"] = .string(e.subagentRunID)
            if e.hasResult { out["result"] = convertValue(e.result) }
            if !e.outcome.isEmpty || !e.interruptIds.isEmpty {
                let kind = e.outcome.isEmpty ? "success" : e.outcome
                var outcomeObj: [String: JSONValue] = ["type": .string(kind)]
                if !e.interruptIds.isEmpty {
                    outcomeObj["interruptIds"] = .array(e.interruptIds.map(JSONValue.string))
                }
                out["outcome"] = .object(outcomeObj)
            }
            return .object(out)

        case let .subagentError(e):
            var out = baseFields(e.hasBaseEvent ? e.baseEvent : nil, defaultType: "SUBAGENT_ERROR")
            out["subagentRunId"] = .string(e.subagentRunID)
            out["message"] = .string(e.message)
            if e.hasCode { out["code"] = .string(e.code) }
            return .object(out)
        }
    }

    // MARK: - Sub-message Conversions

    private static func baseFields(_ base: AgUi_BaseEvent?, defaultType: String) -> [String: JSONValue] {
        var out: [String: JSONValue] = ["type": .string(defaultType)]
        guard let base else { return out }
        if base.hasTimestamp { out["timestamp"] = .int(base.timestamp) }
        if base.hasRawEvent { out["rawEvent"] = convertValue(base.rawEvent) }
        if base.hasMetadata { out["metadata"] = convertStruct(base.metadata) }
        return out
    }

    private static func convertStruct(_ s: Google_Protobuf_Struct) -> JSONValue {
        var dict: [String: JSONValue] = [:]
        dict.reserveCapacity(s.fields.count)
        for (key, val) in s.fields {
            dict[key] = convertValue(val)
        }
        return .object(dict)
    }

    private static func convertValue(_ v: Google_Protobuf_Value) -> JSONValue {
        guard let kind = v.kind else { return .null }
        switch kind {
        case .nullValue:
            return .null
        case let .boolValue(b):
            return .bool(b)
        case let .numberValue(n):
            return .fromProtobufNumber(n)
        case let .stringValue(s):
            return .string(s)
        case let .structValue(s):
            return convertStruct(s)
        case let .listValue(l):
            return .array(l.values.map(convertValue))
        }
    }

    private static func convertPatchOperation(_ op: AgUi_JsonPatchOperation) throws -> JSONValue {
        let opName: String
        switch op.op {
        case .add: opName = "add"
        case .remove: opName = "remove"
        case .replace: opName = "replace"
        case .move: opName = "move"
        case .copy: opName = "copy"
        case .test: opName = "test"
        case let .UNRECOGNIZED(code):
            throw DurableError.protocolViolation("unknown JsonPatchOperationType: \(code)")
        }
        var out: [String: JSONValue] = [
            "op": .string(opName),
            "path": .string(op.path),
        ]
        if op.hasFrom { out["from"] = .string(op.from) }
        if op.hasValue { out["value"] = convertValue(op.value) }
        return .object(out)
    }

    private static func convertInterrupt(_ item: AgUi_Interrupt) -> JSONValue {
        var out: [String: JSONValue] = [
            "id": .string(item.id),
            "reason": .string(item.reason),
        ]
        if item.hasMessage { out["message"] = .string(item.message) }
        if item.hasToolCallID { out["toolCallId"] = .string(item.toolCallID) }
        if item.hasResponseSchema { out["responseSchema"] = convertValue(item.responseSchema) }
        if item.hasExpiresAt { out["expiresAt"] = .string(item.expiresAt) }
        if item.hasMetadata { out["metadata"] = convertValue(item.metadata) }
        if item.hasSubagentRunID { out["subagentRunId"] = .string(item.subagentRunID) }
        return .object(out)
    }

    private static func convertUsage(_ item: AgUi_Usage) -> JSONValue {
        var out: [String: JSONValue] = [:]
        if item.hasProvider { out["provider"] = .string(item.provider) }
        if item.hasModel { out["model"] = .string(item.model) }
        if item.hasInputTokens { out["inputTokens"] = .int(item.inputTokens) }
        if item.hasOutputTokens { out["outputTokens"] = .int(item.outputTokens) }
        if item.hasTotalTokens { out["totalTokens"] = .int(item.totalTokens) }
        if item.hasReasoningTokens { out["reasoningTokens"] = .int(item.reasoningTokens) }
        if item.hasCachedInputTokens { out["cachedInputTokens"] = .int(item.cachedInputTokens) }
        if item.hasCacheWriteInputTokens { out["cacheWriteInputTokens"] = .int(item.cacheWriteInputTokens) }
        return .object(out)
    }

    private static func convertRunAgentInput(_ input: AgUi_RunAgentInput) throws -> JSONValue {
        var out: [String: JSONValue] = [
            "threadId": .string(input.threadID),
            "runId": .string(input.runID),
            "messages": .array(try input.messages.map(convertMessage)),
        ]
        if input.hasParentRunID { out["parentRunId"] = .string(input.parentRunID) }
        if input.hasState { out["state"] = convertValue(input.state) }
        if !input.tools.isEmpty { out["tools"] = .array(input.tools.map(convertTool)) }
        if !input.context.isEmpty { out["context"] = .array(input.context.map(convertContext)) }
        if input.hasForwardedProps { out["forwardedProps"] = convertValue(input.forwardedProps) }
        if !input.resume.isEmpty { out["resume"] = .array(input.resume.map(convertResumeEntry)) }
        if input.hasProtocolVersion { out["protocolVersion"] = .string(input.protocolVersion) }
        return .object(out)
    }

    private static func convertMessage(_ msg: AgUi_Message) throws -> JSONValue {
        var out: [String: JSONValue] = [
            "id": .string(msg.id),
            "role": .string(msg.role),
        ]
        if msg.role == "activity" {
            if msg.hasActivityType { out["activityType"] = .string(msg.activityType) }
            if msg.hasActivityContent {
                out["content"] = convertStruct(msg.activityContent)
            } else {
                out["content"] = .object([:])
            }
        } else if msg.hasContent {
            out["content"] = .string(msg.content)
        } else if !msg.contentParts.isEmpty {
            out["content"] = .array(try msg.contentParts.map(convertInputContent))
        } else if msg.role == "user" || msg.role == "tool" {
            // Empty multimodal array encodes to zero wire bytes in proto3.
            out["content"] = .array([])
        }

        if msg.hasName { out["name"] = .string(msg.name) }
        if !msg.toolCalls.isEmpty { out["toolCalls"] = .array(msg.toolCalls.map(convertToolCall)) }
        if msg.hasToolCallID { out["toolCallId"] = .string(msg.toolCallID) }
        if msg.hasError { out["error"] = .string(msg.error) }
        if msg.hasMetadata { out["metadata"] = convertStruct(msg.metadata) }
        if msg.hasSubagentRunID { out["subagentRunId"] = .string(msg.subagentRunID) }
        if msg.hasEncryptedValue { out["encryptedValue"] = .string(msg.encryptedValue) }
        if msg.role != "activity", msg.hasActivityType { out["activityType"] = .string(msg.activityType) }
        return .object(out)
    }

    private static func convertToolCall(_ call: AgUi_ToolCall) -> JSONValue {
        var out: [String: JSONValue] = [
            "id": .string(call.id),
            "type": .string(call.type),
            "function": .object([
                "name": .string(call.function.name),
                "arguments": .string(call.function.arguments),
            ]),
        ]
        if call.hasMetadata { out["metadata"] = convertStruct(call.metadata) }
        if call.hasEncryptedValue { out["encryptedValue"] = .string(call.encryptedValue) }
        return .object(out)
    }

    private static func convertTool(_ tool: AgUi_Tool) -> JSONValue {
        var out: [String: JSONValue] = [
            "name": .string(tool.name),
            "description": .string(tool.description_p),
        ]
        if tool.hasParameters { out["parameters"] = convertValue(tool.parameters) }
        if tool.hasMetadata { out["metadata"] = convertStruct(tool.metadata) }
        return .object(out)
    }

    private static func convertContext(_ ctx: AgUi_Context) -> JSONValue {
        .object([
            "description": .string(ctx.description_p),
            "value": .string(ctx.value),
        ])
    }

    private static func convertResumeEntry(_ entry: AgUi_ResumeEntry) -> JSONValue {
        var out: [String: JSONValue] = [
            "interruptId": .string(entry.interruptID),
            "status": .string(entry.status),
        ]
        if entry.hasPayload { out["payload"] = convertValue(entry.payload) }
        if entry.hasMetadata { out["metadata"] = convertStruct(entry.metadata) }
        return .object(out)
    }

    private static func convertInputContent(_ content: AgUi_InputContent) throws -> JSONValue {
        guard let part = content.part else {
            throw DurableError.protocolViolation("InputContent oneof is empty")
        }
        switch part {
        case let .text(p):
            var out: [String: JSONValue] = [
                "type": .string("text"),
                "text": .string(p.text),
            ]
            if p.hasID { out["id"] = .string(p.id) }
            if p.hasMetadata { out["metadata"] = convertValue(p.metadata) }
            return .object(out)

        case let .image(p):
            return try convertMediaPart(
                type: "image",
                source: p.source,
                id: p.hasID ? p.id : nil,
                metadata: p.hasMetadata ? .some(p.metadata) : .none
            )

        case let .audio(p):
            return try convertMediaPart(
                type: "audio",
                source: p.source,
                id: p.hasID ? p.id : nil,
                metadata: p.hasMetadata ? .some(p.metadata) : .none
            )

        case let .video(p):
            return try convertMediaPart(
                type: "video",
                source: p.source,
                id: p.hasID ? p.id : nil,
                metadata: p.hasMetadata ? .some(p.metadata) : .none
            )

        case let .document(p):
            return try convertMediaPart(
                type: "document",
                source: p.source,
                id: p.hasID ? p.id : nil,
                metadata: p.hasMetadata ? .some(p.metadata) : .none
            )
        }
    }

    private static func convertMediaPart(
        type: String,
        source: AgUi_InputContentSource,
        id: String?,
        metadata: Google_Protobuf_Value?
    ) throws -> JSONValue {
        var out: [String: JSONValue] = [
            "type": .string(type),
            "source": try convertSource(source),
        ]
        if let id { out["id"] = .string(id) }
        if let metadata { out["metadata"] = convertValue(metadata) }
        return .object(out)
    }

    private static func convertSource(_ source: AgUi_InputContentSource) throws -> JSONValue {
        guard let arm = source.source else {
            throw DurableError.protocolViolation("InputContentSource oneof is empty")
        }
        switch arm {
        case let .data(d):
            return .object([
                "type": .string("data"),
                "value": .string(d.value),
                "mimeType": .string(d.mimeType),
            ])
        case let .url(u):
            var out: [String: JSONValue] = [
                "type": .string("url"),
                "value": .string(u.value),
            ]
            if u.hasMimeType { out["mimeType"] = .string(u.mimeType) }
            return .object(out)
        case let .file(f):
            var out: [String: JSONValue] = [
                "type": .string("file"),
                "value": .string(f.value),
            ]
            if f.hasProvider { out["provider"] = .string(f.provider) }
            if f.hasMimeType { out["mimeType"] = .string(f.mimeType) }
            return .object(out)
        }
    }
}
