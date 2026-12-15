import AidrobeKit
import Foundation
import OSLog
import SwiftUI

/// Process-local user-perceived latency, never persisted or reconstructed
/// from historical timestamps. Missing observations remain nil.
struct AskRunTiming: Equatable {
    enum Milestone: String, Hashable {
        case firstActivity = "first_activity"
        case firstStreamText = "first_stream_text"
        case firstAnswerText = "first_answer_text"
        case terminal
        case canonicalHydration = "canonical_hydration"
        case firstStructuredComponent = "first_structured_component"
        case canonicalComponentsPresented = "canonical_components_presented"
    }

    let runID: String
    let startedAt: ContinuousClock.Instant
    private(set) var elapsedMilliseconds: [Milestone: Int64] = [:]
    var interrupted = false

    @discardableResult
    mutating func mark(_ milestone: Milestone, at now: ContinuousClock.Instant) -> Int64? {
        guard elapsedMilliseconds[milestone] == nil, now >= startedAt else { return nil }
        let parts = startedAt.duration(to: now).components
        let milliseconds = parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
        elapsedMilliseconds[milestone] = milliseconds
        return milliseconds
    }
}

/// Bridges the serialized `DurableThreadSession` actor to SwiftUI (`@MainActor`),
/// wiring capabilities discovery, native `ui.focus_garment_slot` routing,
/// domain-commit status, worker activity/subagent progress, and cross-device interrupts.
@MainActor
@Observable
final class DurableAskController {
    enum Availability: Equatable {
        case unknown
        case unavailable
        case upgradeRequired(serverDigest: String)
        case available(CapabilitiesResponse)
    }

    struct ResolvedDurableAnswer: Equatable, Sendable {
        let conversationID: String?
        let answerID: String?
        let question: String?
        let text: String
        let itemRefs: [String]
        let styling: Wire.StylingResponse?
        let weatherContexts: [Wire.AskWeatherContext]
        let tripIntent: Wire.AskTripIntent?
    }

    /// UI-only representation of the user's submitted turn. The Run ID is
    /// the same one passed to the existing durable admission path.
    struct SubmittedTurn: Equatable {
        let runID: String
        let question: String
        let previousAnswerID: String?
        let previousMessageIDs: Set<String>
        let previousCommitID: String?
        var createdAt: Date = .now
        var entryID: UUID? { UUID(uuidString: runID) }
    }

    private(set) var submittedTurn: SubmittedTurn?
    private(set) var runTiming: AskRunTiming?
    private var timingMessageIDs: Set<String> = []
    private let timingLogger = Logger(subsystem: "app.aidrobe.ios", category: "AskTiming")
    private(set) var availability: Availability = .unknown
    private(set) var capabilities: CapabilitiesResponse?
    private(set) var materialScope: AskMaterialScopeSummary?
    private(set) var isLoadingMaterialScope = false
    private(set) var materialScopeError: String?
    private var materialScopeToken = UUID()
    private(set) var materialHistory: [AskMaterialHistoryEntry] = []
    private(set) var materialHistoryNext: String?
    private(set) var isLoadingMaterialHistory = false
    private(set) var isRevokingMaterial = false
    private(set) var materialHistoryError: String?
    private var materialHistoryToken = UUID()
    private var materialRevocationToken = UUID()
    private(set) var snapshot: DurableSessionSnapshot?
    private(set) var focusedGarmentID: String?
    private(set) var focusRequestNonce = UUID()
    private(set) var cancellingRunIDs: Set<String> = []
    private(set) var actionError: String?
    private(set) var isSending = false
    private var isRetryingPending = false
    private var submissionAdmissionFailed = false
    private(set) var isInvalidated = false
    private(set) var activeThreadID: String?
    private(set) var activeConversationID: String?
    private var historyBinding: AskHistoryBinding?
    private var attachmentToken = UUID()
    private var conversationLookupToken: UUID?

    /// A server-authorized exact saved answer, not a guess from the order of
    /// UUIDs in a restored snapshot. A newer run or answer supersedes it.
    var historyProcessRunID: String? {
        guard let binding = historyBinding, activeThreadID == binding.threadId,
              confirmedAnswerID?.lowercased() == binding.answerId.lowercased(),
              runs.allSatisfy(\.isTerminal) else { return nil }
        return binding.runId
    }
    private(set) var resolvedAnswer: ResolvedDurableAnswer?
    private(set) var isResolvingAnswer = false
    private(set) var answerResolutionError: String?
    /// Controls whether `AskView` is currently on screen so `ui.focus_garment_slot`
    /// only acknowledges focus when the garment view is actually visible.
    var isViewVisible = false

    let client: DurableAPIClient
    private let api: APIClient
    private let storage: any DurableThreadStorage
    private let wardrobe: WardrobeStore
    private let serverURL: URL
    private let accountID: String
    private let sessionConfig: DurableThreadSession.Configuration
    let accountGeneration = AccountLocalData.generation

    private var session: DurableThreadSession?
    private var updatesTask: Task<Void, Never>?
    private var focusClearTask: Task<Void, Never>?
    private var invalidationTask: Task<Void, Never>?
    private var answerResolutionTask: Task<Void, Never>?
    private var submissionPersistenceTask: Task<Void, Error>?
    private var lastResolvedAnswerKey: String?
    private var requestedWardrobeRefreshForIDs: Set<String> = []

    private var isActiveAccount: Bool {
        !isInvalidated && accountGeneration == AccountLocalData.generation
    }

    /// Optional hook to verify whether a garment is part of the currently displayed styling outfit.
    var visibleStylingItemIDs: () -> Set<String> = { [] }
    /// Hook reusing `AskModel.garments(ids:snapshots:)` to resolve server item IDs into `AskGarment`s.
    var resolveGarments: ([String]) -> [AskGarment] = { _ in [] }
    /// Hook notified when a confirmed `ask_conversation` is resolved so `AskModel` renders the canonical Q&A immediately.
    var onConfirmedConversation: ((_ conversationID: String, _ answerID: String?, _ prefetched: Wire.AskConversationResponse?) async -> Void)?

    init(
        api: APIClient,
        wardrobe: WardrobeStore,
        accountID: String,
        streamingTransport: any HTTPStreamingTransport = URLSessionStreamingTransport(),
        storage: any DurableThreadStorage = DurableThreadFileStore.shared,
        configuration: DurableThreadSession.Configuration = .init()
    ) {
        self.api = api
        self.client = DurableAPIClient(api: api, streamingTransport: streamingTransport)
        self.storage = storage
        self.wardrobe = wardrobe
        self.serverURL = api.apiBaseURL
        self.accountID = accountID
        self.sessionConfig = configuration
    }

    // MARK: - Derived UI Properties

    var connectionState: DurableConnectionState {
        if case let .upgradeRequired(digest) = availability {
            return .upgradeRequired(serverDigest: digest)
        }
        return snapshot?.connectionState ?? .idle
    }

    var isDurableAskActive: Bool {
        if case let .available(caps) = availability { return caps.supportsAsk }
        return false
    }

