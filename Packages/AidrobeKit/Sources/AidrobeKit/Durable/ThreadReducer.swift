import Foundation

// MARK: - Projected View Models

public struct ProjectedMessage: Sendable, Equatable, Identifiable {
    public let id: String
    public let role: String
    public let content: String
    public let name: String?
    public let toolCallId: String?
    public let subagentRunId: String?
    public let error: String?

    public init(
        id: String,
        role: String,
        content: String,
        name: String? = nil,
        toolCallId: String? = nil,
        subagentRunId: String? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.name = name
        self.toolCallId = toolCallId
        self.subagentRunId = subagentRunId
        self.error = error
    }

    public init?(json: JSONValue) {
        guard case let .object(dict) = json,
              let id = dict["id"]?.stringValue,
              let role = dict["role"]?.stringValue else { return nil }
        let content: String
        if let text = dict["content"]?.stringValue {
            content = text
        } else if let parts = dict["content"]?.arrayValue {
            content = parts.compactMap { part -> String? in
                guard part["type"]?.stringValue == "text" else { return nil }
                return part["text"]?.stringValue
            }.joined()
        } else {
            content = ""
        }
        self.init(
            id: id,
            role: role,
            content: content,
            name: dict["name"]?.stringValue,
            toolCallId: dict["toolCallId"]?.stringValue,
            subagentRunId: dict["subagentRunId"]?.stringValue,
            error: dict["error"]?.stringValue
        )
    }
}

public struct ProjectedActivity: Sendable, Equatable, Identifiable {
    public let runId: String
    public let messageId: String
    public let activityType: String
    public let stage: String?
    public let progress: Double?
    public let resourceId: String?
    public let subagentRunId: String?
    public let content: JSONValue

    public var id: String { "\(runId)|\(activityType)|\(messageId)" }
}

public struct ProjectedSubagent: Sendable, Equatable, Identifiable {
    public let runId: String
    public let subagentRunId: String
    public let name: String
    public let description: String?
    public let parentSubagentRunId: String?
    public let status: String
    public let outcomeType: String?
    public let errorMessage: String?

    public var id: String { "\(runId)|\(subagentRunId)" }
}

public struct ProjectedToolCall: Sendable, Equatable, Identifiable {
    public let runId: String
    public let toolCallId: String
    public let toolCallName: String
    public let args: String
    public let status: String
    public let receiptRunId: String?
    public let parentMessageId: String?
    public let subagentRunId: String?

    public var id: String { "\(runId)|\(toolCallId)" }
}

public struct ProjectedInterrupt: Sendable, Equatable, Identifiable {
    public let runId: String
    public let id: String
    public let reason: String
    public let message: String?
    public let toolCallId: String?
    public let responseSchema: JSONValue?
    public let expiresAt: String?
    public let subagentRunId: String?
    public let status: String
    public let resumeRunId: String?

    public var isPending: Bool {
        status == "pending" && resumeRunId == nil
    }
}

public struct ProjectedRun: Sendable, Equatable, Identifiable {
    public let runId: String
    public let status: String
    public let parentRunId: String?
    public let endSeqId: Int64?
    public let activities: [ProjectedActivity]
    public let subagents: [ProjectedSubagent]
    public let tools: [ProjectedToolCall]
    public let pendingToolCallIds: [String]
    public let interrupts: [ProjectedInterrupt]
    public let errorCode: String?
    public let errorMessage: String?

    public var id: String { runId }

    public var isTerminal: Bool {
        status == "completed" || status == "interrupted" || status == "cancelled" || status == "failed"
    }
}

// MARK: - Authoritative Thread Projection State

/// Authoritative in-memory and serializable projection matching `Snapshot` in `api.openapi.yaml`
/// and `contracts/fixtures/scenarios/*.json` JSON Pointer paths:
/// - `/state_projection/...`
/// - `/messages_projection/...`
/// - `/runtime_projection/runs/...`
public struct ThreadProjectionState: Codable, Sendable, Equatable {
    public var stateProjection: JSONValue
    public var messagesProjection: [JSONValue]
    public var runtimeProjection: JSONValue
    /// Client-local tracking of terminal sequence numbers per run so we can determine
    /// the most recent interrupted run by terminal seq without altering the wire schema.
    public var runEndSeqs: [String: Int64]

