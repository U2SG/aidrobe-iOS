import Foundation

// MARK: - Frontend Tool Execution Contract

public enum FrontendToolExecutionOutcome: Sendable, Equatable {
    /// Device successfully executed the action (`{"acknowledged":true}`).
    case acknowledged
    /// Device declined or view was unavailable (`{"acknowledged":false}`).
    case declined
    /// Device encountered an execution failure (sends standard Tool Message with `error` + empty `content`).
    case failed(String)

    public var messageContent: String {
        switch self {
        case .acknowledged: #"{"acknowledged":true}"#
        case .declined: #"{"acknowledged":false}"#
        case .failed: ""
        }
    }

    public var errorText: String? {
        if case let .failed(reason) = self { return reason }
        return nil
    }
}

/// Native device handler for one allowlisted frontend tool (e.g. `ui.focus_garment_slot`).
public protocol FrontendToolExecutor: Sendable {
    var toolName: String { get }
    func execute(argumentsJSON: String, callId: String, runId: String) async -> FrontendToolExecutionOutcome
}

/// Registry holding native device tool implementations and intersecting them with `GET /platform/v1/tools`.
public struct FrontendToolRegistry: Sendable {
    private var handlers: [String: any FrontendToolExecutor]

    public init(executors: [any FrontendToolExecutor] = []) {
        var map: [String: any FrontendToolExecutor] = [:]
        for executor in executors {
            map[executor.toolName] = executor
        }
        self.handlers = map
    }

    public mutating func register(_ executor: any FrontendToolExecutor) {
        handlers[executor.toolName] = executor
    }

    public func executor(named name: String) -> (any FrontendToolExecutor)? {
        handlers[name]
    }

    /// Computes `serverTools ∩ localRegistry` scoped to `productCode` (when supplied on manifests)
    /// and returns the AG-UI tool declarations to send in `RunAgentInput.tools`.
    public func intersect(serverCatalog: [ToolManifest], productCode: String? = nil) -> [ToolManifest] {
        serverCatalog.filter { tool in
            guard tool.isFrontendTool, handlers[tool.name] != nil else { return false }
            if let productCode, let manifestProduct = tool.productCode, manifestProduct != productCode {
                return false
            }
            return true
        }
    }
}

/// Interrupt resolution supplied by the user for one pending interrupt ID.
public struct InterruptResolutionInput: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        case resolved
        case cancelled
    }

    public let interruptId: String
    public let status: Status
    public let payload: JSONValue?

    public init(interruptId: String, status: Status, payload: JSONValue? = nil) {
        self.interruptId = interruptId
        self.status = status
        self.payload = payload
    }

    public func toJSON() -> JSONValue {
        var obj: [String: JSONValue] = [
            "interruptId": .string(interruptId),
            "status": .string(status.rawValue),
        ]
        if let payload {
            obj["payload"] = payload
        }
        return .object(obj)
    }
}

// MARK: - Observable Session Snapshot (published to MainActor UI)

public enum DurableConnectionState: Sendable, Equatable {
    case idle
    case connecting
    case live
    case backgrounded
    case reconnecting(attempt: Int, message: String?)
    case unavailable(code: String?, message: String)
    case upgradeRequired(serverDigest: String)
}

public struct DurableSessionSnapshot: Sendable, Equatable {
    public let scope: DurableThreadScope
    public let threadGeneration: String?
    public let appliedSeq: Int64
    public let connectionState: DurableConnectionState
    public let projection: ThreadProjectionState
    public let enabledFrontendTools: [ToolManifest]
    public let hasPendingRunIntent: Bool
    /// Non-nil when a live stream dropped mid-run before receiving a terminal event.
    public let interruptedRunIds: Set<String>
    /// True when the server definitively reported this Thread missing or expired (HTTP 404 or 410->404).
    public let isThreadUnavailable: Bool

    public init(
        scope: DurableThreadScope,
        threadGeneration: String?,
        appliedSeq: Int64,
        connectionState: DurableConnectionState,
        projection: ThreadProjectionState,
        enabledFrontendTools: [ToolManifest],
        hasPendingRunIntent: Bool,
        interruptedRunIds: Set<String>,
        isThreadUnavailable: Bool = false
    ) {
        self.scope = scope
        self.threadGeneration = threadGeneration
        self.appliedSeq = appliedSeq
        self.connectionState = connectionState
        self.projection = projection
        self.enabledFrontendTools = enabledFrontendTools
        self.hasPendingRunIntent = hasPendingRunIntent
        self.interruptedRunIds = interruptedRunIds
        self.isThreadUnavailable = isThreadUnavailable
    }
}

// MARK: - DurableThreadSession Actor