    var domainCommit: DomainCommitProjection? {
        snapshot?.projection.domainCommit
    }

    /// Suppresses duplicate write buttons while a domain commit is `pending_sync` or `reconciling`.
    var suppressesDomainWrites: Bool {
        domainCommit?.status.suppressesWrites == true
    }

    var recommendedItemIDs: [String] {
        snapshot?.projection.recommendedItemIds ?? []
    }

    var recommendedGarments: [AskGarment] {
        resolveGarments(recommendedItemIDs)
    }

    var projectedMessages: [ProjectedMessage] {
        snapshot?.projection.messages ?? []
    }

    /// Identifies the server's generic commit acknowledgement on `TEXT_MESSAGE_CONTENT`.
    /// Preserved strictly as progress/commit metadata, never rendered as the final user-facing answer.
    static func isGenericSavedAck(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["已保存这条回答。", "已保存这条回答", "Answer saved."].contains(trimmed) { return true }
        // Exact server-generated acknowledgement grammars from decision_narrative
        // and grounded_text. Never remove an arbitrary prefix of real prose.
        return [
            #"^已保存这条回答。建议中引用的衣物包括[^。\r\n]+。$"#,
            #"^本次搭配建议已保存，关联了 [0-9]+ 件已核实的衣物。$"#,
            #"^Answer saved\. Referenced wardrobe items include [^.\r\n]+[.]$"#,
            #"^The recommendation has been saved with [0-9]+ verified wardrobe items\.$"#
        ].contains { trimmed.range(of: $0, options: .regularExpression) != nil }
    }

    /// Generic commit acknowledgement preserved as commit metadata only.
    var commitAckMetadata: String? {
        projectedMessages.last { $0.role == "assistant" && Self.isGenericSavedAck($0.content) }?.content
    }

    /// User-facing streamed messages excluding generic commit acknowledgements.
    /// Real streamed narratives and Track B error prefixes remain visible verbatim.
    var visibleProjectedMessages: [ProjectedMessage] {
        projectedMessages.filter { msg in
            guard msg.role == "user" || msg.role == "assistant" else { return false }
            if msg.role == "assistant", Self.isGenericSavedAck(msg.content) { return false }
            return true
        }
    }

    var confirmedConversationID: String? {
        domainCommit?.askConversationRevision?.aggregateId
    }

    var confirmedAnswerID: String? {
        snapshot?.projection.answerId
    }

    /// Active and recent runs sorted stably for the Worker Activity & Subagent section.
    var runs: [ProjectedRun] {
        guard let map = snapshot?.projection.runs else { return [] }
        return map.values.sorted { lhs, rhs in
            if lhs.isTerminal != rhs.isTerminal { return !lhs.isTerminal }
            return (lhs.endSeqId ?? Int64.max, lhs.runId) < (rhs.endSeqId ?? Int64.max, rhs.runId)
        }
    }

    var activeRuns: [ProjectedRun] {
        runs.filter { !$0.isTerminal }
    }

    var submittedTurnAwaitingProjection: Bool {
        guard let turn = submittedTurn else { return false }
        return confirmedAnswerID == turn.previousAnswerID && domainCommit?.id == turn.previousCommitID
    }

    var submittedRun: ProjectedRun? {
        submittedTurn.flatMap { turn in runs.first { $0.runId == turn.runID } }
    }

    /// Admission success is not completion. Keep the composer guarded until
    /// a real terminal event arrives, or a definitive admission failure.
    var hasUnsettledSubmission: Bool {
        guard submittedTurn != nil else { return false }
        if let submittedRun { return !submittedRun.isTerminal }
        return isSending || !submissionAdmissionFailed || snapshot?.hasPendingRunIntent == true
    }

    private var isDurableAskCompatibleForSubmission: Bool {
        if case .upgradeRequired = availability { return false }
        return true
    }

    var canSubmitQuestion: Bool {
        guard isActiveAccount, isDurableAskCompatibleForSubmission, conversationLookupToken == nil,
              !isSending, !isRetryingPending, !suppressesDomainWrites, !isLoadingMaterialScope,
              !isRevokingMaterial else { return false }
        if capabilities?.supportsAskMaterialScope == true, activeThreadID != nil,
           materialScope == nil, snapshot?.isThreadUnavailable != true { return false }
        if snapshot?.isThreadUnavailable == true { return true }
        return !hasUnsettledSubmission && !isResolvingAnswer && snapshot?.hasPendingRunIntent != true
            && activeInterruptedRun == nil && activeRuns.isEmpty
            && !runs.contains { !$0.pendingToolCallIds.isEmpty }
    }

    /// Do not replay the prior turn's narrative while a follow-up is working.
    var currentTurnProjectedMessages: [ProjectedMessage] {
        guard let submittedTurn else { return visibleProjectedMessages }
        return visibleProjectedMessages.filter { !submittedTurn.previousMessageIDs.contains($0.id) }
    }

    /// A single Run-owned timeline row survives text deltas and canonical hydration.
    /// The canonical entry receives the same identity when the conversation is read.
    func provisionalEntry(canonicalEntryID: UUID?, garments: [AskGarment]) -> AskModel.Entry? {
        guard let turn = submittedTurn, let id = turn.entryID else { return nil }
        guard submittedTurnAwaitingProjection || canonicalEntryID == nil else { return nil }
        let awaitingNew = submittedTurnAwaitingProjection
        let resolved = resolvedAnswer.flatMap { answer in
            !awaitingNew && (confirmedAnswerID == nil || answer.answerID == confirmedAnswerID) ? answer : nil
        }
        let streamed = currentTurnProjectedMessages.filter { $0.role == "assistant" }
            .map(\.content).filter { !$0.isEmpty }.joined(separator: "\n\n")
        return AskModel.Entry(
            id: id, createdAt: turn.createdAt, question: turn.question,
            state: .answered(sessionID: nil, text: resolved?.text ?? streamed,
                             garments: awaitingNew ? [] : garments),
            styling: resolved?.styling, weatherContexts: resolved?.weatherContexts ?? [],
            tripIntent: resolved?.tripIntent
        )
    }

    /// Non-nil when the thread has a pending cross-device interrupt awaiting user decision.
    /// Automatically clears to `nil` when `durable.interrupt.resolved` arrives from any device.
    var activeInterruptedRun: ProjectedRun? {
        snapshot?.projection.latestPendingInterruptedRun
    }

    // MARK: - Capabilities & Lifecycle

    func probeCapabilities() async {
        guard isActiveAccount else { return }
        if case .available = availability { return }
        if case .upgradeRequired = availability { return }
        do {
            let caps = try await client.getCapabilities(productCode: DurableProtocol.productCode)
            guard isActiveAccount else { return }
            do {
                try caps.requireCompatibleSchema()
                capabilities = caps
                availability = .available(caps)
            } catch let DurableError.schemaDigestMismatch(_, actual) {
                availability = .upgradeRequired(serverDigest: actual)
            }
        } catch let DurableError.schemaDigestMismatch(_, actual) {
            guard isActiveAccount else { return }
            availability = .upgradeRequired(serverDigest: actual)
        } catch {
            guard isActiveAccount else { return }
            // 404/503 or offline: silently keep legacy /v1/ask path unaffected.
            availability = .unavailable
        }
    }