    public init(
        stateProjection: JSONValue = AidrobeStateProjection.empty.toJSON(),
        messagesProjection: [JSONValue] = [],
        runtimeProjection: JSONValue = .object(["runs": .object([:])]),
        runEndSeqs: [String: Int64] = [:]
    ) {
        self.stateProjection = stateProjection
        self.messagesProjection = messagesProjection
        self.runtimeProjection = runtimeProjection
        self.runEndSeqs = runEndSeqs
    }

    public static let empty = ThreadProjectionState()

    enum CodingKeys: String, CodingKey {
        case stateProjection = "state_projection"
        case messagesProjection = "messages_projection"
        case runtimeProjection = "runtime_projection"
        case runEndSeqs = "run_end_seqs"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.stateProjection = try container.decode(JSONValue.self, forKey: .stateProjection)
        self.messagesProjection = try container.decode([JSONValue].self, forKey: .messagesProjection)
        self.runtimeProjection = try container.decode(JSONValue.self, forKey: .runtimeProjection)
        self.runEndSeqs = try container.decodeIfPresent([String: Int64].self, forKey: .runEndSeqs) ?? [:]
    }

    /// Document root exposing `/state_projection`, `/messages_projection`, `/runtime_projection`
    /// for JSON Pointer inspection (matches all `expect_at_seq` scenario assertions).
    public var asDocumentJSON: JSONValue {
        .object([
            "state_projection": stateProjection,
            "messages_projection": .array(messagesProjection),
            "runtime_projection": runtimeProjection,
        ])
    }

    public func value(at pointer: String) throws -> JSONValue? {
        try JSONPointer(pointer).resolve(in: asDocumentJSON)
    }

    public var typedState: AidrobeStateProjection {
        (try? ProjectionValidator.validate(stateProjection)) ?? .empty
    }

    public var domainCommit: DomainCommitProjection? {
        typedState.domainCommit
    }

    public var recommendedItemIds: [String] {
        typedState.aidrobe.itemIds
    }

    public var answerId: String? {
        typedState.aidrobe.answerId
    }

    public var messages: [ProjectedMessage] {
        messagesProjection.compactMap(ProjectedMessage.init(json:))
    }

    public var runs: [String: ProjectedRun] {
        guard let runsDict = runtimeProjection["runs"]?.objectValue else { return [:] }
        var out: [String: ProjectedRun] = [:]
        out.reserveCapacity(runsDict.count)
        for (runId, rawRun) in runsDict {
            guard case let .object(dict) = rawRun else { continue }
            out[runId] = parseProjectedRun(runId: runId, dict: dict)
        }
        return out
    }

    /// Pending frontend tool calls that have been confirmed by `RUN_FINISHED(outcome.type="success")`
    /// with `pendingToolCallIds`.
    public var confirmedPendingFrontendToolCalls: [ProjectedToolCall] {
        var result: [ProjectedToolCall] = []
        for run in runs.values where run.status == "completed" {
            guard !run.pendingToolCallIds.isEmpty else { continue }
            let byId = Dictionary(uniqueKeysWithValues: run.tools.map { ($0.toolCallId, $0) })
            for callId in run.pendingToolCallIds {
                if let call = byId[callId] {
                    result.append(call)
                }
            }
        }
        return result.sorted { ($0.runId, $0.toolCallId) < ($1.runId, $1.toolCallId) }
    }

    /// Returns the most recent interrupted run (by terminal seq) that still has pending interrupts.
    public var latestPendingInterruptedRun: ProjectedRun? {
        let candidates = runs.values.filter { run in
            run.status == "interrupted" && run.interrupts.contains(where: \.isPending)
        }
        return candidates.max { lhs, rhs in
            let leftSeq = lhs.endSeqId ?? 0
            let rightSeq = rhs.endSeqId ?? 0
            if leftSeq != rightSeq { return leftSeq < rightSeq }
            return lhs.runId < rhs.runId
        }
    }

    /// Validates that a snapshot installed from the server satisfies pinned schemas.
    public static func validated(
        stateProjection: JSONValue,
        messagesProjection: [JSONValue],
        runtimeProjection: JSONValue
    ) throws -> ThreadProjectionState {
        _ = try ProjectionValidator.validate(stateProjection, partial: false)
        try validateRuntimeProjection(runtimeProjection)
        return ThreadProjectionState(
            stateProjection: stateProjection,
            messagesProjection: messagesProjection,
            runtimeProjection: runtimeProjection
        )
    }