/// Serialized Thread-level owner implementing Durable Agent OS v2.1:
/// - Single live `ThreadSubscription` per active Thread (reused across multiple `POST /runs`).
/// - Atomic cursor + generation + projection persistence via `ThreadSequenceGuard`.
/// - 410 `cursor_expired` / generation-mismatch automatic Snapshot Resync.
/// - Repeated-truncation diagnostic `POST /replay` + 503 safe retention (no duplicate writes).
/// - Frontend tool allowlist intersection, 8s execution budget, dedupe across foreground/background, and receipt run submission.
/// - Cross-device Interrupt resolution and dismissal.
/// - iOS background suspension (persists cursor without cancelling server runs) and foreground catch-up.
public actor DurableThreadSession {
    public struct Configuration: Sendable {
        public var acceptPreference: DurableAPIClient.SubscriptionAcceptPreference
        public var baseReconnectDelay: Duration
        public var maxReconnectDelay: Duration
        public var maxReconnectAttempts: Int?
        public var defaultToolTimeoutMs: Int
        public var autoExecuteFrontendTools: Bool
        public var autoSubmitToolReceipts: Bool

        public init(
            acceptPreference: DurableAPIClient.SubscriptionAcceptPreference = .preferProtobuf,
            baseReconnectDelay: Duration = .milliseconds(400),
            maxReconnectDelay: Duration = .seconds(15),
            maxReconnectAttempts: Int? = nil,
            defaultToolTimeoutMs: Int = 8_000,
            autoExecuteFrontendTools: Bool = true,
            autoSubmitToolReceipts: Bool = true
        ) {
            self.acceptPreference = acceptPreference
            self.baseReconnectDelay = baseReconnectDelay
            self.maxReconnectDelay = maxReconnectDelay
            self.maxReconnectAttempts = maxReconnectAttempts
            self.defaultToolTimeoutMs = defaultToolTimeoutMs
            self.autoExecuteFrontendTools = autoExecuteFrontendTools
            self.autoSubmitToolReceipts = autoSubmitToolReceipts
        }
    }

    public let scope: DurableThreadScope
    private let client: DurableAPIClient
    private let storage: any DurableThreadStorage
    private let configuration: Configuration
    private var toolRegistry: FrontendToolRegistry
    private var enabledFrontendTools: [ToolManifest] = []

    private var guardState: ThreadSequenceGuard
    private var isMutatingGuard = false
    private var guardWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasLoadedFromStorage = false
    private var isInvalidated = false
    private var isThreadUnavailable = false
    private var connectionState: DurableConnectionState = .idle
    private var subscriptionTask: Task<Void, Never>?
    private var subscriptionGenerationToken = UUID()
    private var interruptedRunIds: Set<String> = []
    private var activeToolExecutionCalls: Set<String> = []

    // Tracks consecutive stream drops at the exact same `appliedSeq` to trigger read-only replay diagnosis.
    private var lastTruncationSeq: Int64?
    private var sameSeqTruncationCount = 0

    // Subscribers observing immutable UI snapshots.
    private var observers: [UUID: AsyncStream<DurableSessionSnapshot>.Continuation] = [:]

    public init(
        scope: DurableThreadScope,
        client: DurableAPIClient,
        storage: any DurableThreadStorage = DurableThreadFileStore.shared,
        toolRegistry: FrontendToolRegistry = FrontendToolRegistry(),
        configuration: Configuration = Configuration()
    ) {
        self.scope = scope
        self.client = client
        self.storage = storage
        self.toolRegistry = toolRegistry
        self.configuration = configuration
        self.guardState = ThreadSequenceGuard(record: PersistedThreadRecord(scope: scope))
    }

    // MARK: - Snapshots & Observation

    public func currentSnapshot() -> DurableSessionSnapshot {
        DurableSessionSnapshot(
            scope: scope,
            threadGeneration: guardState.threadGeneration,
            appliedSeq: guardState.appliedSeq,
            connectionState: connectionState,
            projection: guardState.projection,
            enabledFrontendTools: enabledFrontendTools,
            hasPendingRunIntent: guardState.record.pendingRunIntent != nil,
            interruptedRunIds: interruptedRunIds,
            isThreadUnavailable: isThreadUnavailable
        )
    }

    public func updates() -> AsyncStream<DurableSessionSnapshot> {
        let id = UUID()
        let initial = currentSnapshot()
        return AsyncStream { continuation in
            observers[id] = continuation
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeObserver(id) }
            }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func publish() {
        let snapshot = currentSnapshot()
        for continuation in observers.values {
            continuation.yield(snapshot)
        }
    }

    // MARK: - Tool Discovery & Registration

    public func registerToolExecutor(_ executor: any FrontendToolExecutor) {
        toolRegistry.register(executor)
    }

    /// Queries `GET /platform/v1/tools` and activates the intersection with local device executors.
    @discardableResult
    public func refreshToolCatalog() async throws -> [ToolManifest] {
        try requireNotInvalidated()
        let catalog = try await client.listTools()
        try requireNotInvalidated()
        enabledFrontendTools = toolRegistry.intersect(serverCatalog: catalog.tools, productCode: scope.productCode)
        publish()
        return enabledFrontendTools
    }

    // MARK: - Lifecycle: Open / Create / Background / Foreground / Close / Invalidate

    /// Loads persisted cursor/generation, resyncs legacy cursor-without-generation records,
    /// and starts the single `ThreadSubscription` from the last applied cursor (D-26).
    public func open() async throws {
        try requireNotInvalidated()
        try await loadIfNeeded()
        try requireNotInvalidated()
        if guardState.record.requiresLegacySnapshotResync {
            try await resyncSnapshot(urlPath: nil)
        }
        try requireNotInvalidated()
        ensureSingleSubscription()
    }

    /// Creates a brand-new Thread via `POST /platform/v1/threads` and launches the
    /// subscription concurrently with the initial run (D-27).
    @discardableResult
    public func createThread(productCode: String? = DurableProtocol.productCode) async throws -> ThreadInfo {
        try requireNotInvalidated()
        try await loadIfNeeded()
        try requireNotInvalidated()
        let info = try await client.createThread(threadId: scope.threadId, productCode: productCode)
        try requireNotInvalidated()
        try await updateGuardRecord { rec in
            if rec.threadGeneration != nil && rec.threadGeneration != info.threadGeneration {
                rec.appliedSeq = 0
                rec.projection = .empty
                rec.handledToolCalls = [:]
                rec.pendingRunIntent = nil
            }
            rec.threadGeneration = info.threadGeneration
        }
        isThreadUnavailable = false
        ensureSingleSubscription()
        publish()
        return info
    }

    /// Suspends the live stream when iOS moves to the background.
    /// Persists the applied cursor and deliberately does NOT cancel any server run.
    public func enterBackground() async {
        guard !isInvalidated else { return }
        stopSubscription()
        connectionState = .backgrounded
        try? await withGuardLock {
            try await self.persistIfValid(self.guardState.record)
        }
        guard !isInvalidated else { return }
        publish()
    }

    /// Resumes the single subscription from the persisted applied cursor when returning to foreground.
    public func enterForeground() async throws {
        try requireNotInvalidated()
        guard !isThreadUnavailable else { return }
        try await loadIfNeeded()
        try requireNotInvalidated()
        if guardState.record.requiresLegacySnapshotResync {
            try await resyncSnapshot(urlPath: nil)
        }
        try requireNotInvalidated()
        ensureSingleSubscription()
    }

    /// Closes the local subscription (e.g., switching threads). Never cancels server runs.
    public func close() {
        stopSubscription()
        connectionState = .idle
        publish()
    }

    /// Permanently invalidates this session for account change / sign-out / clear-data.
    /// Cancels and awaits the live subscription loop, drains any in-flight storage write,
    /// finishes all snapshot observers, and blocks all future API calls or persistence writes.
    /// Deliberately does NOT POST `/cancel` to the server. Idempotent.
    public func invalidate() async {
        isInvalidated = true
        let runningSubscription = subscriptionTask
        stopSubscription()
        connectionState = .idle
        let activeObservers = Array(observers.values)
        observers.removeAll()
        for continuation in activeObservers {
            continuation.finish()
        }
        await runningSubscription?.value
        // Drain any in-flight storage transaction before caller removes persisted files.
        try? await withGuardLock {}
    }

    private func requireNotInvalidated() throws {
        if isInvalidated {
            throw CancellationError()
        }
    }

    private func persistIfValid(_ record: PersistedThreadRecord) async throws {
        guard !isInvalidated else { throw CancellationError() }
        try await storage.save(record)
        guard !isInvalidated else { return }
        if let conversationId = record.projection.domainCommit?.askConversationRevision?.aggregateId,
           !conversationId.isEmpty {
            let binding = DurableConversationThreadBinding(
                serverURL: record.scope.serverURL,
                accountId: record.scope.accountId,
                productCode: record.scope.productCode,
                conversationId: conversationId,
                threadId: record.scope.threadId,
                threadGeneration: record.threadGeneration
            )
            try? await storage.saveConversationBinding(binding)
        }
    }

    // MARK: - Submitting Runs

    /// Sends a user Ask turn on this Thread, reusing the single active subscription.
    /// Supports optimistic concurrency via `If-Match` and/or `execution.domain_preconditions`.
    @discardableResult
    public func sendAsk(
        question: String,
        runId: String = UUID().uuidString,
        idempotencyKey: String = UUID().uuidString,
        includeConversationPrecondition: Bool = true,
        sendBothHeaderAndBodyPrecondition: Bool = false,
        extraTrailingMessages: [JSONValue] = [],
        initialConversationPrecondition: DomainPrecondition? = nil,
        textMaterials: [AskTextMaterial] = [],
        referenceImages: [AskImageMaterial] = [],
        materialScope: AskMaterialScopeCommand? = nil
    ) async throws -> AcceptedRunResponse {
        try requireNotInvalidated()
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2000 else {
            throw DurableError.invalidRequest("Ask question must be 1..2000 characters")
        }
        try await loadIfNeeded()
        ensureSingleSubscription()

        try AskTextMaterial.validate(textMaterials)
        try AskImageMaterial.validate(referenceImages)
        guard textMaterials.count + referenceImages.count <= AskTextMaterial.maxCount else {
            throw DurableError.invalidRequest("Too many reference materials")
        }
        // The server owns history. Never resend old private image/document
        // bytes merely because a previous user message appears in projection.
        var messages = guardState.projection.messagesProjection.map { message in
            guard var fields = message.objectValue, fields["role"]?.stringValue == "user",
                  let parts = fields["content"]?.arrayValue else { return message }
            fields["content"] = .string(parts.compactMap { part in
                part["type"]?.stringValue == "text" ? part["text"]?.stringValue : nil
            }.joined())
            return .object(fields)
        }
        messages.append(contentsOf: extraTrailingMessages)
        let materialParts = textMaterials.map(\.contentPart) + referenceImages.map(\.contentPart)
        if let materialScope {
            guard (materialScope.mode == .retain) == !materialParts.isEmpty else {
                throw DurableError.invalidRequest("Retain requires new materials; reuse and clear require none")
            }
        }
        let content: JSONValue = materialParts.isEmpty ? .string(trimmed) : .array(
            [.object(["type": .string("text"), "text": .string(trimmed)])] + materialParts
        )
        messages.append(.object([
            "id": .string(UUID().uuidString),
            "role": .string("user"),
            "content": content,
        ]))

        var inputObj: [String: JSONValue] = [
            "threadId": .string(scope.threadId),
            "runId": .string(runId),
            "protocolVersion": .string(DurableProtocol.protocolVersion),
            "messages": .array(messages),
        ]
        if !enabledFrontendTools.isEmpty {
            inputObj["tools"] = .array(enabledFrontendTools.map { $0.toAGUIToolDeclaration() })
        }
        if let materialScope {
            inputObj["forwardedProps"] = .object(["aidrobe_material_scope": materialScope.payload])
        }

        var ifMatchHeader: String?
        var execution: DurableExecutionOptions?
        if includeConversationPrecondition {
            if let convRev = guardState.projection.domainCommit?.askConversationRevision {
                if let initialConversationPrecondition,
                   initialConversationPrecondition.aggregateId.lowercased() != convRev.aggregateId.lowercased() {
                    throw DurableError.invalidRequest("The selected conversation belongs to a different Durable Thread")
                }
                ifMatchHeader = try DurableETag.format(revision: convRev.revision)
                if sendBothHeaderAndBodyPrecondition {
                    let precondition = try DomainPrecondition(
                        aggregateType: convRev.aggregateType,
                        aggregateId: convRev.aggregateId,
                        expectedRevision: convRev.revision
                    )
                    execution = DurableExecutionOptions(domainPreconditions: [precondition])
                }
            } else if let initialConversationPrecondition {
                // A legacy Ask conversation has no Durable Thread projection yet.
                // Carry its optimistic revision in the existing execution contract;
                // the backend validates ownership/revision and binds it on commit.
                execution = DurableExecutionOptions(domainPreconditions: [initialConversationPrecondition])
            }
        }

        let requestPayload = try DurableRunRequest(input: .object(inputObj), execution: execution)
        let body = try requestPayload.toJSON()
        guard try body.encodedData().count <= 256 * 1024 else {
            throw DurableError.invalidRequest("Run input exceeds 256 KiB")
        }
        return try await submitRun(
            body: body,
            runId: runId,
            idempotencyKey: idempotencyKey,
            ifMatch: ifMatchHeader
        )
    }

    /// Starts an observation Run for an existing import task or try-on asset.
    /// Sends empty `messages` and omits `tools`, `resume`, `domain_preconditions`, and `If-Match`.
    @discardableResult
    public func observeResource(
        kind: ObserveKind,
        resourceId: String,
        runId: String = UUID().uuidString,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> AcceptedRunResponse {
        try requireNotInvalidated()
        try await loadIfNeeded()
        ensureSingleSubscription()

        let input: JSONValue = .object([
            "threadId": .string(scope.threadId),
            "runId": .string(runId),
            "messages": .array([]),
        ])
        let target = try ObserveTarget(kind: kind, resourceId: resourceId)
        let payload = try DurableRunRequest(
            input: input,
            execution: DurableExecutionOptions(observe: target)
        )
        return try await submitRun(
            body: try payload.toJSON(),
            runId: runId,
            idempotencyKey: idempotencyKey,
            ifMatch: nil
        )
    }

    /// Submits a receipt-only Run answering every pending frontend tool call for this Thread.
    @discardableResult
    public func submitFrontendToolReceipts(
        _ receipts: [FrontendToolReceiptRecord],
        runId: String = UUID().uuidString,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> AcceptedRunResponse {
        try requireNotInvalidated()
        guard !receipts.isEmpty else {
            throw DurableError.invalidRequest("at least one frontend tool receipt is required")
        }
        try await loadIfNeeded()
        ensureSingleSubscription()

        var messages = guardState.projection.messagesProjection
        // Ensure the assistant toolCalls message precedes the answering tool messages when not already present.
        let existingToolCallIDs = Set(messages.flatMap { msg -> [String] in
            msg["toolCalls"]?.arrayValue?.compactMap { $0["id"]?.stringValue } ?? []
        })
        let missingAssistantCalls = receipts.filter { !existingToolCallIDs.contains($0.toolCallId) }
        if !missingAssistantCalls.isEmpty {
            let toolCallsJSON: [JSONValue] = missingAssistantCalls.map { r in
                .object([
                    "id": .string(r.toolCallId),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(r.toolCallName),
                        "arguments": .string(r.argumentsJSON),
                    ]),
                ])
            }
            messages.append(.object([
                "id": .string("proposal-\(missingAssistantCalls[0].previousRunId)"),
                "role": .string("assistant"),
                "toolCalls": .array(toolCallsJSON),
            ]))
        }

        for receipt in receipts {
            var toolMsg: [String: JSONValue] = [
                "id": .string(receipt.messageId),
                "role": .string("tool"),
                "toolCallId": .string(receipt.toolCallId),
                "content": .string(receipt.content),
            ]
            if let error = receipt.error {
                toolMsg["error"] = .string(error)
            }
            messages.append(.object(toolMsg))
        }

        let input: JSONValue = .object([
            "threadId": .string(scope.threadId),
            "runId": .string(runId),
            "protocolVersion": .string(DurableProtocol.protocolVersion),
            "messages": .array(messages),
        ])
        let payload = try DurableRunRequest(input: input)
        let accepted = try await submitRun(
            body: try payload.toJSON(),
            runId: runId,
            idempotencyKey: idempotencyKey,
            ifMatch: nil
        )
        try await updateGuardRecord { rec in
            for receipt in receipts {
                let updated = FrontendToolReceiptRecord(
                    threadGeneration: receipt.threadGeneration,
                    previousRunId: receipt.previousRunId,
                    toolCallId: receipt.toolCallId,
                    toolCallName: receipt.toolCallName,
                    argumentsJSON: receipt.argumentsJSON,
                    messageId: receipt.messageId,
                    content: receipt.content,
                    error: receipt.error,
                    submitted: true
                )
                rec.handledToolCalls[updated.dedupeKey] = updated
            }
        }
        return accepted
    }

    /// Queries the authoritative server status of an interrupt (`GET /platform/v1/interrupts/{id}`).
    public func inspectInterrupt(interruptId: String) async throws -> InterruptInfo {
        try requireNotInvalidated()
        return try await client.getInterrupt(interruptId: interruptId)
    }

    /// Resumes the latest interrupted Run with a complete bundle covering every interrupt ID of that Run.
    /// Expired interrupts may only be answered with `.cancelled`.
    @discardableResult
    public func resumeInterrupts(
        forRunId interruptedRunId: String? = nil,
        resolutions: [InterruptResolutionInput],
        newRunId: String = UUID().uuidString,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> AcceptedRunResponse {
        try requireNotInvalidated()
        try await loadIfNeeded()
        ensureSingleSubscription()

        let targetRun: ProjectedRun
        if let interruptedRunId {
            guard let found = guardState.projection.runs[interruptedRunId], found.status == "interrupted" else {
                throw DurableError.invalidRequest("run \(interruptedRunId) is not interrupted")
            }
            targetRun = found
        } else {
            guard let latest = guardState.projection.latestPendingInterruptedRun else {
                throw DurableError.invalidRequest("no pending interrupted run to resume")
            }
            targetRun = latest
        }

        guard newRunId != targetRun.runId else {
            throw DurableError.invalidRequest("resume requires a new runId distinct from \(targetRun.runId)")
        }

        let expectedIds = Set(targetRun.interrupts.map(\.id))
        let suppliedIds = resolutions.map(\.interruptId)
        guard suppliedIds.count == Set(suppliedIds).count, Set(suppliedIds) == expectedIds else {
            throw DurableError.invalidRequest("resume must cover every interrupt of run \(targetRun.runId) exactly once")
        }

        // Verify expiration locally before posting: expired interrupts can only be cancelled.
        let byId = Dictionary(uniqueKeysWithValues: targetRun.interrupts.map { ($0.id, $0) })
        for resolution in resolutions {
            if resolution.status == .resolved,
               let expiresAt = byId[resolution.interruptId]?.expiresAt,
               let expDate = JSONCoding.parseDate(expiresAt),
               expDate <= Date() {
                throw DurableError.invalidRequest("expired interrupt \(resolution.interruptId) can only be cancelled")
            }
        }

        var inputObj: [String: JSONValue] = [
            "threadId": .string(scope.threadId),
            "runId": .string(newRunId),
            "protocolVersion": .string(DurableProtocol.protocolVersion),
            "messages": .array(guardState.projection.messagesProjection),
            "state": guardState.projection.stateProjection,
            "resume": .array(resolutions.map { $0.toJSON() }),
        ]
        if !enabledFrontendTools.isEmpty {
            inputObj["tools"] = .array(enabledFrontendTools.map { $0.toAGUIToolDeclaration() })
        }

        let payload = try DurableRunRequest(input: .object(inputObj))
        do {
            return try await submitRun(
                body: try payload.toJSON(),
                runId: newRunId,
                idempotencyKey: idempotencyKey,
                ifMatch: nil
            )
        } catch let error as DurableError {
            if case .conflict = error {
                // Another device may have resolved this interrupt already; refresh snapshot state.
                try? await resyncSnapshot(urlPath: nil)
            }
            throw error
        }
    }

    /// Retries a previously persisted pending run intent (reusing the exact original `Idempotency-Key` & `runId`)
    /// after a lost initial HTTP 202 response.
    @discardableResult
    public func retryPendingRunIntent() async throws -> AcceptedRunResponse? {
        try requireNotInvalidated()
        try await loadIfNeeded()
        guard let intent = guardState.record.pendingRunIntent else { return nil }
        return try await submitRun(
            body: intent.requestBody,
            runId: intent.runId,
            idempotencyKey: intent.idempotencyKey,
            ifMatch: intent.ifMatch
        )
    }

    /// Explicitly cancels an active Run (`POST /platform/v1/runs/{run_id}/cancel`).
    /// After receiving 202, continues consuming the subscription until the terminal event arrives.
    @discardableResult
    public func cancelRun(runId: String) async throws -> RunStatusInfo {
        try requireNotInvalidated()
        try await loadIfNeeded()
        do {
            return try await client.cancelRun(runId: runId, threadGeneration: guardState.threadGeneration)
        } catch let DurableError.cursorExpired(snapshotURL, failure) {
            try await handleExpiredCursor(snapshotURLPath: snapshotURL)
            throw DurableError.cursorExpired(
                snapshotURLPath: snapshotURL,
                failure: failure
            )
        }
    }

    /// Read-only paginated replay (optionally traversing verified archive when `allowArchive` is true).
    public func replayHistory(
        afterSeq: Int64 = 0,
        throughSeq: Int64? = nil,
        limit: Int = 128,
        allowArchive: Bool = false
    ) async throws -> ReplayResponse {
        try requireNotInvalidated()
        try await loadIfNeeded()
        let req = try ReplayRequest(
            afterSeq: afterSeq,
            throughSeq: throughSeq,
            limit: limit,
            allowArchive: allowArchive
        )
        do {
            return try await client.replayThread(
                threadId: scope.threadId,
                request: req,
                threadGeneration: guardState.threadGeneration
            )
        } catch let DurableError.cursorExpired(snapshotURL, failure) {
            if !allowArchive {
                try await handleExpiredCursor(snapshotURLPath: snapshotURL)
            }
            throw DurableError.cursorExpired(snapshotURLPath: snapshotURL, failure: failure)
        }
    }

    /// Forces a snapshot fetch and atomic installation.
    public func resyncSnapshot(urlPath: String? = nil) async throws {
        try requireNotInvalidated()
        let snapshot: ThreadSnapshotResponse
        if let urlPath, !urlPath.isEmpty {
            snapshot = try await client.getSnapshot(urlPath: urlPath)
        } else {
            snapshot = try await client.getSnapshot(threadId: scope.threadId)
        }
        try requireNotInvalidated()
        try await withGuardLock {
            try self.requireNotInvalidated()
            var working = guardState
            try await working.installSnapshot(
                threadGeneration: snapshot.threadGeneration,
                throughSeqId: snapshot.throughSeqId,
                projection: snapshot.projection,
                persist: { @Sendable [self] record in
                    try await self.persistIfValid(record)
                }
            )
            guardState = working
        }
        interruptedRunIds.removeAll()
        lastTruncationSeq = nil
        sameSeqTruncationCount = 0
        publish()
    }

    // MARK: - Internal Run Submission

    private func submitRun(
        body: JSONValue,
        runId: String,
        idempotencyKey: String,
        ifMatch: String?
    ) async throws -> AcceptedRunResponse {
        let intent = PendingRunIntent(
            threadGeneration: guardState.threadGeneration,
            idempotencyKey: idempotencyKey,
            runId: runId,
            requestBody: body,
            ifMatch: ifMatch
        )
        try await updateGuardRecord { $0.pendingRunIntent = intent }
        publish()

        do {
            let accepted = try await client.acceptRun(
                threadId: scope.threadId,
                body: body,
                idempotencyKey: idempotencyKey,
                ifMatch: ifMatch,
                threadGeneration: guardState.threadGeneration
            )
            // Clear pending intent once accepted; client projection still advances only from applied cursor.
            try await updateGuardRecord { rec in
                if rec.pendingRunIntent?.idempotencyKey == idempotencyKey {
                    rec.pendingRunIntent = nil
                }
            }
            publish()
            return accepted
        } catch let DurableError.cursorExpired(snapshotURL, failure) {
            try await handleExpiredCursor(snapshotURLPath: snapshotURL)
            throw DurableError.cursorExpired(snapshotURLPath: snapshotURL, failure: failure)
        } catch let DurableError.preconditionMismatch(failure) {
            // 412: refresh current projection so the user can decide how to proceed.
            try await updateGuardRecord { rec in
                if rec.pendingRunIntent?.idempotencyKey == idempotencyKey {
                    rec.pendingRunIntent = nil
                }
            }
            try? await resyncSnapshot(urlPath: nil)
            publish()
            throw DurableError.preconditionMismatch(failure)
        } catch let error as DurableError {
            // Keep pendingRunIntent on transport/timeout failures so caller can retry with same key;
            // drop on definitive 4xx refusals.
            switch error {
            case .network, .rateLimited, .serviceUnavailable:
                break
            default:
                try? await updateGuardRecord { rec in
                    if rec.pendingRunIntent?.idempotencyKey == idempotencyKey {
                        rec.pendingRunIntent = nil
                    }
                }
                publish()
            }
            throw error
        }
    }

    // MARK: - Single Subscription Loop

    private func loadIfNeeded() async throws {
        try requireNotInvalidated()
        guard !hasLoadedFromStorage else { return }
        if let saved = try await storage.load(scope: scope) {
            try requireNotInvalidated()
            guardState = ThreadSequenceGuard(record: saved)
        }
        hasLoadedFromStorage = true
        publish()
    }

    private func ensureSingleSubscription() {
        guard !isInvalidated else { return }
        if subscriptionTask != nil { return }
        let token = UUID()
        subscriptionGenerationToken = token
        subscriptionTask = Task { [weak self] in
            await self?.runSubscriptionLoop(token: token)
        }
    }

    private func stopSubscription() {
        subscriptionGenerationToken = UUID()
        subscriptionTask?.cancel()
        subscriptionTask = nil
    }

    private func runSubscriptionLoop(token: UUID) async {
        var attempt = 0

        while !Task.isCancelled && !isInvalidated && subscriptionGenerationToken == token {
            connectionState = attempt == 0 ? .connecting : .reconnecting(attempt: attempt, message: nil)
            publish()

            let cursorBeforeConnect = guardState.appliedSeq
            var receivedHeader = false
            var shouldReconnectImmediately = false

            do {
                let subscription = try await client.subscribeThread(
                    threadId: scope.threadId,
                    afterSeq: guardState.appliedSeq,
                    threadGeneration: guardState.threadGeneration,
                    preference: configuration.acceptPreference
                )
                guard !Task.isCancelled && !isInvalidated && subscriptionGenerationToken == token else { return }
                receivedHeader = true

                // Verify thread generation on the live stream response header.
                if let expectedGen = guardState.threadGeneration, expectedGen != subscription.threadGeneration {
                    try await handleExpiredCursor(snapshotURLPath: nil)
                    attempt = 0
                    continue
                }
                if guardState.threadGeneration == nil {
                    try await updateGuardRecord { $0.threadGeneration = subscription.threadGeneration }
                }

                connectionState = .live
                isThreadUnavailable = false
                attempt = 0
                publish()

                var gapTriggered = false
                for try await frame in subscription.frames {
                    guard !Task.isCancelled && !isInvalidated && subscriptionGenerationToken == token else { return }

                    let decision = try await withGuardLock {
                        try self.requireNotInvalidated()
                        var working = guardState
                        let result = try await working.receive(
                            frame,
                            connectionGeneration: subscription.threadGeneration,
                            persist: { @Sendable [self] record in
                                try await self.persistIfValid(record)
                            }
                        )
                        guardState = working
                        return result
                    }

                    switch decision {
                    case .deduplicated:
                        break

                    case .applied:
                        sameSeqTruncationCount = 0
                        lastTruncationSeq = nil
                        reconcileInterruptedRunsAfterProgress()
                        publish()
                        if configuration.autoExecuteFrontendTools {
                            await triggerPendingFrontendToolsIfNeeded()
                        }

                    case .gapDetected:
                        // Reopen stream from `appliedSeq` to fill the hole while keeping bounded buffer.
                        gapTriggered = true
                        shouldReconnectImmediately = true

                    case .generationMismatch:
                        try await handleExpiredCursor(snapshotURLPath: nil)
                        gapTriggered = true
                        shouldReconnectImmediately = true
                    }

                    if gapTriggered { break }
                }

                guard !Task.isCancelled && subscriptionGenerationToken == token else { return }
                if shouldReconnectImmediately {
                    continue
                }

                // Stream reached EOF cleanly without explicit close — treat as delivery truncation.
                markActiveRunsAsDeliveryInterrupted()
                let diagnosedUnavailable = await diagnoseRepeatedTruncationIfNeeded(
                    cursorAtStart: cursorBeforeConnect,
                    receivedHeader: receivedHeader
                )
                if diagnosedUnavailable {
                    attempt += 1
                    try await sleepBackoff(attempt: attempt)
                    continue
                }
                attempt += 1

            } catch is CancellationError {
                return
            } catch let DurableError.cursorExpired(snapshotURL, _) {
                do {
                    try await resyncSnapshot(urlPath: snapshotURL)
                    attempt = 0
                    continue
                } catch let snapError as DurableError {
                    if case .notFound = snapError {
                        // Expired cursor whose snapshot is also gone: genuinely expired/missing thread.
                        isThreadUnavailable = true
                        connectionState = .idle
                        publish()
                        subscriptionTask = nil
                        return
                    } else if snapError.isLedgerOrSnapshotUnavailable {
                        connectionState = .unavailable(code: extractCode(snapError), message: extractMessage(snapError))
                        publish()
                        attempt += 1
                    } else {
                        connectionState = .reconnecting(attempt: attempt + 1, message: extractMessage(snapError))
                        publish()
                        attempt += 1
                    }
                } catch {
                    attempt += 1
                }
            } catch let DurableError.schemaDigestMismatch(_, actual) {
                connectionState = .upgradeRequired(serverDigest: actual)
                publish()
                subscriptionTask = nil
                return
            } catch DurableError.unauthorized {
                connectionState = .idle
                publish()
                subscriptionTask = nil
                return
            } catch DurableError.notFound {
                // Definitive 404 (missing or expired Durable Thread): stop polling cleanly.
                isThreadUnavailable = true
                connectionState = .idle
                publish()
                subscriptionTask = nil
                return
            } catch let error as DurableError {
                if error.isLedgerOrSnapshotUnavailable || error.isAdapterDisabled {
                    // Preserve existing projection and cursor; do NOT retry business commands.
                    connectionState = .unavailable(code: extractCode(error), message: extractMessage(error))
                    publish()
                    attempt += 1
                } else if case .patchRejected = error {
                    // Per spec: if a state delta patch is rejected, re-fetch authoritative snapshot.
                    try? await resyncSnapshot(urlPath: nil)
                    attempt += 1
                } else if case .projectionInvalid = error {
                    try? await resyncSnapshot(urlPath: nil)
                    attempt += 1
                } else {
                    if receivedHeader {
                        markActiveRunsAsDeliveryInterrupted()
                        _ = await diagnoseRepeatedTruncationIfNeeded(
                            cursorAtStart: cursorBeforeConnect,
                            receivedHeader: receivedHeader
                        )
                    }
                    attempt += 1
                    connectionState = .reconnecting(attempt: attempt, message: extractMessage(error))
                    publish()
                }
            } catch {
                if receivedHeader {
                    markActiveRunsAsDeliveryInterrupted()
                }
                attempt += 1
                connectionState = .reconnecting(attempt: attempt, message: error.localizedDescription)
                publish()
            }

            if let maxAttempts = configuration.maxReconnectAttempts, attempt >= maxAttempts {
                subscriptionTask = nil
                return
            }
            do {
                try await sleepBackoff(attempt: attempt)
            } catch {
                return
            }
        }
    }

    private func handleExpiredCursor(snapshotURLPath: String?) async throws {
        stopSubscription()
        try await resyncSnapshot(urlPath: snapshotURLPath)
        ensureSingleSubscription()
    }

    private func markActiveRunsAsDeliveryInterrupted() {
        let nonTerminal = guardState.projection.runs.values
            .filter { !$0.isTerminal }
            .map(\.runId)
        for runId in nonTerminal {
            interruptedRunIds.insert(runId)
        }
        publish()
    }

    private func reconcileInterruptedRunsAfterProgress() {
        for run in guardState.projection.runs.values where run.isTerminal {
            interruptedRunIds.remove(run.runId)
        }
    }

    /// When a live stream truncates repeatedly at the exact same `appliedSeq`, probes
    /// `POST /replay` (read-only) to surface structured 503 `ledger_unavailable` errors
    /// while preserving existing projection and cursor.
    private func diagnoseRepeatedTruncationIfNeeded(cursorAtStart: Int64, receivedHeader: Bool) async -> Bool {
        guard receivedHeader else { return false }
        let currentSeq = guardState.appliedSeq
        if currentSeq == cursorAtStart {
            if lastTruncationSeq == currentSeq {
                sameSeqTruncationCount += 1
            } else {
                lastTruncationSeq = currentSeq
                sameSeqTruncationCount = 1
            }
        } else {
            lastTruncationSeq = currentSeq
            sameSeqTruncationCount = 1
        }

        guard sameSeqTruncationCount >= 2 else { return false }
        do {
            let req = try ReplayRequest(afterSeq: currentSeq, limit: 1, allowArchive: false)
            _ = try await client.replayThread(
                threadId: scope.threadId,
                request: req,
                threadGeneration: guardState.threadGeneration
            )
            return false
        } catch let DurableError.serviceUnavailable(code, failure) {
            connectionState = .unavailable(code: code, message: failure.message)
            publish()
            return true
        } catch let DurableError.cursorExpired(snapshotURL, _) {
            try? await resyncSnapshot(urlPath: snapshotURL)
            return false
        } catch {
            return false
        }
    }

    // MARK: - Frontend Tool Execution Pipeline

    /// Executes newly confirmed pending frontend tool calls once per `(threadGeneration, toolCallId)`
    /// with the manifest timeout budget (8 s default) and optionally submits the consolidated receipt Run.
    public func triggerPendingFrontendToolsIfNeeded() async {
        guard !isInvalidated else { return }
        let pendingCalls = guardState.projection.confirmedPendingFrontendToolCalls
        guard !pendingCalls.isEmpty else { return }

        let generation = guardState.threadGeneration ?? "unbounded"
        let manifestsByName = Dictionary(uniqueKeysWithValues: enabledFrontendTools.map { ($0.name, $0) })

        var newlyHandled = false
        for call in pendingCalls {
            let dedupeKey = "\(generation)|\(call.toolCallId)"
            if guardState.record.handledToolCalls[dedupeKey] != nil { continue }
            if activeToolExecutionCalls.contains(dedupeKey) { continue }
            activeToolExecutionCalls.insert(dedupeKey)
            defer { activeToolExecutionCalls.remove(dedupeKey) }

            let outcome: FrontendToolExecutionOutcome
            if let executor = toolRegistry.executor(named: call.toolCallName) {
                let timeoutMs = manifestsByName[call.toolCallName]?.timeoutMs ?? configuration.defaultToolTimeoutMs
                outcome = await runWithTimeout(milliseconds: timeoutMs) {
                    await executor.execute(
                        argumentsJSON: call.args,
                        callId: call.toolCallId,
                        runId: call.runId
                    )
                }
            } else {
                // Tool not in allowlisted local registry: decline safely without running arbitrary actions.
                outcome = .declined
            }

            let record = FrontendToolReceiptRecord(
                threadGeneration: generation,
                previousRunId: call.runId,
                toolCallId: call.toolCallId,
                toolCallName: call.toolCallName,
                argumentsJSON: call.args,
                content: outcome.messageContent,
                error: outcome.errorText,
                submitted: false
            )
            try? await updateGuardRecord { $0.handledToolCalls[record.dedupeKey] = record }
            newlyHandled = true
        }

        if newlyHandled && configuration.autoSubmitToolReceipts {
            // Submit one consolidated receipt Run covering every currently pending call on this Thread.
            let receiptsToSend: [FrontendToolReceiptRecord] = pendingCalls.compactMap { call in
                let key = "\(generation)|\(call.toolCallId)"
                return guardState.record.handledToolCalls[key]
            }
            if receiptsToSend.count == pendingCalls.count, receiptsToSend.contains(where: { !$0.submitted }) {
                _ = try? await submitFrontendToolReceipts(receiptsToSend)
            }
        }
    }

    private func runWithTimeout(
        milliseconds: Int,
        operation: @escaping @Sendable () async -> FrontendToolExecutionOutcome
    ) async -> FrontendToolExecutionOutcome {
        await withTaskGroup(of: FrontendToolExecutionOutcome?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(max(100, milliseconds)))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .failed("Device action timed out after \(milliseconds)ms")
        }
    }

    // MARK: - Guard Transaction Serialization

    private func withGuardLock<T>(_ operation: () async throws -> T) async throws -> T {
        while isMutatingGuard {
            await withCheckedContinuation { guardWaiters.append($0) }
        }
        isMutatingGuard = true
        defer {
            isMutatingGuard = false
            if !guardWaiters.isEmpty {
                guardWaiters.removeFirst().resume()
            }
        }
        return try await operation()
    }

    private func updateGuardRecord(_ mutate: (inout PersistedThreadRecord) -> Void) async throws {
        try await withGuardLock {
            try self.requireNotInvalidated()
            var candidate = guardState.record
            mutate(&candidate)
            try await self.persistIfValid(candidate)
            var working = guardState
            working.replaceCommittedRecord(candidate)
            guardState = working
        }
    }

    // MARK: - Backoff & Error Formatting

    private func sleepBackoff(attempt: Int) async throws {
        let baseNs = Double(configuration.baseReconnectDelay.components.seconds) * 1_000_000_000
            + Double(configuration.baseReconnectDelay.components.attoseconds) / 1_000_000_000
        let maxNs = Double(configuration.maxReconnectDelay.components.seconds) * 1_000_000_000
            + Double(configuration.maxReconnectDelay.components.attoseconds) / 1_000_000_000
        let factor = pow(2.0, Double(max(0, min(attempt - 1, 8))))
        let raw = min(maxNs, baseNs * factor)
        let jitter = Double.random(in: 0.8...1.2)
        let clampedMs = max(10, Int64((raw * jitter) / 1_000_000))
        try await Task.sleep(for: .milliseconds(clampedMs))
    }

    private func extractCode(_ error: DurableError) -> String? {
        switch error {
        case let .serviceUnavailable(code, _): code
        case let .http(f), let .notFound(f), let .conflict(f),
             let .preconditionMismatch(f), let .unsupportedProfileOrBinding(f),
             let .payloadTooLarge(f), let .misdirectedRegion(f), let .rateLimited(_, f),
             let .cursorExpired(_, f):
            f.code
        default: nil
        }
    }

    private func extractMessage(_ error: DurableError) -> String {
        switch error {
        case let .serviceUnavailable(_, f), let .http(f), let .notFound(f), let .conflict(f),
             let .preconditionMismatch(f), let .unsupportedProfileOrBinding(f),
             let .payloadTooLarge(f), let .misdirectedRegion(f), let .rateLimited(_, f),
             let .cursorExpired(_, f):
            return f.message
        case let .protocolViolation(m), let .patchRejected(m), let .projectionInvalid(m),
             let .invalidRequest(m), let .decoding(m):
            return m
        case .truncatedStream:
            return "Stream ended before terminal event"
        case let .frameTooLarge(size):
            return "Frame exceeds limit (\(size) bytes)"
        case let .schemaDigestMismatch(_, actual):
            return "Schema digest mismatch: \(actual)"
        case let .incompatibleProtocolVersion(ver):
            return "Incompatible protocol version: \(ver)"
        case .unauthorized:
            return "Unauthorized"
        case let .network(code):
            return "Network error (\(code.rawValue))"
        }
    }
}