    /// Resolve a business conversation through an owner-scoped server binding
    /// when supported, otherwise retain the legacy local-only binding path.
    /// Never use a business UUID as a Durable Thread ID or create a Run here.
    func attachConversation(id conversationID: String) async {
        guard isActiveAccount else { return }
        if activeConversationID == conversationID, session != nil, snapshot?.isThreadUnavailable != true {
            return
        }
        let token = UUID()
        attachmentToken = token
        conversationLookupToken = token
        defer {
            if conversationLookupToken == token { conversationLookupToken = nil }
        }
        let local = try? await storage.loadConversationBinding(
            serverURL: serverURL.absoluteString,
            accountId: accountID,
            productCode: DurableProtocol.productCode,
            conversationId: conversationID
        )
        guard isActiveAccount, attachmentToken == token else { return }
        var remote: AskHistoryBinding?
        if capabilities?.supportsAskHistoryBinding == true, UUID(uuidString: conversationID) != nil {
            remote = try? await client.getAskHistoryBinding(conversationId: conversationID)
        }
        guard isActiveAccount, attachmentToken == token else { return }
        guard let threadID = remote?.threadId ?? local?.threadId else {
            await detach(preservingAttachment: token)
            guard isActiveAccount, attachmentToken == token else { return }
            activeConversationID = conversationID
            return
        }
        if activeThreadID != threadID || session == nil || snapshot?.isThreadUnavailable == true {
            await attachThread(id: threadID, createIfNew: false, preservingAttachment: token)
        }
        guard isActiveAccount, attachmentToken == token, activeThreadID == threadID else { return }
        activeConversationID = conversationID
        historyBinding = remote
    }

    /// Recover a first or follow-up Ask even when no conversation ID has been
    /// committed yet. This method only reads status and subscribes; it never
    /// recreates a Run or invokes a model.
    @discardableResult
    func restoreActiveSubmission() async -> Bool {
        guard isActiveAccount else { return false }
        if session != nil { return submittedTurn != nil }
        guard let record = try? await storage.loadActiveAsk(
            serverURL: serverURL.absoluteString, accountId: accountID, productCode: DurableProtocol.productCode
        ), isActiveAccount, session == nil else { return false }

        submittedTurn = SubmittedTurn(
            runID: record.runId, question: record.question, previousAnswerID: record.previousAnswerId,
            previousMessageIDs: record.previousMessageIds, previousCommitID: record.previousCommitId,
            createdAt: record.createdAt
        )
        submissionAdmissionFailed = false
        // An offline cold start must not silently fall back to a fresh legacy
        // Ask while a durable Run may still be executing on the server.
        guard isDurableAskActive else {
            actionError = "暂时无法连接上次提问，请恢复连接后继续。"
            return true
        }
        isSending = true
        defer { if submittedTurn?.runID == record.runId { isSending = false } }
        await attachThread(id: record.scope.threadId, preservingSubmission: true)
        guard isActiveAccount, submittedTurn?.runID == record.runId, let currentSession = session else { return false }
        let current = await currentSession.currentSnapshot()
        guard isActiveAccount, session === currentSession, submittedTurn?.runID == record.runId else { return false }
        // A newer stream snapshot may already have been applied. Never roll the UI cursor back.
        if snapshot == nil || current.appliedSeq > (snapshot?.appliedSeq ?? 0) {
            applySnapshot(current)
        }
        if submittedRun == nil, snapshot?.hasPendingRunIntent != true {
            do {
                let status = try await client.getRun(runId: record.runId)
                guard isActiveAccount, session === currentSession, submittedTurn?.runID == record.runId else { return false }
                if status.threadId.caseInsensitiveCompare(record.scope.threadId) != .orderedSame
                    || status.runId.caseInsensitiveCompare(record.runId) != .orderedSame {
                    actionError = "无法核对上次提问的运行身份，请稍后重新读取。"
                }
            } catch DurableError.notFound {
                guard isActiveAccount, session === currentSession, submittedTurn?.runID == record.runId else { return false }
                // A crash before durable admission can leave a bookmark but no
                // server Run. Do not silently create another one.
                if submittedRun == nil, snapshot?.hasPendingRunIntent != true {
                    submissionAdmissionFailed = true
                    actionError = "上次提问未被服务端确认，可以重新提交。"
                }
            } catch {
                guard isActiveAccount, session === currentSession, submittedTurn?.runID == record.runId else { return false }
                actionError = "正在核对上次提问，请勿重复发送。"
            }
        }
        return true
    }

    private func persistSubmittedTurn() async throws {
        guard isActiveAccount, let turn = submittedTurn, let threadID = activeThreadID else {
            throw CancellationError()
        }
        let record = DurableAskRecoveryRecord(
            scope: DurableThreadScope(serverURL: serverURL, accountId: accountID,
                                      productCode: DurableProtocol.productCode, threadId: threadID),
            runId: turn.runID, question: turn.question, previousAnswerId: turn.previousAnswerID,
            previousMessageIds: turn.previousMessageIDs, previousCommitId: turn.previousCommitID,
            createdAt: turn.createdAt
        )
        let storage = self.storage
        let task = Task { try await storage.saveActiveAsk(record) }
        submissionPersistenceTask = task
        try await task.value
        guard isActiveAccount, activeThreadID == threadID, submittedTurn?.runID == turn.runID else {
            throw CancellationError()
        }
    }

    /// Opens an existing Thread (single subscription from persisted applied cursor, D-26).
    func attachThread(
        id threadID: String, createIfNew: Bool = false, preservingSubmission: Bool = false,
        preservingAttachment: UUID? = nil
    ) async {
        guard isActiveAccount else { return }
        let token = preservingAttachment ?? UUID()
        if preservingAttachment != nil, attachmentToken != token { return }
        attachmentToken = token
        if preservingAttachment == nil { conversationLookupToken = nil }
        if activeThreadID == threadID, session != nil, snapshot?.isThreadUnavailable != true { return }

        let expectedSubmissionID = preservingSubmission ? submittedTurn?.runID : nil
        await detach(preservingSubmission: preservingSubmission, preservingAttachment: token)
        guard isActiveAccount, attachmentToken == token,
              !preservingSubmission || submittedTurn?.runID == expectedSubmissionID else { return }
        activeThreadID = threadID

        let scope = DurableThreadScope(
            serverURL: serverURL,
            accountId: accountID,
            productCode: DurableProtocol.productCode,
            threadId: threadID
        )

        let focusExecutor = FocusGarmentSlotExecutor { [weak self] itemID in
            await self?.handleFocusGarmentTool(itemID: itemID) ?? .declined
        }
        let registry = FrontendToolRegistry(executors: [focusExecutor])

        let newSession = DurableThreadSession(
            scope: scope,
            client: client,
            storage: storage,
            toolRegistry: registry,
            configuration: sessionConfig
        )
        session = newSession

        updatesTask = Task { [weak self] in
            let stream = await newSession.updates()
            for await nextSnapshot in stream {
                guard let self, !Task.isCancelled, self.isActiveAccount, self.session === newSession else { return }
                self.applySnapshot(nextSnapshot)
            }
        }

        _ = try? await newSession.refreshToolCatalog()
        guard isActiveAccount, session === newSession else {
            await newSession.invalidate()
            return
        }

        do {
            if createIfNew {
                _ = try await newSession.createThread()
            } else {
                try await newSession.open()
            }
            guard isActiveAccount, session === newSession else {
                await newSession.invalidate()
                return
            }
            await refreshMaterialScope()
        } catch let DurableError.schemaDigestMismatch(_, actual) {
            guard isActiveAccount, session === newSession else { return }
            availability = .upgradeRequired(serverDigest: actual)
        } catch {
            guard isActiveAccount, session === newSession else { return }
            actionError = Self.displayMessage(for: error)
        }
    }