    private static func validateRuntimeProjection(_ value: JSONValue) throws {
        guard case let .object(root) = value,
              Set(root.keys) == ["runs"],
              case let .object(runs) = root["runs"] else {
            throw DurableError.projectionInvalid("runtime_projection must be {runs: {...}}")
        }
        let requiredRunKeys: Set<String> = ["status", "activities", "tools", "subagents", "steps", "interrupts"]
        let allowedRunKeys: Set<String> = requiredRunKeys.union(["parentRunId", "outcome", "openMessages", "error"])
        for (_, rawRun) in runs {
            guard case let .object(runDict) = rawRun,
                  requiredRunKeys.isSubset(of: Set(runDict.keys)),
                  Set(runDict.keys).isSubset(of: allowedRunKeys),
                  runDict["status"]?.stringValue != nil,
                  runDict["activities"]?.objectValue != nil,
                  runDict["tools"]?.objectValue != nil,
                  runDict["subagents"]?.objectValue != nil,
                  runDict["steps"]?.objectValue != nil,
                  runDict["interrupts"]?.objectValue != nil else {
                throw DurableError.projectionInvalid("runtime_projection run entry violates runtime.schema.json")
            }
        }
    }

    private func parseProjectedRun(runId: String, dict: [String: JSONValue]) -> ProjectedRun {
        let status = dict["status"]?.stringValue ?? "unknown"
        let parentRunId = dict["parentRunId"]?.stringValue

        var activities: [ProjectedActivity] = []
        if let actDict = dict["activities"]?.objectValue {
            for (msgId, raw) in actDict.sorted(by: { $0.key < $1.key }) {
                let content = raw["content"] ?? .object([:])
                activities.append(ProjectedActivity(
                    runId: runId,
                    messageId: msgId,
                    activityType: raw["activityType"]?.stringValue ?? "",
                    stage: content["stage"]?.stringValue,
                    progress: content["progress"]?.doubleValue,
                    resourceId: content["resource_id"]?.stringValue,
                    subagentRunId: raw["subagentRunId"]?.stringValue,
                    content: content
                ))
            }
        }

        var subagents: [ProjectedSubagent] = []
        if let subDict = dict["subagents"]?.objectValue {
            for (subId, raw) in subDict.sorted(by: { $0.key < $1.key }) {
                let type = raw["type"]?.stringValue ?? ""
                let outcomeType = raw["outcome"]?["type"]?.stringValue
                let subStatus: String
                switch type {
                case "SUBAGENT_ERROR": subStatus = "failed"
                case "SUBAGENT_FINISHED": subStatus = outcomeType == "suspended" ? "suspended" : "completed"
                default: subStatus = "running"
                }
                subagents.append(ProjectedSubagent(
                    runId: runId,
                    subagentRunId: subId,
                    name: raw["name"]?.stringValue ?? subId,
                    description: raw["description"]?.stringValue,
                    parentSubagentRunId: raw["parentSubagentRunId"]?.stringValue,
                    status: subStatus,
                    outcomeType: outcomeType,
                    errorMessage: type == "SUBAGENT_ERROR" ? raw["message"]?.stringValue : nil
                ))
            }
        }

        var tools: [ProjectedToolCall] = []
        if let toolDict = dict["tools"]?.objectValue {
            for (callId, raw) in toolDict.sorted(by: { $0.key < $1.key }) {
                tools.append(ProjectedToolCall(
                    runId: runId,
                    toolCallId: callId,
                    toolCallName: raw["toolCallName"]?.stringValue ?? "",
                    args: raw["args"]?.stringValue ?? "",
                    status: raw["status"]?.stringValue ?? "unknown",
                    receiptRunId: raw["receipt_run_id"]?.stringValue,
                    parentMessageId: raw["parentMessageId"]?.stringValue,
                    subagentRunId: raw["subagentRunId"]?.stringValue
                ))
            }
        }

        let pendingToolCallIds = dict["outcome"]?["pendingToolCallIds"]?.arrayValue?.compactMap(\.stringValue) ?? []

        var interrupts: [ProjectedInterrupt] = []
        if let intDict = dict["interrupts"]?.objectValue {
            for (intId, raw) in intDict.sorted(by: { $0.key < $1.key }) {
                interrupts.append(ProjectedInterrupt(
                    runId: runId,
                    id: intId,
                    reason: raw["reason"]?.stringValue ?? "",
                    message: raw["message"]?.stringValue,
                    toolCallId: raw["toolCallId"]?.stringValue,
                    responseSchema: raw["responseSchema"],
                    expiresAt: raw["expiresAt"]?.stringValue,
                    subagentRunId: raw["subagentRunId"]?.stringValue,
                    status: raw["status"]?.stringValue ?? "pending",
                    resumeRunId: raw["resume_run_id"]?.stringValue
                ))
            }
        }

        let errorCode = dict["error"]?["code"]?.stringValue
        let errorMessage = dict["error"]?["message"]?.stringValue

        return ProjectedRun(
            runId: runId,
            status: status,
            parentRunId: parentRunId,
            endSeqId: runEndSeqs[runId],
            activities: activities,
            subagents: subagents,
            tools: tools,
            pendingToolCallIds: pendingToolCallIds,
            interrupts: interrupts,
            errorCode: errorCode,
            errorMessage: errorMessage
        )
    }
}