    func refreshMaterialScope(allowDuringRevocation: Bool = false) async {
        guard !isRevokingMaterial || allowDuringRevocation else { return }
        guard isActiveAccount, capabilities?.supportsAskMaterialScope == true,
              let threadID = activeThreadID, session != nil, snapshot?.isThreadUnavailable != true else { return }
        let token = UUID()
        let expectedAttachment = attachmentToken
        materialScopeToken = token
        isLoadingMaterialScope = true
        materialScopeError = nil
        defer {
            if materialScopeToken == token { isLoadingMaterialScope = false }
        }
        do {
            let summary = try await client.getAskMaterialScope(threadId: threadID)
            guard isActiveAccount, activeThreadID == threadID, attachmentToken == expectedAttachment,
                  materialScopeToken == token else { return }
            materialScope = summary
        } catch {
            guard isActiveAccount, activeThreadID == threadID, attachmentToken == expectedAttachment,
                  materialScopeToken == token else { return }
            materialScope = nil
            materialScopeError = "暂时无法核对本对话参考资料，请刷新。"
        }
    }

    func retryMaterialScope() async {
        await probeCapabilities()
        await refreshMaterialScope()
    }

    var canManageMaterialReferences: Bool {
        isActiveAccount && capabilities?.supportsAskMaterialLifecycle == true && activeThreadID != nil
            && snapshot?.threadGeneration != nil && snapshot?.isThreadUnavailable != true
            && !isSending && !isRetryingPending && !isRevokingMaterial && !hasUnsettledSubmission
            && !isResolvingAnswer && activeRuns.isEmpty && snapshot?.hasPendingRunIntent != true
    }

    func refreshMaterialHistory(append: Bool = false, allowDuringRevocation: Bool = false) async {
        guard !isRevokingMaterial || allowDuringRevocation else { return }
        guard isActiveAccount, capabilities?.supportsAskMaterialLifecycle == true,
              let threadID = activeThreadID, snapshot?.isThreadUnavailable != true,
              !isLoadingMaterialHistory else { return }
        let before = append ? materialHistoryNext : nil
        guard !append || before != nil else { return }
        let token = UUID()
        let expectedAttachment = attachmentToken
        materialHistoryToken = token
        isLoadingMaterialHistory = true
        materialHistoryError = nil
        if !append {
            materialHistory = []
            materialHistoryNext = nil
        }
        defer {
            if materialHistoryToken == token { isLoadingMaterialHistory = false }
        }
        do {
            let page = try await client.listAskMaterialHistory(threadId: threadID, beforeRunID: before)
            guard isActiveAccount, activeThreadID == threadID, attachmentToken == expectedAttachment,
                  materialHistoryToken == token else { return }
            let seen = Set(materialHistory.map(\.id))
            materialHistory += page.sources.filter { !seen.contains($0.id) }
            materialHistoryNext = page.nextBeforeRunID
        } catch {
            guard isActiveAccount, activeThreadID == threadID, attachmentToken == expectedAttachment,
                  materialHistoryToken == token else { return }
            materialHistoryError = "暂时无法读取素材历史，请刷新。"
        }
    }

    func revokeMaterial(inputRunID: String) async {
        guard canManageMaterialReferences, let threadID = activeThreadID,
              let generation = snapshot?.threadGeneration else { return }
        // Never accept an arbitrary Run ID from a user-visible text field.
        guard materialScope?.inputRunID == inputRunID || materialHistory.contains(where: { $0.id == inputRunID })
        else { return }
        let token = UUID()
        let expectedAttachment = attachmentToken
        materialRevocationToken = token
        isRevokingMaterial = true
        materialScopeToken = UUID()
        materialHistoryToken = UUID()
        isLoadingMaterialScope = false
        isLoadingMaterialHistory = false
        materialHistoryError = nil
        // Lost mutation responses are ambiguous. Disable reuse until a fresh
        // authoritative scope arrives; retry only the exact source action.
        materialScope = nil
        defer {
            if materialRevocationToken == token { isRevokingMaterial = false }
        }
        var failed = false
        do {
            _ = try await client.revokeAskMaterial(
                threadId: threadID, inputRunID: inputRunID, threadGeneration: generation
            )
        } catch {
            failed = true
        }
        guard isActiveAccount, activeThreadID == threadID, attachmentToken == expectedAttachment,
              materialRevocationToken == token else { return }
        await refreshMaterialScope(allowDuringRevocation: true)
        guard isActiveAccount, activeThreadID == threadID, attachmentToken == expectedAttachment,
              materialRevocationToken == token else { return }
        await refreshMaterialHistory(allowDuringRevocation: true)
        guard isActiveAccount, activeThreadID == threadID, attachmentToken == expectedAttachment,
              materialRevocationToken == token else { return }
        if failed { materialHistoryError = "未能确认撤销结果，请核对最新状态后重试。" }
    }

    private func resetMaterialScope() {
        materialScopeToken = UUID()
        materialHistoryToken = UUID()
        materialRevocationToken = UUID()
        materialHistory = []
        materialHistoryNext = nil
        isLoadingMaterialHistory = false
        isRevokingMaterial = false
        materialHistoryError = nil
        materialScope = nil
        materialScopeError = nil
        isLoadingMaterialScope = false
    }

    func enterBackground() async {
        isViewVisible = false
        guard isActiveAccount, let currentSession = session else { return }
        await currentSession.enterBackground()
        guard isActiveAccount, session === currentSession else { return }
        applySnapshot(await currentSession.currentSnapshot())
    }

    func enterForeground() async {
        guard isActiveAccount else { return }
        isViewVisible = true
        if session == nil, submittedTurn != nil {
            await probeCapabilities()
            _ = await restoreActiveSubmission()
            return
        }
        guard let currentSession = session else { return }
        do {
            try await currentSession.enterForeground()
            await refreshMaterialScope()
        } catch let DurableError.schemaDigestMismatch(_, actual) {
            guard isActiveAccount, session === currentSession else { return }
            availability = .upgradeRequired(serverDigest: actual)
        } catch {
            guard isActiveAccount, session === currentSession else { return }
            actionError = Self.displayMessage(for: error)
        }
    }

    func detach(preservingSubmission: Bool = false, preservingAttachment: UUID? = nil) async {
        let token = preservingAttachment ?? UUID()
        if preservingAttachment != nil, attachmentToken != token { return }
        attachmentToken = token
        if preservingAttachment == nil { conversationLookupToken = nil }
        historyBinding = nil
        resetMaterialScope()
        let previousRunID = submittedTurn?.runID
        let pendingWrite = submissionPersistenceTask
        if !preservingSubmission {
            submittedTurn = nil
            runTiming = nil
            timingMessageIDs.removeAll()
            submissionAdmissionFailed = false
            isSending = false
        }
        updatesTask?.cancel()
        updatesTask = nil
        focusClearTask?.cancel()
        focusClearTask = nil
        answerResolutionTask?.cancel()
        answerResolutionTask = nil
        if let existing = session {
            session = nil
            await existing.close()
        }
        guard attachmentToken == token else { return }
        activeThreadID = nil
        activeConversationID = nil
        snapshot = nil
        resolvedAnswer = nil
        isResolvingAnswer = false
        answerResolutionError = nil
        lastResolvedAnswerKey = nil
        cancellingRunIDs.removeAll()
        focusedGarmentID = nil
        actionError = nil
        if !preservingSubmission {
            _ = try? await pendingWrite?.value
            guard attachmentToken == token else { return }
            try? await storage.removeActiveAsk(
                serverURL: serverURL.absoluteString, accountId: accountID, productCode: DurableProtocol.productCode,
                expectedRunId: previousRunID
            )
            isSending = false
        }
    }

    /// Permanently tears down this controller for sign-out, token expiry, account deletion,
    /// or clear-data. Stops live subscriptions and drains in-flight storage writes BEFORE
    /// local storage deletion. Never POSTs `/cancel`. Idempotent across repeated or concurrent calls.
    func invalidateForAccountChange() async {
        if let existingTask = invalidationTask {
            await existingTask.value
            return
        }
        isInvalidated = true
        attachmentToken = UUID()
        conversationLookupToken = nil
        historyBinding = nil
        resetMaterialScope()
        submittedTurn = nil
        runTiming = nil
        timingMessageIDs.removeAll()
        submissionAdmissionFailed = false
        isViewVisible = false
        updatesTask?.cancel()
        updatesTask = nil
        focusClearTask?.cancel()
        focusClearTask = nil
        answerResolutionTask?.cancel()
        answerResolutionTask = nil

        let existingSession = session
        session = nil
        activeThreadID = nil
        activeConversationID = nil
        snapshot = nil
        resolvedAnswer = nil
        isResolvingAnswer = false
        answerResolutionError = nil
        lastResolvedAnswerKey = nil
        capabilities = nil
        availability = .unknown
        cancellingRunIDs.removeAll()
        focusedGarmentID = nil
        actionError = nil
        isSending = false
        requestedWardrobeRefreshForIDs.removeAll()

        let pendingWrite = submissionPersistenceTask
        let task = Task<Void, Never> { @MainActor in
            _ = try? await pendingWrite?.value
            if let existingSession {
                await existingSession.invalidate()
            }
        }
        invalidationTask = task
        await task.value
    }

    // MARK: - User Actions