// MARK: - Per-Run / Thread Reducer

/// Deterministic, side-effect-free reducer matching backend `ledger_projection.py`
/// and AG-UI 1.0 processing model (including chunk expansion for standard streams).
/// Every reduction operates on a copy and commits atomically on success.
public enum ThreadReducer {
    /// Applies one Durable delivery frame to a copy of `state` and returns the validated next state.
    public static func apply(
        frame: DurableDeliveryFrame,
        to state: ThreadProjectionState
    ) throws -> ThreadProjectionState {
        try apply(event: frame.event, runId: frame.runId, seqId: frame.seqId, to: state)
    }

    /// Applies one standard or durable AG-UI 1.0 event routed to `runId` onto a copy of `state`.
    public static func apply(
        event: JSONValue,
        runId: String,
        seqId: Int64? = nil,
        to state: ThreadProjectionState
    ) throws -> ThreadProjectionState {
        let validatedEvent = try AGUICompatibility.validateEventCompatibility(event)
        let expandedEvents = try expandChunkIfNeeded(validatedEvent, runId: runId, in: state)
        var working = state
        for item in expandedEvents {
            working = try applySingle(event: item, runId: runId, seqId: seqId, to: working)
        }
        return working
    }

    /// Expands AG-UI 1.0 shorthand chunk events (`TEXT_MESSAGE_CHUNK`, `TOOL_CALL_CHUNK`)
    /// into explicit `START` / `CONTENT|ARGS` sequences per the official processing model.
    private static func expandChunkIfNeeded(
        _ event: JSONValue,
        runId: String,
        in state: ThreadProjectionState
    ) throws -> [JSONValue] {
        guard let kind = event["type"]?.stringValue else {
            throw DurableError.protocolViolation("event missing type")
        }
        let openMessages = state.runtimeProjection["runs"]?[runId]?["openMessages"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let activeTool = state.runtimeProjection["runs"]?[runId]?["tools"]?.objectValue?
            .first(where: { $0.value["status"]?.stringValue == "streaming" })?.key

        switch kind {
        case "TEXT_MESSAGE_CHUNK":
            let msgId = event["messageId"]?.stringValue ?? openMessages.last
            guard let msgId, !msgId.isEmpty else {
                throw DurableError.protocolViolation("TEXT_MESSAGE_CHUNK has no messageId and no open message")
            }
            var out: [JSONValue] = []
            if !openMessages.contains(msgId) {
                var start: [String: JSONValue] = [
                    "type": .string("TEXT_MESSAGE_START"),
                    "messageId": .string(msgId),
                ]
                if let role = event["role"] { start["role"] = role }
                if let name = event["name"] { start["name"] = name }
                if let sub = event["subagentRunId"] { start["subagentRunId"] = sub }
                out.append(.object(start))
            }
            if let delta = event["delta"]?.stringValue {
                var content: [String: JSONValue] = [
                    "type": .string("TEXT_MESSAGE_CONTENT"),
                    "messageId": .string(msgId),
                    "delta": .string(delta),
                ]
                if let sub = event["subagentRunId"] { content["subagentRunId"] = sub }
                out.append(.object(content))
            }
            return out

        case "TOOL_CALL_CHUNK":
            let callId = event["toolCallId"]?.stringValue ?? activeTool
            guard let callId, !callId.isEmpty else {
                throw DurableError.protocolViolation("TOOL_CALL_CHUNK has no toolCallId and no open tool call")
            }
            var out: [JSONValue] = []
            let existingTool = state.runtimeProjection["runs"]?[runId]?["tools"]?[callId]
            if existingTool == nil {
                guard let name = event["toolCallName"]?.stringValue else {
                    throw DurableError.protocolViolation("opening TOOL_CALL_CHUNK missing toolCallName")
                }
                var start: [String: JSONValue] = [
                    "type": .string("TOOL_CALL_START"),
                    "toolCallId": .string(callId),
                    "toolCallName": .string(name),
                ]
                if let parent = event["parentMessageId"] { start["parentMessageId"] = parent }
                if let sub = event["subagentRunId"] { start["subagentRunId"] = sub }
                out.append(.object(start))
            }
            if let delta = event["delta"]?.stringValue {
                var args: [String: JSONValue] = [
                    "type": .string("TOOL_CALL_ARGS"),
                    "toolCallId": .string(callId),
                    "delta": .string(delta),
                ]
                if let sub = event["subagentRunId"] { args["subagentRunId"] = sub }
                out.append(.object(args))
            }
            return out

        default:
            return [event]
        }
    }

    private static func applySingle(
        event: JSONValue,
        runId: String,
        seqId: Int64?,
        to state: ThreadProjectionState
    ) throws -> ThreadProjectionState {
        guard case let .object(eventDict) = event,
              let kind = eventDict["type"]?.stringValue else {
            throw DurableError.protocolViolation("AG-UI event must be an object with string type")
        }

        var next = state
        var runs = next.runtimeProjection["runs"]?.objectValue ?? [:]

        if kind == "RUN_STARTED" {
            let parentRunValue = eventDict["parentRunId"] ?? .null
            runs[runId] = .object([
                "status": .string("running"),
                "parentRunId": parentRunValue,
                "activities": .object([:]),
                "tools": .object([:]),
                "subagents": .object([:]),
                "steps": .object([:]),
                "interrupts": .object([:]),
            ])
            next.runtimeProjection = .object(["runs": .object(runs)])
            return next
        }

        guard var runDict = runs[runId]?.objectValue else {
            throw DurableError.protocolViolation("event \(kind) received for unknown run_id: \(runId)")
        }

        switch kind {
        case "STATE_SNAPSHOT":
            guard let snapshot = eventDict["snapshot"] else {
                throw DurableError.protocolViolation("STATE_SNAPSHOT missing snapshot")
            }
            let previousTyped = try? ProjectionValidator.validate(next.stateProjection)
            let updatedTyped = try ProjectionValidator.validate(snapshot, partial: false)
            try ProjectionValidator.validateTransition(from: previousTyped, to: updatedTyped)
            next.stateProjection = snapshot

        case "STATE_DELTA":
            guard let delta = eventDict["delta"] else {
                throw DurableError.protocolViolation("STATE_DELTA missing delta")
            }
            let previousTyped = try ProjectionValidator.validate(next.stateProjection, partial: false)
            let applied = try ProjectionValidator.applyStateDelta(
                delta,
                to: next.stateProjection,
                previousTyped: previousTyped
            )
            next.stateProjection = applied.json

        case "MESSAGES_SNAPSHOT":
            guard case let .array(messages)? = eventDict["messages"] else {
                throw DurableError.protocolViolation("MESSAGES_SNAPSHOT missing array messages")
            }
            next.messagesProjection = messages

        case "TEXT_MESSAGE_START":
            guard let messageId = eventDict["messageId"]?.stringValue, !messageId.isEmpty else {
                throw DurableError.protocolViolation("TEXT_MESSAGE_START missing messageId")
            }
            guard !next.messagesProjection.contains(where: { $0["id"]?.stringValue == messageId }) else {
                throw DurableError.protocolViolation("duplicate TEXT_MESSAGE_START for \(messageId)")
            }
            var messageObj: [String: JSONValue] = [
                "id": .string(messageId),
                "role": .string(eventDict["role"]?.stringValue ?? "assistant"),
                "content": .string(""),
            ]
            if let name = eventDict["name"] { messageObj["name"] = name }
            if let sub = eventDict["subagentRunId"] { messageObj["subagentRunId"] = sub }
            next.messagesProjection.append(.object(messageObj))

            var open = runDict["openMessages"]?.arrayValue ?? []
            open.append(.string(messageId))
            runDict["openMessages"] = .array(open)

        case "TEXT_MESSAGE_CONTENT":
            guard let messageId = eventDict["messageId"]?.stringValue,
                  let delta = eventDict["delta"]?.stringValue else {
                throw DurableError.protocolViolation("TEXT_MESSAGE_CONTENT missing messageId or delta")
            }
            let open = runDict["openMessages"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard open.contains(messageId),
                  let idx = next.messagesProjection.firstIndex(where: { $0["id"]?.stringValue == messageId }),
                  var msgDict = next.messagesProjection[idx].objectValue,
                  let existing = msgDict["content"]?.stringValue else {
                throw DurableError.protocolViolation("TEXT_MESSAGE_CONTENT for unopened message \(messageId)")
            }
            msgDict["content"] = .string(existing + delta)
            next.messagesProjection[idx] = .object(msgDict)

        case "TEXT_MESSAGE_END":
            guard let messageId = eventDict["messageId"]?.stringValue else {
                throw DurableError.protocolViolation("TEXT_MESSAGE_END missing messageId")
            }
            var open = runDict["openMessages"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard let pos = open.firstIndex(of: messageId) else {
                throw DurableError.protocolViolation("TEXT_MESSAGE_END for unopened message \(messageId)")
            }
            open.remove(at: pos)
            runDict["openMessages"] = .array(open.map(JSONValue.string))

        case "ACTIVITY_SNAPSHOT":
            guard let messageId = eventDict["messageId"]?.stringValue,
                  eventDict["activityType"]?.stringValue != nil,
                  eventDict["content"]?.objectValue != nil else {
                throw DurableError.protocolViolation("ACTIVITY_SNAPSHOT missing required fields")
            }
            var activities = runDict["activities"]?.objectValue ?? [:]
            let shouldReplace = eventDict["replace"]?.boolValue ?? true
            if shouldReplace || activities[messageId] == nil {
                activities[messageId] = event
            }
            runDict["activities"] = .object(activities)

        case "ACTIVITY_DELTA":
            guard let messageId = eventDict["messageId"]?.stringValue,
                  let activityType = eventDict["activityType"]?.stringValue,
                  let patchValue = eventDict["patch"] else {
                throw DurableError.protocolViolation("ACTIVITY_DELTA missing required fields")
            }
            var activities = runDict["activities"]?.objectValue ?? [:]
            guard var existing = activities[messageId]?.objectValue,
                  existing["activityType"]?.stringValue == activityType,
                  let content = existing["content"] else {
                throw DurableError.protocolViolation("ACTIVITY_DELTA targets missing or mismatched activity \(messageId)")
            }
            let ops = try JSONPatch.parse(patchValue, strictMembers: false, maxCount: JSONPatch.maxOperations)
            let updatedContent = try JSONPatch.apply(ops, to: content)
            guard case .object = updatedContent else {
                throw DurableError.patchRejected("ACTIVITY_DELTA must keep content as a JSON object")
            }
            existing["content"] = updatedContent
            activities[messageId] = .object(existing)
            runDict["activities"] = .object(activities)

        case "SUBAGENT_STARTED", "SUBAGENT_FINISHED", "SUBAGENT_ERROR":
            guard let subId = eventDict["subagentRunId"]?.stringValue, !subId.isEmpty else {
                throw DurableError.protocolViolation("\(kind) missing subagentRunId")
            }
            var subagents = runDict["subagents"]?.objectValue ?? [:]
            var entry = subagents[subId]?.objectValue ?? [:]
            for (k, v) in eventDict {
                entry[k] = v
            }
            subagents[subId] = .object(entry)
            runDict["subagents"] = .object(subagents)

        case "STEP_STARTED", "STEP_FINISHED":
            guard let stepName = eventDict["stepName"]?.stringValue, !stepName.isEmpty else {
                throw DurableError.protocolViolation("\(kind) missing stepName")
            }
            var steps = runDict["steps"]?.objectValue ?? [:]
            steps[stepName] = .string(kind)
            runDict["steps"] = .object(steps)

        case "TOOL_CALL_START":
            guard let callId = eventDict["toolCallId"]?.stringValue, !callId.isEmpty,
                  eventDict["toolCallName"]?.stringValue != nil else {
                throw DurableError.protocolViolation("TOOL_CALL_START missing toolCallId or toolCallName")
            }
            var tools = runDict["tools"]?.objectValue ?? [:]
            var entry = eventDict
            entry["args"] = .string("")
            entry["status"] = .string("streaming")
            tools[callId] = .object(entry)
            runDict["tools"] = .object(tools)

        case "TOOL_CALL_ARGS":
            guard let callId = eventDict["toolCallId"]?.stringValue,
                  let delta = eventDict["delta"]?.stringValue else {
                throw DurableError.protocolViolation("TOOL_CALL_ARGS missing toolCallId or delta")
            }
            var tools = runDict["tools"]?.objectValue ?? [:]
            guard var entry = tools[callId]?.objectValue,
                  let currentArgs = entry["args"]?.stringValue else {
                throw DurableError.protocolViolation("TOOL_CALL_ARGS for unknown toolCallId \(callId)")
            }
            entry["args"] = .string(currentArgs + delta)
            tools[callId] = .object(entry)
            runDict["tools"] = .object(tools)

        case "TOOL_CALL_END":
            guard let callId = eventDict["toolCallId"]?.stringValue else {
                throw DurableError.protocolViolation("TOOL_CALL_END missing toolCallId")
            }
            var tools = runDict["tools"]?.objectValue ?? [:]
            guard var entry = tools[callId]?.objectValue else {
                throw DurableError.protocolViolation("TOOL_CALL_END for unknown toolCallId \(callId)")
            }
            entry["status"] = .string("pending")
            tools[callId] = .object(entry)
            runDict["tools"] = .object(tools)

        case "TOOL_CALL_RESULT":
            guard let callId = eventDict["toolCallId"]?.stringValue,
                  let messageId = eventDict["messageId"]?.stringValue,
                  let content = eventDict["content"] else {
                throw DurableError.protocolViolation("TOOL_CALL_RESULT missing required fields")
            }
            var tools = runDict["tools"]?.objectValue ?? [:]
            guard var entry = tools[callId]?.objectValue else {
                throw DurableError.protocolViolation("TOOL_CALL_RESULT for unknown toolCallId \(callId)")
            }
            entry["status"] = .string("completed")
            entry["result"] = event
            tools[callId] = .object(entry)
            runDict["tools"] = .object(tools)
            next.messagesProjection.append(.object([
                "id": .string(messageId),
                "role": .string("tool"),
                "toolCallId": .string(callId),
                "content": content,
            ]))

        case "RUN_FINISHED":
            let outcome = eventDict["outcome"] ?? .object(["type": .string("success")])
            let outcomeType = outcome["type"]?.stringValue ?? "success"
            let status: String
            switch outcomeType {
            case "interrupt": status = "interrupted"
            case "cancelled": status = "cancelled"
            case "success": status = "completed"
            default: status = "unknown"
            }
            runDict["status"] = .string(status)
            runDict["outcome"] = outcome
            if let interruptsArr = outcome["interrupts"]?.arrayValue {
                var interrupts = runDict["interrupts"]?.objectValue ?? [:]
                for item in interruptsArr {
                    guard let id = item["id"]?.stringValue, !id.isEmpty else {
                        throw DurableError.protocolViolation("interrupt entry missing id")
                    }
                    interrupts[id] = item
                }
                runDict["interrupts"] = .object(interrupts)
            }
            if runDict["openMessages"] != nil {
                runDict["openMessages"] = .array([])
            }
            if let seqId {
                next.runEndSeqs[runId] = seqId
            }

        case "RUN_ERROR":
            runDict["status"] = .string("failed")
            runDict["error"] = event
            if runDict["openMessages"] != nil {
                runDict["openMessages"] = .array([])
            }
            if let seqId {
                next.runEndSeqs[runId] = seqId
            }

        case "CUSTOM":
            guard let name = eventDict["name"]?.stringValue else {
                throw DurableError.protocolViolation("CUSTOM event missing name")
            }
            if name == "durable.frontend_tool.resolved" {
                try applyFrontendToolResolved(value: eventDict["value"], receiptRunId: runId, runs: &runs)
                // Re-fetch current runDict in case receiptRunId == previous_run_id
                runDict = runs[runId]?.objectValue ?? runDict
            } else if name == "durable.interrupt.resolved" {
                try applyInterruptResolved(value: eventDict["value"], resumeRunId: runId, runs: &runs)
                runDict = runs[runId]?.objectValue ?? runDict
            }
            // Unknown custom events are safely ignored while advancing cursor.

        case "RAW",
             "REASONING_START",
             "REASONING_MESSAGE_START",
             "REASONING_MESSAGE_CONTENT",
             "REASONING_MESSAGE_END",
             "REASONING_MESSAGE_CHUNK",
             "REASONING_END",
             "REASONING_ENCRYPTED_VALUE":
            // Ignored for public durable projection; cursor still advances safely.
            break

        default:
            // Forward-compatible AG-UI 1.x behavior: ignore unknown future events gracefully.
            break
        }

        runs[runId] = .object(runDict)
        next.runtimeProjection = .object(["runs": .object(runs)])
        return next
    }

    private static func applyFrontendToolResolved(
        value: JSONValue?,
        receiptRunId: String,
        runs: inout [String: JSONValue]
    ) throws {
        guard let receipts = value?["receipts"]?.arrayValue, !receipts.isEmpty else {
            throw DurableError.protocolViolation("durable.frontend_tool.resolved missing non-empty receipts")
        }
        // Validate every target before mutating any run.
        for item in receipts {
            guard let prevRunId = item["previous_run_id"]?.stringValue,
                  let callId = item["tool_call_id"]?.stringValue,
                  let priorTools = runs[prevRunId]?["tools"]?.objectValue,
                  priorTools[callId] != nil else {
                throw DurableError.protocolViolation("frontend tool receipt references unknown run or call")
            }
        }
        for item in receipts {
            let prevRunId = item["previous_run_id"]!.stringValue!
            let callId = item["tool_call_id"]!.stringValue!
            let status = item["status"]?.stringValue ?? "completed"

            var priorRun = runs[prevRunId]!.objectValue!
            var tools = priorRun["tools"]!.objectValue!
            var callDict = tools[callId]!.objectValue!
            callDict["status"] = .string(status)
            callDict["receipt_run_id"] = .string(receiptRunId)
            tools[callId] = .object(callDict)
            priorRun["tools"] = .object(tools)

            if var outcome = priorRun["outcome"]?.objectValue,
               var pending = outcome["pendingToolCallIds"]?.arrayValue {
                pending.removeAll { $0.stringValue == callId }
                outcome["pendingToolCallIds"] = .array(pending)
                priorRun["outcome"] = .object(outcome)
            }
            runs[prevRunId] = .object(priorRun)
        }
    }

    private static func applyInterruptResolved(
        value: JSONValue?,
        resumeRunId: String,
        runs: inout [String: JSONValue]
    ) throws {
        guard let change = value?.objectValue,
              let prevRunId = change["previous_run_id"]?.stringValue,
              let resolutions = change["resolutions"]?.arrayValue,
              !resolutions.isEmpty,
              var priorRun = runs[prevRunId]?.objectValue,
              var interrupts = priorRun["interrupts"]?.objectValue else {
            throw DurableError.protocolViolation("durable.interrupt.resolved missing valid target or resolutions")
        }
        for res in resolutions {
            guard let intId = res["interrupt_id"]?.stringValue,
                  let status = res["status"]?.stringValue,
                  interrupts[intId] != nil else {
                throw DurableError.protocolViolation("interrupt resolution references unknown interrupt_id")
            }
            var entry = interrupts[intId]!.objectValue!
            entry["status"] = .string(status)
            entry["resume_run_id"] = .string(resumeRunId)
            interrupts[intId] = .object(entry)
        }
        priorRun["interrupts"] = .object(interrupts)
        runs[prevRunId] = .object(priorRun)
    }
}