    @discardableResult
    func sendQuestion(
        _ question: String,
        initialConversationPrecondition: DomainPrecondition? = nil,
        textMaterials: [AskTextMaterial] = [],
        referenceImages: [AskImageMaterial] = [],
        materialScope scopeCommand: AskMaterialScopeCommand? = nil
    ) async -> Bool {
        guard canSubmitQuestion else { return false }
        guard scopeCommand == nil || capabilities?.supportsAskMaterialScope == true else {
            actionError = "当前服务暂不支持在对话中保留参考资料。"
            return false
        }
        if capabilities?.supportsAskMaterialScope == true, activeThreadID != nil,
           snapshot?.isThreadUnavailable != true {
            let prior = materialScope
            await refreshMaterialScope()
            guard canSubmitQuestion, let current = materialScope, prior == current else {
                actionError = "本对话参考资料状态已变化，请确认后重新发送。"
                return false
            }
            if let scopeCommand, scopeCommand.expectedSource != current.sourceRunID {
                actionError = "参考资料已更换，请重新确认。"
                return false
            }
        }
        if let scopeCommand, scopeCommand.expectedSource != nil,
           (activeThreadID == nil || snapshot?.isThreadUnavailable == true) {
            actionError = "原对话已不可用，请重新选择参考资料。"
            return false
        }
        guard textMaterials.isEmpty || capabilities?.supportsAskTextMaterials == true else {
            actionError = "当前服务暂不支持文档参考。"
            return false
        }
        guard !textMaterials.contains(where: { $0.pdfTextSource != nil })
                || capabilities?.supportsAskPDFText == true else {
            actionError = "当前服务暂不支持 PDF 文本参考。"
            return false
        }
        guard !textMaterials.contains(where: { $0.pdfTextSource?.ocrPages.isEmpty == false })
                || capabilities?.supportsAskPDFOCR == true else {
            actionError = "当前服务暂不支持扫描 PDF 文字参考。"
            return false
        }
        guard !textMaterials.contains(where: { $0.docxTextSource })
                || capabilities?.supportsAskDOCXText == true else {
            actionError = "当前服务暂不支持 Word 正文参考。"
            return false
        }
        guard referenceImages.isEmpty || capabilities?.supportsAskImageMaterials == true else {
            actionError = "当前服务暂不支持参考图片分析。"
            return false
        }
        guard referenceImages.count <= 1 || capabilities?.supportsAskMultiImageMaterials == true else {
            actionError = "当前服务暂不支持多图参考，请保留一张图片。"
            return false
        }
        do {
            try AskTextMaterial.validate(textMaterials)
            try AskImageMaterial.validate(referenceImages)
            guard textMaterials.count + referenceImages.count <= AskTextMaterial.maxCount else {
                throw DurableError.invalidRequest("Too many reference materials")
            }
        } catch {
            actionError = "素材超出限制或存在重复图片。"
            return false
        }
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2000 else { return false }

        historyBinding = nil
        let runID = UUID().uuidString
        runTiming = AskRunTiming(runID: runID, startedAt: ContinuousClock().now)
        timingMessageIDs.removeAll()
        let needsThread = session == nil || snapshot?.isThreadUnavailable == true
        submittedTurn = SubmittedTurn(
            runID: runID, question: trimmed,
            previousAnswerID: needsThread ? nil : confirmedAnswerID,
            previousMessageIDs: needsThread ? [] : Set(projectedMessages.map(\.id)),
            previousCommitID: needsThread ? nil : domainCommit?.id
        )
        submissionAdmissionFailed = false
        isSending = true
        actionError = nil
        defer { if submittedTurn?.runID == runID { isSending = false } }

        if needsThread {
            await attachThread(id: UUID().uuidString, createIfNew: true, preservingSubmission: true)
        }
        guard isActiveAccount, submittedTurn?.runID == runID,
              let currentSession = session else { return false }
        if actionError != nil || !isDurableAskCompatibleForSubmission {
            submissionAdmissionFailed = true
            return false
        }
        do {
            try await persistSubmittedTurn()
            _ = try await currentSession.sendAsk(
                question: trimmed, runId: runID,
                initialConversationPrecondition: initialConversationPrecondition,
                textMaterials: textMaterials, referenceImages: referenceImages, materialScope: scopeCommand
            )
            return isActiveAccount && submittedTurn?.runID == runID
        } catch DurableError.notFound {
            // Definitive 404: provision a new Thread, never replay an uncertain
            // admission. The visible question remains the same across recovery.
            guard isActiveAccount, session === currentSession, submittedTurn?.runID == runID else { return false }
            if scopeCommand != nil {
                submissionAdmissionFailed = true
                resetMaterialScope()
                actionError = "原对话参考资料不可用，请重新打开对话或选择新素材。"
                return false
            }
            if let staleConversationID = activeConversationID {
                try? await storage.removeConversationBinding(
                    serverURL: serverURL.absoluteString,
                    accountId: accountID,
                    productCode: DurableProtocol.productCode,
                    conversationId: staleConversationID
                )
            }
            guard isActiveAccount, submittedTurn?.runID == runID else { return false }
            submittedTurn = SubmittedTurn(
                runID: runID, question: trimmed, previousAnswerID: nil,
                previousMessageIDs: [], previousCommitID: nil,
                createdAt: submittedTurn?.createdAt ?? .now
            )
            await attachThread(id: UUID().uuidString, createIfNew: true, preservingSubmission: true)
            guard isActiveAccount, submittedTurn?.runID == runID, let freshSession = session else { return false }
            if actionError != nil || !isDurableAskCompatibleForSubmission {
                submissionAdmissionFailed = true
                return false
            }
            do {
                try await persistSubmittedTurn()
                _ = try await freshSession.sendAsk(
                    question: trimmed, runId: runID,
                    initialConversationPrecondition: initialConversationPrecondition,
                    textMaterials: textMaterials, referenceImages: referenceImages, materialScope: scopeCommand
                )
                return isActiveAccount && submittedTurn?.runID == runID
            } catch {
                guard isActiveAccount, submittedTurn?.runID == runID else { return false }
                let current = await freshSession.currentSnapshot()
                guard isActiveAccount, session === freshSession, submittedTurn?.runID == runID else { return false }
                applySnapshot(current)
                submissionAdmissionFailed = !current.hasPendingRunIntent
                actionError = Self.displayMessage(for: error)
                return false
            }
        } catch let DurableError.conflict(failure) where
            failure.code == "material_scope_conflict" || failure.code == "material_scope_unavailable" {
            guard isActiveAccount, submittedTurn?.runID == runID else { return false }
            let current = await currentSession.currentSnapshot()
            guard isActiveAccount, session === currentSession, submittedTurn?.runID == runID else { return false }
            applySnapshot(current)
            submissionAdmissionFailed = !current.hasPendingRunIntent
            await refreshMaterialScope()
            actionError = "参考资料已更改或失效，请确认后重新发送。"
            return false
        } catch let DurableError.preconditionMismatch(failure) {
            guard isActiveAccount, submittedTurn?.runID == runID else { return false }
            submissionAdmissionFailed = true
            actionError = failure.message.isEmpty ? "这套搭配已有新修改，已刷新最新方案，请确认后再试。" : failure.message
            return false
        } catch {
            guard isActiveAccount, submittedTurn?.runID == runID else { return false }
            let current = await currentSession.currentSnapshot()
            guard isActiveAccount, session === currentSession, submittedTurn?.runID == runID else { return false }
            applySnapshot(current)
            submissionAdmissionFailed = !current.hasPendingRunIntent
            actionError = Self.displayMessage(for: error)
            return false
        }
    }

    func cancelRun(_ runID: String) async {
        guard isActiveAccount, let currentSession = session, !cancellingRunIDs.contains(runID) else { return }
        cancellingRunIDs.insert(runID)
        actionError = nil
        do {
            _ = try await currentSession.cancelRun(runId: runID)
            // Keep consuming the stream until the authoritative terminal event arrives.
        } catch {
            guard isActiveAccount else { return }
            cancellingRunIDs.remove(runID)
            actionError = Self.displayMessage(for: error)
        }
    }

    func observeImport(taskID: String) async {
        guard isActiveAccount, case let .available(caps) = availability, caps.supportsObserveImport else { return }
        if session == nil {
            await attachThread(id: UUID().uuidString, createIfNew: true)
        }
        guard isActiveAccount, let currentSession = session else { return }
        do {
            _ = try await currentSession.observeResource(kind: .import, resourceId: taskID)
        } catch {
            guard isActiveAccount else { return }
            actionError = Self.displayMessage(for: error)
        }
    }

    func observeTryOn(assetID: String) async {
        guard isActiveAccount, case let .available(caps) = availability, caps.supportsObserveTryOn else { return }
        if session == nil {
            await attachThread(id: UUID().uuidString, createIfNew: true)
        }
        guard isActiveAccount, let currentSession = session else { return }
        do {
            _ = try await currentSession.observeResource(kind: .tryon, resourceId: assetID)
        } catch {
            guard isActiveAccount else { return }
            actionError = Self.displayMessage(for: error)
        }
    }

    func inspectInterrupt(id interruptID: String) async -> InterruptInfo? {
        guard isActiveAccount, let currentSession = session else { return nil }
        return try? await currentSession.inspectInterrupt(interruptId: interruptID)
    }

    @discardableResult
    func submitInterruptResolutions(
        forRunID runID: String,
        resolutions: [InterruptResolutionInput]
    ) async -> Bool {
        guard isActiveAccount, let currentSession = session else { return false }
        actionError = nil
        do {
            _ = try await currentSession.resumeInterrupts(forRunId: runID, resolutions: resolutions)
            return isActiveAccount
        } catch {
            guard isActiveAccount else { return false }
            actionError = Self.displayMessage(for: error)
            return false
        }
    }

    func retryPendingSubmission() async {
        guard isActiveAccount, !isSending, !isRetryingPending,
              let currentSession = session else { return }
        isRetryingPending = true
        defer { isRetryingPending = false }
        actionError = nil
        do {
            let accepted = try await currentSession.retryPendingRunIntent()
            guard isActiveAccount, session === currentSession else { return }
            if accepted?.runId == submittedTurn?.runID { submissionAdmissionFailed = false }
        } catch {
            guard isActiveAccount else { return }
            actionError = Self.displayMessage(for: error)
        }
    }

    // MARK: - Snapshot Application & Frontend Tool Validation

    private func applySnapshot(_ next: DurableSessionSnapshot) {
        guard isActiveAccount else { return }
        let previousCommit = snapshot?.projection.domainCommit?.id
        let hadActiveRun = snapshot?.projection.runs.values.contains { !$0.isTerminal } ?? false
        snapshot = next
        if next.isThreadUnavailable {
            resetMaterialScope()
        } else if capabilities?.supportsAskMaterialScope == true,
                  !next.hasPendingRunIntent, next.projection.runs.values.allSatisfy(\.isTerminal),
                  hadActiveRun || previousCommit != next.projection.domainCommit?.id {
            Task { [weak self] in await self?.refreshMaterialScope() }
        }
        observeRunTiming(next)
        if case let .upgradeRequired(digest) = next.connectionState {
            availability = .upgradeRequired(serverDigest: digest)
        }
        for run in next.projection.runs.values where run.isTerminal {
            cancellingRunIDs.remove(run.runId)
        }

        // If the server definitively reported this Durable Thread missing/expired (404 / 410→404),
        // prune any stale conversation binding so future reopens don't repeat 404s.
        if next.isThreadUnavailable {
            let staleConversationID = activeConversationID
                ?? next.projection.domainCommit?.askConversationRevision?.aggregateId
            if let staleConversationID {
                Task { [weak self] in
                    guard let self, self.isActiveAccount else { return }
                    try? await self.storage.removeConversationBinding(
                        serverURL: self.serverURL.absoluteString,
                        accountId: self.accountID,
                        productCode: DurableProtocol.productCode,
                        conversationId: staleConversationID
                    )
                }
            }
        }

        // Track and resolve confirmed canonical Ask answers from the server API (never inventing text).
        let conversationID = next.projection.domainCommit?.askConversationRevision?.aggregateId
        if let conversationID, !conversationID.isEmpty {
            activeConversationID = conversationID
        }
        if next.projection.domainCommit?.status == .confirmed {
            let answerID = next.projection.answerId
            // This helper distinguishes a locally submitted Run (writer-off
            // servers hydrate immediately) from a reopened Thread (wait for
            // every known Run to become terminal before hydrating saved answers).
            let canonicalStreamFinished = canonicalAnswerDeliveryIsTerminal(in: next.projection)
            if canonicalStreamFinished && (conversationID != nil || answerID != nil) {
                // On the new contract, wait until the authoritative text stream
                // reaches its terminal event before hydrating structured Ask data.
                // The legacy path still resolves immediately after domain commit.
                resolveConfirmedAnswerIfNeeded(conversationID: conversationID, answerID: answerID)
            }
        }

        // If projection introduces verified item_ids not yet loaded in WardrobeStore,
        // trigger an authenticated wardrobe reload so `garments(ids:snapshots:)` has fresh signed URLs.
        let missing = next.projection.recommendedItemIds.filter {
            wardrobe.item($0) == nil && !requestedWardrobeRefreshForIDs.contains($0)
        }
        if !missing.isEmpty {
            requestedWardrobeRefreshForIDs.formUnion(missing)
            Task { [weak self] in
                guard let self, self.isActiveAccount else { return }
                await self.wardrobe.load()
            }
        }
    }

    // MARK: - Process-local latency observations

    private func markTiming(_ milestone: AskRunTiming.Milestone, at now: ContinuousClock.Instant = ContinuousClock().now) {
        guard isActiveAccount, var timing = runTiming, timing.runID == submittedTurn?.runID,
              let elapsed = timing.mark(milestone, at: now) else { return }
        runTiming = timing
        // Only an opaque Run ID, stage, duration and interruption flag; no
        // question, answer, account, item IDs, provider payload or credentials.
        timingLogger.notice(
            "run=\(timing.runID, privacy: .public) milestone=\(milestone.rawValue, privacy: .public) elapsed_ms=\(elapsed) interrupted=\(timing.interrupted)"
        )
    }

    private func observeRunTiming(_ next: DurableSessionSnapshot) {
        guard var timing = runTiming, let turn = submittedTurn, timing.runID == turn.runID else { return }
        switch next.connectionState {
        case .backgrounded, .reconnecting, .unavailable:
            if !timing.interrupted {
                timing.interrupted = true
                runTiming = timing
            }
        default:
            break
        }
        guard let run = next.projection.runs[turn.runID] else { return }
        let now = ContinuousClock().now
        if !run.activities.isEmpty { markTiming(.firstActivity, at: now) }
        if supportsCanonicalAnswerStream, runTiming?.elapsedMilliseconds[.firstStreamText] == nil {
            // A message is attributed only via this Run's open-message set;
            // new IDs in the global Thread alone may belong to another device.
            let openIDs = next.projection.runtimeProjection["runs"]?[turn.runID]?["openMessages"]?
                .arrayValue?.compactMap(\.stringValue) ?? []
            timingMessageIDs.formUnion(openIDs)
            if currentTurnProjectedMessages.contains(where: {
                timingMessageIDs.contains($0.id) && $0.role == "assistant"
                    && !Self.isGenericSavedAck($0.content)
                    && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                markTiming(.firstStreamText, at: now)
                markTiming(.firstAnswerText, at: now)
            }
        }
        if run.isTerminal { markTiming(.terminal, at: now) }
    }

    private func recordHydratedTiming(answerID: String?) {
        guard submittedRun != nil, !submittedTurnAwaitingProjection,
              confirmedAnswerID == nil || confirmedAnswerID == answerID else { return }
        let now = ContinuousClock().now
        // Legacy or snapshot-only catch-up may have no attributable live
        // TEXT_MESSAGE_CONTENT. Record answer readiness, not an invented delta.
        markTiming(.firstAnswerText, at: now)
        markTiming(.canonicalHydration, at: now)
    }

    func recordStructuredComponentsPresented(entryID: UUID, canonical: Bool) {
        guard submittedTurn?.entryID == entryID, submittedRun != nil,
              !submittedTurnAwaitingProjection else { return }
        let now = ContinuousClock().now
        markTiming(.firstStructuredComponent, at: now)
        if canonical, runTiming?.elapsedMilliseconds[.canonicalHydration] != nil {
            markTiming(.canonicalComponentsPresented, at: now)
        }
    }

    private var supportsCanonicalAnswerStream: Bool {
        capabilities?.supportsCanonicalAnswerStream == true
    }

    private var supportsCanonicalAnswerReader: Bool {
        capabilities?.supportsCanonicalAnswerReader == true
    }

    private func canonicalAnswerDeliveryIsTerminal(in projection: ThreadProjectionState) -> Bool {
        if let submittedTurn {
            guard let run = projection.runs[submittedTurn.runID] else { return false }
            // Reader-only servers still use the legacy writer for new local Runs:
            // hydrate on commit instead of waiting for its generic acknowledgement.
            if !supportsCanonicalAnswerStream { return true }
            // A user cancellation or failed canonical delivery must not silently
            // bypass the visible prefix by fetching the full saved answer.
            if run.status == "completed" {
                answerResolutionError = nil
                return true
            }
            if run.status == "cancelled" || run.status == "failed" {
                answerResolutionError = "回答已保存，但正文交付未完成。"
            }
            return false
        }
        // Reopened Threads may contain historical reference-backed messages.
        // Only a server advertising the reader contract requires terminal catch-up.
        return !supportsCanonicalAnswerReader || projection.runs.values.allSatisfy(\.isTerminal)
    }

    func retryResolveConfirmedAnswer() {
        guard isActiveAccount, domainCommit?.status == .confirmed else { return }
        lastResolvedAnswerKey = nil
        resolveConfirmedAnswerIfNeeded(
            conversationID: confirmedConversationID,
            answerID: confirmedAnswerID
        )
    }

    private func resolveConfirmedAnswerIfNeeded(conversationID: String?, answerID: String?) {
        let key = "\(conversationID ?? "")|\(answerID ?? "")"
        guard !key.isEmpty, key != "|", lastResolvedAnswerKey != key else { return }
        lastResolvedAnswerKey = key
        answerResolutionTask?.cancel()
        isResolvingAnswer = true
        answerResolutionError = nil

        let expectedThreadID = activeThreadID
        answerResolutionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeThreadID == expectedThreadID, self.lastResolvedAnswerKey == key {
                    self.isResolvingAnswer = false
                }
            }
            do {
                guard !Task.isCancelled, self.isActiveAccount, self.activeThreadID == expectedThreadID,
                      self.lastResolvedAnswerKey == key else { return }
                if let conversationID, !conversationID.isEmpty {
                    let response = try await self.api.send(Endpoints.askConversation(conversationID))
                    guard !Task.isCancelled, self.isActiveAccount, self.activeThreadID == expectedThreadID,
                          self.lastResolvedAnswerKey == key else { return }
                    let messages = response.messages ?? []
                    let assistantMatch: Wire.AskConversationMessage? = if let answerID {
                        messages.last(where: { $0.role == "assistant" && $0.askSessionId == answerID })
                    } else {
                        messages.last(where: { $0.role == "assistant" })
                    }
                    if let assistantMatch, !assistantMatch.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let matchedIndex = messages.lastIndex(where: { $0.id == assistantMatch.id })
                        let pairedQuestion: String? = matchedIndex.flatMap { idx in
                            messages[..<idx].last(where: { $0.role == "user" })?.content
                        }
                        self.resolvedAnswer = ResolvedDurableAnswer(
                            conversationID: response.conversationId,
                            answerID: assistantMatch.askSessionId ?? answerID,
                            question: pairedQuestion,
                            text: assistantMatch.content,
                            itemRefs: assistantMatch.itemRefs ?? [],
                            styling: assistantMatch.styling,
                            weatherContexts: assistantMatch.weatherContexts ?? [],
                            tripIntent: assistantMatch.tripIntent
                        )
                        self.answerResolutionError = nil
                        self.recordHydratedTiming(answerID: assistantMatch.askSessionId ?? answerID)
                        await self.onConfirmedConversation?(response.conversationId, assistantMatch.askSessionId ?? answerID, response)
                        return
                    }
                }

                if let answerID, !answerID.isEmpty {
                    let history = try await self.api.send(Endpoints.askHistory(limit: 20))
                    guard !Task.isCancelled, self.isActiveAccount, self.activeThreadID == expectedThreadID,
                          self.lastResolvedAnswerKey == key else { return }
                    if let item = history.first(where: { $0.askSessionId == answerID }),
                       let text = item.answer, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.resolvedAnswer = ResolvedDurableAnswer(
                            conversationID: item.conversationId ?? conversationID,
                            answerID: item.askSessionId,
                            question: item.question,
                            text: text,
                            itemRefs: item.itemRefs ?? [],
                            styling: item.styling,
                            weatherContexts: item.weatherContexts ?? [],
                            tripIntent: item.tripIntent
                        )
                        self.answerResolutionError = nil
                        self.recordHydratedTiming(answerID: item.askSessionId)
                        if let resolvedConvID = item.conversationId ?? conversationID {
                            await self.onConfirmedConversation?(resolvedConvID, item.askSessionId, nil)
                        }
                        return
                    }
                }
            } catch {
                guard !Task.isCancelled, self.isActiveAccount, self.activeThreadID == expectedThreadID,
                          self.lastResolvedAnswerKey == key else { return }
                self.answerResolutionError = "回答已保存，但暂时未能读取完整正文。"
                return
            }
            guard !Task.isCancelled, self.isActiveAccount, self.activeThreadID == expectedThreadID,
                  self.lastResolvedAnswerKey == key else { return }
            self.answerResolutionError = "回答已保存，但暂时未能读取完整正文。"
        }
    }

    /// Validates `ui.focus_garment_slot` arguments, ownership against the user's wardrobe/projection,
    /// and current view visibility before highlighting the garment slot.
    private func handleFocusGarmentTool(itemID: String) -> FrontendToolExecutionOutcome {
        guard isActiveAccount else { return .declined }
        guard UUID(uuidString: itemID) != nil else {
            return .failed("Invalid garment item_id format")
        }
        let knownIDs = Set(recommendedItemIDs).union(visibleStylingItemIDs())
        let belongsToOwner = wardrobe.item(itemID) != nil || knownIDs.contains(itemID)
        guard belongsToOwner, isViewVisible else {
            return .declined
        }
        focusedGarmentID = itemID
        focusRequestNonce = UUID()
        focusClearTask?.cancel()
        focusClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if self?.focusedGarmentID == itemID {
                self?.focusedGarmentID = nil
            }
        }
        return .acknowledged
    }

    static func displayMessage(for error: any Error) -> String {
        switch error {
        case let DurableError.preconditionMismatch(f):
            f.message.isEmpty ? "搭配已有更新，请先确认最新方案。" : f.message
        case let DurableError.serviceUnavailable(code, _):
            switch code {
            case "ledger_unavailable", "snapshot_unavailable", "archive_unavailable":
                "记录校验暂不可用，已保留当前内容，请稍后再试。"
            default:
                "服务暂时不可用，请稍后再试。"
            }
        case DurableError.schemaDigestMismatch:
            "服务端协议已更新，请升级衣然客户端后再继续。"
        case DurableError.rateLimited:
            "操作太频繁了，稍等一下。"
        case DurableError.network:
            "连不上服务，稍后再试。"
        case DurableError.unauthorized:
            "登录已过期。"
        default:
            userMessage(for: error)
        }
    }
}

/// Allowlisted native executor for `ui.focus_garment_slot`.
private struct FocusGarmentSlotExecutor: FrontendToolExecutor {
    let toolName = "ui.focus_garment_slot"
    let onFocus: @Sendable (String) async -> FrontendToolExecutionOutcome

    func execute(argumentsJSON: String, callId: String, runId: String) async -> FrontendToolExecutionOutcome {
        guard let json = try? JSONValue.parse(argumentsJSON),
              case let .object(dict) = json,
              dict.count == 1,
              let itemID = dict["item_id"]?.stringValue,
              UUID(uuidString: itemID) != nil else {
            return .failed("Invalid arguments for ui.focus_garment_slot")
        }
        return await onFocus(itemID)
    }
}
