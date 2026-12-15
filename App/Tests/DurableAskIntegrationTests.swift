import Foundation
import AidrobeKit
import XCTest
@testable import Aidrobe

private actor AppDurableHTTPStub: HTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, [String: String], Data)
    private var log: [URLRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        log.append(request)
        let (status, headers, data) = try await handler(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        return (data, response)
    }

    var requests: [URLRequest] { log }
}

private actor AppDurableStreamStub: HTTPStreamingTransport {
    private var activeStreamID: UUID?
    private var continuation: AsyncThrowingStream<Data, any Error>.Continuation?
    private var pending: [Data] = []
    private var finished = false
    private var requestsLog: [URLRequest] = []
    private var terminatedCount = 0
    private var onTerminated: (@Sendable () -> Void)?
    private let generation: String
    private var failNextStatus: Int?

    init(
        generation: String,
        failFirstStatus: Int? = nil,
        onTerminated: (@Sendable () -> Void)? = nil
    ) {
        self.generation = generation
        self.failNextStatus = failFirstStatus
        self.onTerminated = onTerminated
    }

    var requests: [URLRequest] { requestsLog }
    var connectionCount: Int { requestsLog.count }
    var terminatedStreamCount: Int { terminatedCount }

    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse) {
        requestsLog.append(request)
        if let status = failNextStatus {
            failNextStatus = nil
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            let body = Data(#"{"code":"thread_unavailable","message":"Thread unavailable"}"#.utf8)
            let s = AsyncThrowingStream<Data, any Error> { cont in
                cont.yield(body)
                cont.finish()
            }
            return (s, response)
        }
        let streamID = UUID()
        let headers = [
            "Content-Type": DurableProtocol.sseMediaType,
            "X-AGUI-Delivery-Profile": DurableProtocol.deliveryProfile,
            "X-AGUI-Schema-Digest": DurableProtocol.pinnedSchemaDigest,
            "X-Durable-Thread-Generation": generation,
        ]
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers
        )!
        let onTerminated = self.onTerminated
        let s = AsyncThrowingStream<Data, any Error> { cont in
            cont.onTermination = { [weak self] _ in
                // Record the actual stream termination synchronously. Actor
                // bookkeeping below is intentionally asynchronous and must
                // not make the lifecycle-order assertion flaky.
                onTerminated?()
                Task { await self?.detach(streamID: streamID) }
            }
            Task { await self.attach(streamID: streamID, cont) }
        }
        return (s, response)
    }

    private func attach(streamID: UUID, _ cont: AsyncThrowingStream<Data, any Error>.Continuation) {
        activeStreamID = streamID
        continuation = cont
        finished = false
        for chunk in pending { cont.yield(chunk) }
        pending.removeAll()
    }

    private func detach(streamID: UUID) async {
        guard activeStreamID == streamID else { return }
        activeStreamID = nil
        continuation = nil
        terminatedCount += 1
    }

    func push(seq: Int64, threadId: String, runId: String, eventJSON: String) {
        let text = "id: \(seq)\n"
            + "durable: {\"envelope_version\":1,\"thread_id\":\"\(threadId)\",\"run_id\":\"\(runId)\",\"occurred_at_unix_ms\":1796385600000,\"schema_digest\":\"\(DurableProtocol.pinnedSchemaDigest)\"}\n"
            + "data: \(eventJSON)\n\n"
        let data = Data(text.utf8)
        if let continuation { continuation.yield(data) }
        else { pending.append(data) }
    }

    func finish() {
        finished = true
        continuation?.finish()
        continuation = nil
        activeStreamID = nil
    }
}

private final class OrderedLifecycleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func record(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(event)
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private actor RecordingDurableThreadStorage: DurableThreadStorage {
    private let backing = InMemoryDurableThreadStore()
    private var savedSeqs: [Int64] = []
    private let onSave: (@Sendable (Int64) async -> Void)?

    init(onSave: (@Sendable (Int64) async -> Void)? = nil) {
        self.onSave = onSave
    }

    var saveHistory: [Int64] { savedSeqs }

    func load(scope: DurableThreadScope) async throws -> PersistedThreadRecord? {
        try await backing.load(scope: scope)
    }

    func save(_ record: PersistedThreadRecord) async throws {
        savedSeqs.append(record.appliedSeq)
        try await backing.save(record)
        if let onSave {
            await onSave(record.appliedSeq)
        }
    }

    func remove(scope: DurableThreadScope) async throws {
        try await backing.remove(scope: scope)
    }

    func clear(accountId: String) async throws {
        try await backing.clear(accountId: accountId)
    }

    func clearAll() async throws {
        try await backing.clearAll()
    }

    func loadConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws -> DurableConversationThreadBinding? {
        try await backing.loadConversationBinding(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
    }

    func saveConversationBinding(_ binding: DurableConversationThreadBinding) async throws {
        try await backing.saveConversationBinding(binding)
    }

    func removeConversationBinding(
        serverURL: String,
        accountId: String,
        productCode: String,
        conversationId: String
    ) async throws {
        try await backing.removeConversationBinding(
            serverURL: serverURL,
            accountId: accountId,
            productCode: productCode,
            conversationId: conversationId
        )
    }

    func loadActiveAsk(serverURL: String, accountId: String, productCode: String) async throws -> DurableAskRecoveryRecord? {
        try await backing.loadActiveAsk(serverURL: serverURL, accountId: accountId, productCode: productCode)
    }

    func saveActiveAsk(_ record: DurableAskRecoveryRecord) async throws {
        try await backing.saveActiveAsk(record)
    }

    func removeActiveAsk(serverURL: String, accountId: String, productCode: String, expectedRunId: String?) async throws {
        try await backing.removeActiveAsk(serverURL: serverURL, accountId: accountId, productCode: productCode,
                                          expectedRunId: expectedRunId)
    }

    var count: Int {
        get async { await backing.count }
    }
}

final class DurableAskIntegrationTests: XCTestCase {
    private static let shirtID = "018e64d2-5760-71e8-912b-000000000001"
    private static let generation = "00000000-0000-4000-8000-000000000012"

    func testAskStreamScrollKeyTracksEachDeltaAndStopsWhenUserTakesControl() {
        let first = AskStreamScrollKey(
            runID: "run-1", messageID: "assistant-1", contentLength: 12, followsSubmittedTurn: true
        )
        let nextDelta = AskStreamScrollKey(
            runID: "run-1", messageID: "assistant-1", contentLength: 18, followsSubmittedTurn: true
        )
        XCTAssertNotEqual(first, nextDelta, "Each appended stream delta must restart the coalesced follow task")

        let nextMessage = AskStreamScrollKey(
            runID: "run-1", messageID: "assistant-2", contentLength: 1, followsSubmittedTurn: true
        )
        XCTAssertNotEqual(nextDelta, nextMessage, "A new assistant message must be followed too")

        let userTookControl = AskStreamScrollKey(
            runID: "run-1", messageID: "assistant-2", contentLength: 1, followsSubmittedTurn: false
        )
        XCTAssertNotEqual(nextMessage, userTookControl)
        XCTAssertFalse(userTookControl.followsSubmittedTurn, "Manual scrolling cancels automatic follow")
    }

    func testAskGarmentFocusKeyRetriesWhenWardrobeHydratesAfterToolCall() {
        let target = "018e64d2-5760-71e8-912b-000000000001"
        let waitingForWardrobe = AskGarmentFocusKey(itemID: target, garmentIDs: [])
        let hydrated = AskGarmentFocusKey(itemID: target, garmentIDs: [target, "other-1", "other-2"])
        XCTAssertNotEqual(waitingForWardrobe, hydrated, "Late wardrobe resolution must restart the focus task")
        XCTAssertTrue(hydrated.garmentIDs.contains(target))

        let focusCleared = AskGarmentFocusKey(itemID: nil, garmentIDs: hydrated.garmentIDs)
        XCTAssertNotEqual(hydrated, focusCleared, "Clearing the transient highlight must cancel pending scroll")
    }

    /// Test the presentation with actual runtime-projection shapes, not
    /// fabricated user-facing "Run complete" labels.
    func testDesignerSetupRejectionPreservesPriorOutfitAndExplainsNextAction() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"failed","activities":{},"tools":{},"subagents":{},"steps":{},"interrupts":{},
          "error":{"code":"design_setup_rejected","message":"private internal detail"}}}}
        """#)
        let projection = ThreadProjectionState(runtimeProjection: runtime, runEndSeqs: ["ask": 8])
        let feedback = AskAssistantFeedback(
            runs: Array(projection.runs.values), requestedRunID: "ask",
            commitStatus: .confirmed, commitBelongsToPreviousTurn: true
        )
        XCTAssertEqual(feedback.phase, .failed)
        XCTAssertEqual(feedback.title, "这次未能确认设计范围，原搭配已保留。请说明要调整和保留的衣物。")
        XCTAssertFalse(feedback.title.contains("private"))
    }

    func testExpiredDesignDateExplainsHowToContinue() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"failed","activities":{},"tools":{},"subagents":{},"steps":{},"interrupts":{},
          "error":{"code":"design_date_expired","message":"internal"}}}}
        """#)
        let projection = ThreadProjectionState(runtimeProjection: runtime, runEndSeqs: ["ask": 8])
        let feedback = AskAssistantFeedback(
            runs: Array(projection.runs.values), requestedRunID: "ask",
            commitStatus: .confirmed, commitBelongsToPreviousTurn: true
        )
        XCTAssertEqual(feedback.phase, .failed)
        XCTAssertEqual(feedback.title, "原请求的日期已经过去。请重新指定穿搭日期。")
    }

    func testAssistantFeedbackHidesReceiptAndChildRunsAndKeepsCurrentFailureSemantics() throws {
        let pendingReceipt = try JSONValue.parse(#"""
        {"runs":{
          "ask":{"status":"completed","activities":{"a":{"activityType":"agent.progress","content":{"stage":"completed"}}},"tools":{"focus":{"toolCallName":"ui.focus_garment_slot","args":"{}","status":"pending"}},"subagents":{},"steps":{},"interrupts":{},"outcome":{"type":"success","pendingToolCallIds":["focus"]}},
          "receipt":{"status":"running","activities":{},"tools":{},"subagents":{},"steps":{},"interrupts":{}},
          "child":{"status":"running","parentRunId":"ask","activities":{},"tools":{},"subagents":{},"steps":{},"interrupts":{}}
        }}
        """#)
        var projection = ThreadProjectionState(runtimeProjection: pendingReceipt, runEndSeqs: ["ask": 11])
        var feedback = AskAssistantFeedback(runs: Array(projection.runs.values), requestedRunID: "ask", commitStatus: .confirmed)
        XCTAssertEqual(feedback.phase, .saved)
        XCTAssertNil(feedback.cancelRunID, "Do not expose a stop button for the receipt's admission frame")
        let resolved = try JSONValue.parse(#"""
        {"runs":{
          "ask":{"status":"completed","activities":{},"tools":{"focus":{"toolCallName":"ui.focus_garment_slot","args":"{}","status":"completed","receipt_run_id":"receipt"}},"subagents":{},"steps":{},"interrupts":{},"outcome":{"type":"success","pendingToolCallIds":[]}},
          "receipt":{"status":"completed","activities":{"a":{"activityType":"agent.progress","content":{"stage":"completed"}}},"tools":{},"subagents":{},"steps":{},"interrupts":{}}
        }}
        """#)
        projection.runtimeProjection = resolved
        projection.runEndSeqs = ["ask": 11, "receipt": 19]
        feedback = AskAssistantFeedback(runs: Array(projection.runs.values), commitStatus: .confirmed)
        XCTAssertEqual(feedback.phase, .saved)
        XCTAssertEqual(feedback.title, "已保存")
        XCTAssertNil(feedback.cancelRunID)
        feedback = AskAssistantFeedback(
            runs: Array(projection.runs.values), requestedRunID: "next",
            awaitingRequestedRun: true, commitStatus: .confirmed, commitBelongsToPreviousTurn: true
        )
        XCTAssertEqual(feedback.phase, .working)
        XCTAssertNil(feedback.commitStatus, "Do not label a new question as saved using the old commit")
        let failed = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"failed","activities":{},"tools":{},"subagents":{},"steps":{},"interrupts":{},"error":{"code":"narrative_provider_error","message":"private internal provider details"}}}}
        """#)
        projection.runtimeProjection = failed
        feedback = AskAssistantFeedback(runs: Array(projection.runs.values), requestedRunID: "ask", commitStatus: .confirmed)
        XCTAssertEqual(feedback.phase, .partial)
        XCTAssertFalse(feedback.title.contains("private"))
        XCTAssertEqual(AskAssistantFeedback(runs: [], commitStatus: .reconciling).phase, .checking)
        XCTAssertEqual(AskAssistantFeedback(runs: [], hasPendingConfirmation: true).phase, .confirmation)

        let active = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{"a":{"activityType":"agent.progress","content":{"stage":"consulting_wardrobe"}}},"tools":{},"subagents":{},"steps":{},"interrupts":{}}}}
        """#)
        projection.runtimeProjection = active
        feedback = AskAssistantFeedback(runs: Array(projection.runs.values), requestedRunID: "ask")
        XCTAssertEqual(feedback.title, "正在看看你的衣橱…")
        XCTAssertEqual(feedback.cancelRunID, "ask")
        feedback = AskAssistantFeedback(runs: Array(projection.runs.values), requestedRunID: "ask", cancellingRunIDs: ["ask"])
        XCTAssertTrue(feedback.cancelling)
        XCTAssertEqual(feedback.title, "正在停止…")
    }

    func testExecutionDetailsOnlyExposePublicAskStatusesAndNotInternalPayloads() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{
          "ask":{"status":"running","activities":{"progress":{"activityType":"agent.progress","content":{"stage":"consulting_wardrobe","private":"private activity payload"}}},
            "subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask","description":"private plan"}},
            "tools":{"focus":{"toolCallName":"ui.focus_garment_slot","args":"private arguments","status":"pending"},
                     "internal":{"toolCallName":"private provider tool","args":"private arguments","status":"completed"}},
            "interrupts":{},"error":{"message":"private failure"}},
          "child":{"status":"running","parentRunId":"ask","subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}
        }}
        """#)
        let projection = ThreadProjectionState(runtimeProjection: runtime)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(projection.runs.values), requestedRunID: "ask"
        ))
        XCTAssertEqual(details.runID, "ask")
        XCTAssertEqual(details.rows.map(\.title), ["本次请求", "当前阶段", "回答处理", "定位推荐衣物"])
        XCTAssertEqual(details.rows.map(\.status), ["处理中", "查看衣橱", "处理中", "等待设备确认"])
        XCTAssertFalse(details.rows.map(\.title).joined().contains("private"))
        XCTAssertFalse(details.rows.map(\.status).joined().contains("private"))
    }

    func testExecutionDetailsRetainRecordedStagesAndCommittedDesignScope() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/preparing":{"activityType":"agent.progress","content":{"stage":"preparing"}},
          "ask/activity/consulting_wardrobe":{"activityType":"agent.progress","content":{"stage":"consulting_wardrobe"}},
          "ask/activity/generating_narrative":{"activityType":"agent.progress","content":{"stage":"generating_narrative"}},
          "ask/activity/design_scope":{"activityType":"aidrobe.ask_plan","content":{"stage":"scope_committed","mode":"local_adjustment","target_slots":["shoes"],"preserved_slots":["top","bottom"],"locked_slots":["top"],"private":"secret"}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let projection = ThreadProjectionState(runtimeProjection: runtime)
        let runs = Array(projection.runs.values)
        let details = try XCTUnwrap(AskExecutionDetails(runs: runs, requestedRunID: "ask"))
        XCTAssertTrue(details.isActive)
        XCTAssertFalse(details.initiallyExpanded, "History replay must remain collapsed even while running events are applied")
        let live = try XCTUnwrap(AskExecutionDetails(runs: runs, requestedRunID: "ask", isLiveSubmission: true))
        XCTAssertTrue(live.initiallyExpanded)
        XCTAssertEqual(details.summary, "局部调整")
        XCTAssertEqual(details.rows.filter { $0.id.hasPrefix("stage|") }.map(\.title),
                       ["准备本次请求", "查看衣橱", "整理建议"])
        XCTAssertEqual(details.rows.filter { $0.id.hasPrefix("stage|") }.map(\.status),
                       ["已进行", "已进行", "进行中"])
        XCTAssertEqual(details.rows.first { $0.id == "targets" }?.status, "鞋子")
        XCTAssertEqual(details.rows.first { $0.id == "preserved" }?.status, "上衣、下装")
        XCTAssertEqual(details.rows.first { $0.id == "locked" }?.status, "上衣")
        XCTAssertFalse(details.rows.map(\.status).joined().contains("secret"))
        XCTAssertEqual(AskAssistantFeedback(runs: runs, requestedRunID: "ask").title, "正在整理建议…")

        let restored = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"completed","activities":{
          "ask/activity/preparing":{"activityType":"agent.progress","content":{"stage":"preparing"}},
          "ask/activity/consulting_wardrobe":{"activityType":"agent.progress","content":{"stage":"consulting_wardrobe"}},
          "ask/activity/completed":{"activityType":"agent.progress","content":{"stage":"completed"}},
          "ask/activity/design_scope":{"activityType":"aidrobe.ask_plan","content":{"stage":"scope_committed","mode":"local_adjustment","target_slots":["shoes"],"preserved_slots":[],"locked_slots":[]}}
        },"subagents":{"decision":{"type":"SUBAGENT_FINISHED","name":"aidrobe.ask"}}}}}
        """#)
        let historical = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: restored).runs.values), requestedRunID: nil
        ))
        XCTAssertFalse(historical.isActive)
        XCTAssertFalse(historical.initiallyExpanded)
        XCTAssertEqual(historical.rows.filter { $0.id.hasPrefix("stage|") }.map(\.title),
                       ["准备本次请求", "查看衣橱"])
        XCTAssertFalse(historical.rows.contains { $0.title == "整理建议" })
        XCTAssertEqual(historical.rows.first { $0.id == "targets" }?.status, "鞋子")
    }

    func testTextMaterialUsesAGUIDataPartAndRejectsInvalidInput() throws {
        let bytes = Data("dress code: formal".utf8)
        let material = try AskTextMaterial(bytes: bytes, mimeType: "text/plain")
        XCTAssertEqual(material.contentPart, .object([
            "type": .string("document"),
            "source": .object([
                "type": .string("data"),
                "mimeType": .string("text/plain"),
                "value": .string(bytes.base64EncodedString())
            ])
        ]))
        XCTAssertNoThrow(try AskTextMaterial.validate([material]))
        XCTAssertThrowsError(try AskTextMaterial.validate([material, material, material, material]))
        XCTAssertThrowsError(try AskTextMaterial(bytes: bytes, mimeType: "application/pdf"))
        XCTAssertThrowsError(try AskTextMaterial(bytes: Data([0xff]), mimeType: "text/plain"))
    }

    func testReferenceImageShowsActualObservationInsteadOfImportClaim() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/image_observed":{"activityType":"aidrobe.ask_evidence","content":{"stage":"image_observed","usable":true,"garment_count":2,"categories":["outerwear","bottom"],"palette":["navy","beige"],"styles":["classic"]}},
          "ask/activity/materials_prepared":{"activityType":"aidrobe.ask_evidence","content":{"stage":"materials_prepared","count":2,"image_count":1}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        XCTAssertEqual(details.rows.first { $0.id == "fact|image_observed" }?.status,
                       "模型识别 2 件服饰：外套、下装；配色 藏蓝、米色；风格 经典；不代表衣橱中已有这些单品")
        XCTAssertEqual(details.rows.first { $0.id == "fact|materials_prepared" }?.status,
                       "已准备 1 张参考图、1 份文本素材")
    }

    func testTwoReferenceImageComparisonKeepsSourcesAndRejectsInventedSharedFacts() throws {
        let json = #"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/reference_comparison":{"activityType":"aidrobe.ask_evidence","content":{
            "stage":"reference_comparison","sources":[
              {"number":2,"usable":true,"garment_count":2,"categories":["outerwear","bottom"],"palette":["navy","beige"],"styles":["classic"],"formality":"business"},
              {"number":3,"usable":true,"garment_count":2,"categories":["top","bottom"],"palette":["white","navy"],"styles":["casual"],"formality":"casual"}],
            "shared_palette":["navy"],"shared_styles":[],"formality_relation":"different"}},
          "ask/activity/materials_prepared":{"activityType":"aidrobe.ask_evidence","content":{"stage":"materials_prepared","count":3,"image_count":2,"reused":true}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#
        func details(_ payload: String) throws -> AskExecutionDetails {
            let runtime = try JSONValue.parse(payload)
            return try XCTUnwrap(AskExecutionDetails(
                runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
            ))
        }
        let actual = try details(json)
        let comparison = try XCTUnwrap(actual.rows.first { $0.id == "fact|reference_comparison" })
        XCTAssertEqual(comparison.title, "比较参考图片")
        XCTAssertTrue(comparison.status.contains("素材2：2 件服饰"))
        XCTAssertTrue(comparison.status.contains("素材3：2 件服饰"))
        XCTAssertTrue(comparison.status.contains("共同配色 藏蓝"))
        XCTAssertEqual(actual.rows.first { $0.id == "fact|materials_prepared" }?.status,
                       "已沿用 2 张参考图、1 份文本素材")
        let bad = try details(json.replacingOccurrences(of: #""shared_palette":["navy"]"#,
                                                         with: #""shared_palette":["red"]"#))
        XCTAssertNil(bad.rows.first { $0.id == "fact|reference_comparison" })
    }

    func testPDFMaterialEvidenceDisclosesIncompleteTextCoverage() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/materials_prepared":{"activityType":"aidrobe.ask_evidence","content":{"stage":"materials_prepared","count":2,"pdf_text_count":1,"pdf_partial_count":1}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        XCTAssertEqual(details.rows.first { $0.id == "fact|materials_prepared" }?.status,
                       "已准备 2 份文本素材，含 1 份 PDF 文字层，其中 1 份未覆盖全部页面文字")
    }

    func testRetainedMaterialEvidenceShowsReuseWithoutClaimingNewUpload() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/materials_prepared":{"activityType":"aidrobe.ask_evidence","content":{"stage":"materials_prepared","count":2,"image_count":1,"reused":true}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        let row = details.rows.first { $0.id == "fact|materials_prepared" }
        XCTAssertEqual(row?.title, "沿用本对话参考资料")
        XCTAssertEqual(row?.status, "已沿用 1 张参考图、1 份文本素材")
    }

    func testWordAndScanEvidenceDisclosesOCRAndCoverage() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/materials_prepared":{"activityType":"aidrobe.ask_evidence","content":{"stage":"materials_prepared","count":3,"image_count":1,"pdf_text_count":1,"pdf_partial_count":1,"pdf_ocr_count":1,"docx_text_count":1}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        XCTAssertEqual(details.rows.first { $0.id == "fact|materials_prepared" }?.status,
                       "已准备 1 张参考图、2 份文本素材，含 1 份 PDF 文字（1 份含 OCR，识别可能有误），其中 1 份未覆盖全部页面文字，含 1 份 Word 正文")
    }

    func testSampledCandidateShortlistIsNotAnApproval() throws {
        let json = #"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/candidate_shortlist":{"activityType":"aidrobe.ask_evidence","content":{"stage":"candidate_shortlist","count":18,"feasible_count":4}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#
        func details(_ payload: String) throws -> AskExecutionDetails {
            let runtime = try JSONValue.parse(payload)
            return try XCTUnwrap(AskExecutionDetails(
                runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
            ))
        }
        let actual = try details(json)
        let row = try XCTUnwrap(actual.rows.first { $0.id == "fact|candidate_shortlist" })
        XCTAssertEqual(row.title, "缩小候选范围")
        XCTAssertEqual(row.status, "本次筛选 18 件候选，形成 4 组初步搭配，仍需逐套核实")
        XCTAssertNil(actual.rows.first { $0.id == "fact|candidate_validated" })
        let empty = try details(json.replacingOccurrences(of: #""feasible_count":4"#, with: #""feasible_count":0"#))
        XCTAssertEqual(empty.rows.first { $0.id == "fact|candidate_shortlist" }?.status,
                       "本次筛选 18 件候选，尚未形成符合计划的初步搭配")
        let invalid = try details(json.replacingOccurrences(of: #""count":18"#, with: #""count":19"#))
        XCTAssertNil(invalid.rows.first { $0.id == "fact|candidate_shortlist" })
    }

    func testExecutionDetailsUseRecordedDecisionEvidenceWithoutInventingSuccess() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/design_scope_planned":{"activityType":"aidrobe.ask_plan","content":{"stage":"scope_planned","mode":"local_adjustment","target_slots":["shoes"],"preserved_slots":["top"],"locked_slots":[]}},
          "ask/activity/materials_prepared":{"activityType":"aidrobe.ask_evidence","content":{"stage":"materials_prepared","count":2}},
          "ask/activity/context_prepared":{"activityType":"aidrobe.ask_evidence","content":{"stage":"context_prepared","count":29,"preference_count":3,"has_history":true}},
          "ask/activity/wardrobe_search":{"activityType":"aidrobe.ask_evidence","content":{"stage":"wardrobe_search","count":4,"filters":["category","fit","preference"],"private":"secret"}},
          "ask/activity/wardrobe_search/top":{"activityType":"aidrobe.ask_evidence","content":{"stage":"wardrobe_search","category":"top","count":3,"filters":["category","fit"]}},
          "ask/activity/wardrobe_search/shoes":{"activityType":"aidrobe.ask_evidence","content":{"stage":"wardrobe_search","category":"shoes","count":1,"filters":["category","fit"]}},
          "ask/activity/weather_read":{"activityType":"aidrobe.ask_evidence","content":{"stage":"weather_read","kind":"forecast"}},
          "ask/activity/candidate_rejected":{"activityType":"aidrobe.ask_evidence","content":{"stage":"candidate_rejected","reason":"weather"}},
          "ask/activity/candidate_validated":{"activityType":"aidrobe.ask_evidence","content":{"stage":"candidate_validated","count":4,"criteria":["wearable","completeness","weather"]}},
          "ask/activity/reply_checked":{"activityType":"aidrobe.ask_evidence","content":{"stage":"reply_checked","count":4,"criteria":["unknown"]}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        XCTAssertEqual(details.rows.first { $0.id == "scope" }?.title, "搭配计划")
        XCTAssertEqual(details.rows.first { $0.id == "preserved" }?.title, "计划保留单品")
        XCTAssertEqual(details.rows.first { $0.id == "fact|materials_prepared" }?.status,
                       "已准备 2 份文本素材，供本次回答参考")
        XCTAssertEqual(details.rows.first { $0.id == "fact|context_prepared" }?.status,
                       "本次上下文：29 件衣物资料、3 条偏好线索、此前对话")
        XCTAssertEqual(details.rows.first { $0.id == "fact|wardrobe_search" }?.status,
                       "最近一次检索找到 4 件候选单品，参考类别、合身状态、已有偏好")
        XCTAssertEqual(details.rows.first { $0.id == "fact|wardrobe_search/top" }?.title, "检索上衣")
        XCTAssertEqual(details.rows.first { $0.id == "fact|wardrobe_search/shoes" }?.status,
                       "最近一次检索找到 1 件候选单品，参考类别、合身状态")
        XCTAssertEqual(details.rows.first { $0.id == "fact|weather_read" }?.status, "已取得目标日期的天气预报")
        XCTAssertEqual(details.rows.first { $0.id == "fact|candidate_rejected" }?.status, "天气条件需要增加外套")
        XCTAssertEqual(details.rows.first { $0.id == "fact|candidate_validated" }?.status,
                       "4 件单品，当前可穿、搭配完整、已参考天气")
        XCTAssertFalse(details.rows.contains { $0.id == "fact|reply_checked" })
        XCTAssertFalse(details.rows.map(\.status).joined().contains("secret"))
    }

    func testWeatherEvidenceDoesNotImplyThermalPerformance() throws {
        let json = #"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/outfit_limits":{"activityType":"aidrobe.ask_evidence","content":{"stage":"outfit_limits","weather_checked":true}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#
        func details(_ payload: String) throws -> AskExecutionDetails {
            let runtime = try JSONValue.parse(payload)
            return try XCTUnwrap(AskExecutionDetails(
                runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
            ))
        }
        let actual = try details(json)
        let row = try XCTUnwrap(actual.rows.first { $0.id == "fact|outfit_limits" })
        XCTAssertEqual(row.title, "搭配依据与限制")
        XCTAssertEqual(row.status, "已参考天气；未验证实际保暖、防风防水性能或个人体感")
        let unchecked = try details(json.replacingOccurrences(of: #""weather_checked":true"#,
                                                            with: #""weather_checked":false"#))
        XCTAssertEqual(unchecked.rows.first { $0.id == "fact|outfit_limits" }?.status,
                       "未核实实际天气；未验证实际保暖、防风防水性能或个人体感")
        let malformed = try details(json.replacingOccurrences(of: #""weather_checked":true"#,
                                                            with: #""weather_checked":true,"insulation":"verified""#))
        XCTAssertNil(malformed.rows.first { $0.id == "fact|outfit_limits" })
    }

    func testExecutionDetailsUseCommittedComparisonOrientationInsteadOfTentativePair() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"completed","activities":{
          "ask/activity/candidate_comparison":{"activityType":"aidrobe.ask_evidence","content":{"stage":"candidate_comparison","changes":[{"slot":"top","first_color":"red","second_color":"white","first_fit":"slim","second_fit":"regular"}],"dimensions":[{"axis":"color_rule","direction":"second"}]}},
          "ask/activity/selected_comparison":{"activityType":"aidrobe.ask_evidence","content":{"stage":"selected_comparison","changes":[{"slot":"top","first_color":"white","second_color":"red","first_fit":"regular","second_fit":"slim"}],"dimensions":[{"axis":"color_rule","direction":"first"},{"axis":"formality","direction":"second"},{"axis":"fit_confirmation","direction":"equal"}]}}
        },"subagents":{"decision":{"type":"SUBAGENT_FINISHED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        let comparison = try XCTUnwrap(details.comparison)
        XCTAssertTrue(comparison.isCommitted)
        XCTAssertEqual(details.summary, "已选方案与备选取舍")
        XCTAssertEqual(comparison.firstLabel, "已选方案")
        XCTAssertEqual(comparison.secondLabel, "备选方案")
        XCTAssertEqual(comparison.changes.first?.first, "白色 · 常规")
        XCTAssertEqual(comparison.changes.first?.second, "红色 · 修身")
        XCTAssertEqual(comparison.dimensions.first?.detail, "已选方案更符合基础配色规则")
        XCTAssertEqual(comparison.dimensions[1].detail, "备选方案正式程度更高，不等于更适合场合")
        XCTAssertEqual(comparison.dimensions[2].detail, "两套方案已确认合身的单品比例一致")
    }

    func testExecutionDetailsKeepTentativeComparisonDistinctAndOmitUnknownClaims() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"failed","activities":{
          "ask/activity/candidate_comparison":{"activityType":"aidrobe.ask_evidence","content":{"stage":"candidate_comparison","changes":[{"slot":"outerwear","first_color":"unknown","second_color":"absent","first_fit":"unknown","second_fit":"absent"}],"dimensions":[]}},
          "ask/activity/selected_comparison":{"activityType":"aidrobe.ask_evidence","content":{"stage":"selected_comparison","changes":[{"slot":"top","first_color":"private","second_color":"white","first_fit":"slim","second_fit":"regular"}],"dimensions":[]}}
        },"subagents":{"decision":{"type":"SUBAGENT_FINISHED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        let comparison = try XCTUnwrap(details.comparison)
        XCTAssertFalse(comparison.isCommitted)
        XCTAssertEqual(comparison.firstLabel, "候选 A")
        XCTAssertEqual(comparison.secondLabel, "候选 B")
        XCTAssertEqual(comparison.changes.first?.first, "颜色未记录")
        XCTAssertEqual(comparison.changes.first?.second, "未选该类单品")
        XCTAssertTrue(comparison.dimensions.isEmpty)
    }

    func testExecutionDetailsRejectComparisonWithPrivateOrRepeatedDimensions() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/candidate_comparison":{"activityType":"aidrobe.ask_evidence","content":{"stage":"candidate_comparison","changes":[{"slot":"top","first_color":"white","second_color":"red","first_fit":"regular","second_fit":"slim"}],"dimensions":[{"axis":"color_rule","direction":"first"},{"axis":"color_rule","direction":"second"}]}},
          "other/activity/selected_comparison":{"activityType":"aidrobe.ask_evidence","content":{"stage":"selected_comparison","changes":[{"slot":"top","first_color":"white","second_color":"red","first_fit":"regular","second_fit":"slim"}],"dimensions":[]}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        XCTAssertNil(details.comparison)
    }

    func testExecutionDetailsRejectMalformedPublicScope() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"running","activities":{
          "ask/activity/design_scope":{"activityType":"aidrobe.ask_plan","content":{"stage":"scope_committed","mode":"local_adjustment","target_slots":["private"],"preserved_slots":[],"locked_slots":[]}}
        },"subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}}}
        """#)
        let details = try XCTUnwrap(AskExecutionDetails(
            runs: Array(ThreadProjectionState(runtimeProjection: runtime).runs.values), requestedRunID: "ask"
        ))
        XCTAssertFalse(details.rows.contains { $0.id == "scope" || $0.id == "targets" })
    }

    func testExecutionDetailsReceiptUpdatesOriginalAskWithoutNewDisclosure() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{
          "ask":{"status":"completed","subagents":{"decision":{"type":"SUBAGENT_FINISHED","name":"aidrobe.ask"}},
            "activities":{"progress":{"activityType":"agent.progress","content":{"stage":"completed"}}},
            "tools":{"focus":{"toolCallName":"ui.focus_garment_slot","args":"{}","status":"completed","receipt_run_id":"receipt"}}},
          "receipt":{"status":"completed","activities":{"progress":{"activityType":"agent.progress","content":{"stage":"completed"}}}},
          "child":{"status":"completed","parentRunId":"ask"}
        }}
        """#)
        let restored = ThreadProjectionState(runtimeProjection: runtime, runEndSeqs: ["ask": 8, "receipt": 12, "child": 9])
        let details = try XCTUnwrap(AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: nil))
        XCTAssertEqual(details.runID, "ask")
        XCTAssertEqual(details.rows.map(\.status), ["已结束", "已结束", "已确认"])
        XCTAssertEqual(details.rows.first { $0.id == "decision" }?.title, "回答处理")
        XCTAssertFalse(details.rows.contains { $0.title == "搭配建议" && $0.status == "已完成" })
        XCTAssertNil(AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: "receipt"))
        XCTAssertNil(AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: "next", awaitingRequestedRun: true))
        XCTAssertNil(AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: nil, awaitingRequestedRun: true))
    }

    func testExecutionDetailsAbstainWhenRestoredRunOrderingIsAmbiguous() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{
          "z-older":{"status":"failed","subagents":{"decision":{"type":"SUBAGENT_ERROR","name":"aidrobe.ask","message":"private"}}},
          "a-newer":{"status":"completed","subagents":{"decision":{"type":"SUBAGENT_FINISHED","name":"aidrobe.ask"}}}
        }}
        """#)
        var restored = ThreadProjectionState(runtimeProjection: runtime)
        XCTAssertNil(AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: nil))
        restored.runEndSeqs = ["z-older": 1, "a-newer": 3]
        XCTAssertEqual(AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: nil)?.runID, "a-newer")
        XCTAssertEqual(
            AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: "z-older")?.rows.map(\.status),
            ["未完成", "未完成"]
        )
        restored.runEndSeqs = ["z-older": 3, "a-newer": 3]
        XCTAssertNil(AskExecutionDetails(runs: Array(restored.runs.values), requestedRunID: nil))
    }

    func testExecutionDetailsDoNotShowStaleAskDuringNewUnidentifiedRun() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{
          "previous":{"status":"completed","subagents":{"decision":{"type":"SUBAGENT_FINISHED","name":"aidrobe.ask"}}},
          "new":{"status":"running","activities":{},"subagents":{},"tools":{}}
        }}
        """#)
        let projection = ThreadProjectionState(runtimeProjection: runtime, runEndSeqs: ["previous": 1])
        XCTAssertNil(AskExecutionDetails(runs: Array(projection.runs.values), requestedRunID: nil))
        XCTAssertNil(AskExecutionDetails(runs: Array(projection.runs.values), requestedRunID: "new"))
    }

    func testExecutionDetailsNeverPresentPendingOrUnknownWorkAsSuccessful() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{
          "ask":{"status":"cancelled","activities":{"progress":{"activityType":"agent.progress","content":{"stage":"private stage"}}},
            "subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}},
            "tools":{"focus":{"toolCallName":"ui.focus_garment_slot","args":"{}","status":"pending"},
                     "skipped":{"toolCallName":"ui.focus_garment_slot","args":"{}","status":"declined"},
                     "unknown":{"toolCallName":"ui.focus_garment_slot","args":"{}","status":"private"}}}
        }}
        """#)
        let projection = ThreadProjectionState(runtimeProjection: runtime)
        let details = try XCTUnwrap(AskExecutionDetails(runs: Array(projection.runs.values), requestedRunID: nil))
        XCTAssertEqual(details.rows.map(\.status), ["已停止", "未确认完成", "未确认完成", "已跳过"])
        XCTAssertFalse(details.rows.contains { $0.id == "stage" })
    }

    func testExecutionDetailsFollowExplicitResumeAndNeverKeepResolvedConfirmation() throws {
        let runtime = try JSONValue.parse(#"""
        {"runs":{
          "ask":{"status":"interrupted","subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}},
            "interrupts":{"confirm":{"status":"resolved","resume_run_id":"resume"}}},
          "resume":{"status":"running","activities":{"progress":{"activityType":"agent.progress","content":{"stage":"preparing"}}},
            "subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}}}
        }}
        """#)
        let projection = ThreadProjectionState(runtimeProjection: runtime, runEndSeqs: ["ask": 3])
        let runs = Array(projection.runs.values)
        XCTAssertEqual(AskExecutionDetails(runs: runs, requestedRunID: "ask")?.runID, "resume")
        XCTAssertEqual(AskExecutionDetails(runs: runs, requestedRunID: nil)?.runID, "resume")
        XCTAssertNil(AskExecutionDetails(runs: runs.filter { $0.runId != "resume" }, requestedRunID: "ask"))
        XCTAssertNil(AskExecutionDetails(runs: runs.filter { $0.runId != "resume" }, requestedRunID: nil))
        let pending = try JSONValue.parse(#"""
        {"runs":{"ask":{"status":"interrupted","subagents":{"decision":{"type":"SUBAGENT_STARTED","name":"aidrobe.ask"}},
          "interrupts":{"confirm":{"status":"pending"}}}}}
        """#)
        let pendingRuns = Array(ThreadProjectionState(runtimeProjection: pending).runs.values)
        XCTAssertEqual(AskExecutionDetails(runs: pendingRuns, requestedRunID: "ask")?.rows.first?.status, "等待确认")
    }

    @MainActor
    func testAssistantAcknowledgementVariantsAreMetadataNotRealNarrative() {
        for text in [
            "已保存这条回答。",
            "已保存这条回答。建议中引用的衣物包括白色上衣、黑色下装。",
            "本次搭配建议已保存，关联了 2 件已核实的衣物。",
            "Answer saved.",
            "Answer saved. Referenced wardrobe items include white top.",
            "The recommendation has been saved with 2 verified wardrobe items."
        ] {
            XCTAssertTrue(DurableAskController.isGenericSavedAck(text), text)
        }
        XCTAssertFalse(DurableAskController.isGenericSavedAck("已保存这条回答。你可以搭配一件薄外套。"))
        XCTAssertFalse(DurableAskController.isGenericSavedAck("这件亚麻衬衫已经保存。"))
        XCTAssertFalse(DurableAskController.isGenericSavedAck("Answer saved. Referenced wardrobe items include white top. Wear it in summer."))
    }

    @MainActor
    func testGarmentPresentationMovesFromPendingToMatchingCanonicalAnswerWithoutDuplicateCards() {
        let shirt = AskGarment(id: Self.shirtID, name: "衬衫", imageURL: nil, isInWardrobe: true)
        let trousers = AskGarment(id: "trousers", name: "长裤", imageURL: nil, isInWardrobe: true)
        let older = AskModel.Entry(question: "上一问", state: .answered(sessionID: "old-answer", text: "历史正文", garments: [shirt]))
        let pending = AskGarmentPresentation(
            entries: [older], answerID: "new-answer", projectedGarments: [shirt, shirt, trousers]
        )
        XCTAssertNil(pending.answerEntryID)
        XCTAssertEqual(pending.pendingGarments, [shirt, trousers])
        XCTAssertEqual(pending.garments(for: older), [shirt])
        XCTAssertEqual(pending.destination(for: shirt.id), .pending)

        let hydrated = AskModel.Entry(question: "当前问", state: .answered(sessionID: "new-answer", text: "权威正文", garments: [shirt, shirt]))
        let settled = AskGarmentPresentation(
            entries: [older, hydrated], answerID: "new-answer", projectedGarments: [shirt, trousers, trousers]
        )
        XCTAssertEqual(settled.answerEntryID, hydrated.id)
        XCTAssertEqual(settled.pendingGarments, [])
        XCTAssertEqual(settled.garments(for: hydrated), [shirt, trousers])
        XCTAssertEqual(settled.garments(for: older), [shirt], "Do not deduplicate across different conversation turns")
        XCTAssertEqual(settled.destination(for: shirt.id), .answer(hydrated.id))
        XCTAssertEqual(settled.destination(for: trousers.id), .answer(hydrated.id))
        XCTAssertNil(settled.destination(for: "unknown"))
    }

    @MainActor
    func testGarmentPresentationPreservesProjectionWhileAnswerUnavailableAndLegacyHistoryWhenDetached() {
        let shirt = AskGarment(id: Self.shirtID, name: "衬衫", imageURL: nil, isInWardrobe: true)
        let blank = AskModel.Entry(question: "尚未同步", state: .answered(sessionID: "confirmed", text: " ", garments: []))
        let unresolved = AskGarmentPresentation(
            entries: [blank], answerID: "confirmed", projectedGarments: [shirt]
        )
        XCTAssertNil(unresolved.answerEntryID)
        XCTAssertEqual(unresolved.pendingGarments, [shirt], "Confirmed cards cannot vanish during answer fetch or failure")
        XCTAssertEqual(unresolved.destination(for: shirt.id), .pending)

        let legacy = AskModel.Entry(question: "历史问答", state: .answered(sessionID: "legacy", text: "旧回答", garments: [shirt]))
        let detached = AskGarmentPresentation(
            entries: [legacy], answerID: nil, projectedGarments: [],
            currentOutfitID: "outfit", currentOutfitItemIDs: [shirt.id]
        )
        XCTAssertNil(detached.answerEntryID)
        XCTAssertTrue(detached.pendingGarments.isEmpty)
        XCTAssertEqual(detached.garments(for: legacy), [shirt])
        XCTAssertEqual(detached.destination(for: shirt.id), .currentOutfit)
    }

    @MainActor
    func testGarmentResolutionDomainCommitFocusToolAndCrossDeviceInterruptDismissal() async throws {
        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/v1/wardrobe-items":
                let body = """
                {"items":[{"item_id":"\(Self.shirtID)","title":"衬衫","display_name":"亚麻白衬衫","category":"top",
                  "color_main":"white","status":"wearable","fit_status":"unknown","cutout_status":"ready",
                  "cover_image_url":"https://images.example.test/linen-shirt.png"}],"limit":100,"offset":0,"total":1}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/products/aidrobe/capabilities":
                let body = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)",
                 "bindings":["text/event-stream","application/vnd.durable-ag-ui.event+proto"],
                 "capabilities":["observe.import","observe.tryon","aidrobe.ask","ui.focus_garment_slot"]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/tools":
                let body = """
                {"tools":[{"name":"ui.focus_garment_slot","version":"1","execution_target":"frontend",
                  "description":"Focus a verified garment in the native outfit view.",
                  "parameters":{"type":"object","properties":{"item_id":{"type":"string","format":"uuid"}},"required":["item_id"],"additionalProperties":false}}]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/threads/t-app/runs":
                let body = """
                {"thread_id":"t-app","run_id":"receipt-run","status":"accepted","accepted_seq_id":"10",
                 "events_url":"/platform/v1/threads/t-app/events","snapshot_url":"/platform/v1/threads/t-app/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let wardrobe = WardrobeStore(api: api)
        await wardrobe.load()

        let askModel = AskModel(api: api, wardrobe: wardrobe)
        let storage = InMemoryDurableThreadStore()
        let controller = DurableAskController(
            api: api,
            wardrobe: wardrobe,
            accountID: "dev",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        controller.resolveGarments = { ids in askModel.garments(ids: ids, snapshots: []) }
        controller.isViewVisible = true

        await controller.probeCapabilities()
        XCTAssertTrue(controller.isDurableAskActive)

        await controller.attachThread(id: "t-app", createIfNew: false)

        // 1. Server-initiated cross-DB domain sync + garment projection + pending_sync -> confirmed.
        await stream.push(seq: 1, threadId: "t-app", runId: "sync-1", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-app","runId":"sync-1","protocolVersion":"1.0"}"#)
        await stream.push(seq: 2, threadId: "t-app", runId: "sync-1", eventJSON: """
        {"type":"STATE_SNAPSHOT","snapshot":{"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c1","status":"pending_sync","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"conv-1","revision":2}]}},"aidrobe":{"item_ids":["\(Self.shirtID)"]}}}
        """)
        try await waitFor { controller.snapshot?.appliedSeq == 2 }
        XCTAssertEqual(controller.domainCommit?.status, .pendingSync)
        XCTAssertTrue(controller.suppressesDomainWrites)
        XCTAssertEqual(AskAssistantFeedback(runs: [], commitStatus: .pendingSync).title, "正在保存这次建议…")
        XCTAssertEqual(controller.recommendedGarments.map(\.name), ["亚麻白衬衫"])

        await stream.push(seq: 3, threadId: "t-app", runId: "sync-1", eventJSON: #"{"type":"STATE_DELTA","delta":[{"op":"replace","path":"/com.example.durable/domain_commit/status","value":"confirmed"}]}"#)
        await stream.push(seq: 4, threadId: "t-app", runId: "sync-1", eventJSON: #"{"type":"TOOL_CALL_START","toolCallId":"focus-1","toolCallName":"ui.focus_garment_slot"}"#)
        await stream.push(seq: 5, threadId: "t-app", runId: "sync-1", eventJSON: #"{"type":"TOOL_CALL_ARGS","toolCallId":"focus-1","delta":"{\"item_id\":\"\#(Self.shirtID)\"}"}"#)
        await stream.push(seq: 6, threadId: "t-app", runId: "sync-1", eventJSON: #"{"type":"TOOL_CALL_END","toolCallId":"focus-1"}"#)
        await stream.push(seq: 7, threadId: "t-app", runId: "sync-1", eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-app","runId":"sync-1","outcome":{"type":"success","pendingToolCallIds":["focus-1"]}}"#)

        try await waitFor { controller.focusedGarmentID == Self.shirtID }
        XCTAssertEqual(controller.domainCommit?.status, .confirmed)
        XCTAssertFalse(controller.suppressesDomainWrites)
        XCTAssertEqual(controller.focusedGarmentID, Self.shirtID)

        // 2. Cross-device interrupt appears, then dismisses automatically when another device resolves it.
        await stream.push(seq: 8, threadId: "t-app", runId: "r-int", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-app","runId":"r-int","protocolVersion":"1.0"}"#)
        await stream.push(seq: 9, threadId: "t-app", runId: "r-int", eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-app","runId":"r-int","outcome":{"type":"interrupt","interrupts":[{"id":"i-1","reason":"revision_conflict","message":"是否重试？","responseSchema":{"type":"object","required":["decision"],"properties":{"decision":{"enum":["keep_current","retry_current"]}}},"expiresAt":"2099-12-05T12:00:00Z"}]}}"#)
        try await waitFor { controller.activeInterruptedRun?.runId == "r-int" }
        XCTAssertEqual(controller.activeInterruptedRun?.interrupts.first?.id, "i-1")

        await stream.push(seq: 10, threadId: "t-app", runId: "r-other-device", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-app","runId":"r-other-device","protocolVersion":"1.0"}"#)
        await stream.push(seq: 11, threadId: "t-app", runId: "r-other-device", eventJSON: #"{"type":"CUSTOM","name":"durable.interrupt.resolved","value":{"previous_run_id":"r-int","resolutions":[{"interrupt_id":"i-1","status":"resolved"}]}}"#)
        try await waitFor { controller.activeInterruptedRun == nil }
        XCTAssertNil(controller.activeInterruptedRun)

        await controller.detach()
        await stream.finish()
    }

    @MainActor
    func testAskRunKeepsConfirmedGarmentAndVisiblePrefixAfterTrackBNarrativeErrorWithoutDuplicatePost() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "t-track-b"
        let scope = DurableThreadScope(
            serverURL: baseURL,
            accountId: "dev",
            productCode: DurableProtocol.productCode,
            threadId: threadID
        )
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(
            scope: scope,
            threadGeneration: Self.generation,
            appliedSeq: 0
        ))

        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/v1/wardrobe-items":
                let body = """
                {"items":[{"item_id":"\(Self.shirtID)","title":"衬衫","display_name":"亚麻白衬衫","category":"top",
                  "color_main":"white","status":"wearable","fit_status":"unknown","cutout_status":"ready",
                  "cover_image_url":"https://images.example.test/linen-shirt.png"}],"limit":100,"offset":0,"total":1}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/products/aidrobe/capabilities":
                let body = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)",
                 "bindings":["text/event-stream"],
                 "capabilities":["aidrobe.ask","aidrobe.canonical_answer_reader/1","aidrobe.canonical_answer_stream/1"]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case "/v1/ask/conversations/conv-track-b":
                let body = """
                {
                  "conversation_id": "conv-track-b",
                  "messages": [
                    {"id":"11111111-1111-4111-8111-111111111111","role":"user","content":"今天怎么穿？","created_at":"2026-12-07T06:00:00Z"},
                    {"id":"22222222-2222-4222-8222-222222222222","role":"assistant","content":"这件亚麻衬衫已经保存。","ask_session_id":"4b4c2f12-6a5f-4a15-9c9f-123456789012","item_refs":["\(Self.shirtID)"],"created_at":"2026-12-07T06:00:05Z"}
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/tools":
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case "/platform/v1/threads/t-track-b/runs":
                let requestObject = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
                )
                let input = try XCTUnwrap(requestObject["input"] as? [String: Any])
                let runID = try XCTUnwrap(input["runId"] as? String)
                let response = """
                {"thread_id":"\(threadID)","run_id":"\(runID)","status":"accepted","accepted_seq_id":"0",
                 "events_url":"/platform/v1/threads/\(threadID)/events",
                 "snapshot_url":"/platform/v1/threads/\(threadID)/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(response.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let wardrobe = WardrobeStore(api: api)
        await wardrobe.load()
        let askModel = AskModel(api: api, wardrobe: wardrobe)
        let controller = DurableAskController(
            api: api,
            wardrobe: wardrobe,
            accountID: "dev",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        controller.resolveGarments = { ids in askModel.garments(ids: ids, snapshots: []) }
        controller.onConfirmedConversation = { convID, ansID, response in
            _ = await askModel.syncConfirmedConversation(convID, answerID: ansID, prefetched: response)
        }
        controller.isViewVisible = true

        await controller.probeCapabilities()
        XCTAssertTrue(controller.capabilities?.supportsCanonicalAnswerStream == true)
        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }

        let question = "今天怎么穿？"
        let accepted = await controller.sendQuestion(question)
        XCTAssertTrue(accepted)
        XCTAssertFalse(controller.isSending)
        XCTAssertEqual(controller.submittedTurn?.question, question)
        XCTAssertTrue(controller.hasUnsettledSubmission, "HTTP 202 is not completion")
        XCTAssertFalse(controller.canSubmitQuestion)
        let duplicate = await controller.sendQuestion("不应重复发送")
        XCTAssertFalse(duplicate)

        let requestsAfterSend = await http.requests
        let runRequests = requestsAfterSend.filter { $0.url?.path == "/platform/v1/threads/\(threadID)/runs" }
        XCTAssertEqual(runRequests.count, 1)
        let runRequest = try XCTUnwrap(runRequests.first)
        let runBody = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: runRequest.httpBody ?? Data()) as? [String: Any]
        )
        let input = try XCTUnwrap(runBody["input"] as? [String: Any])
        let runID = try XCTUnwrap(input["runId"] as? String)
        let messages = try XCTUnwrap(input["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.last?["content"] as? String, question)
        XCTAssertNotNil(runRequest.value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertEqual(runRequest.value(forHTTPHeaderField: "X-Durable-Thread-Generation"), Self.generation)

        // The already-open Thread subscription receives the accepted Run; no second connection is created.
        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"t-track-b","runId":"\#(runID)","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"ACTIVITY_SNAPSHOT","activityType":"agent.progress","messageId":"activity-track-b","content":{"stage":"generating_narrative","progress":0.6}}"#
        )
        await stream.push(
            seq: 3,
            threadId: threadID,
            runId: runID,
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"com.example.durable":{"projection_version":1,"domain_commit":{"id":"commit-track-b","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"conv-track-b","revision":3},{"aggregate_type":"ask_session","aggregate_id":"4b4c2f12-6a5f-4a15-9c9f-123456789012","revision":1}]}},"aidrobe":{"answer_id":"4b4c2f12-6a5f-4a15-9c9f-123456789012","item_ids":["\(Self.shirtID)"]}}}
            """
        )
        await stream.push(
            seq: 4,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"TEXT_MESSAGE_START","messageId":"msg-track-b","role":"assistant"}"#
        )
        await stream.push(
            seq: 5,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"TEXT_MESSAGE_CONTENT","messageId":"msg-track-b","delta":"这件亚麻衬衫已经保存。"}"#
        )
        // Provider fails before TEXT_MESSAGE_END. The confirmed business result and visible prefix must survive.
        await stream.push(
            seq: 6,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_ERROR","code":"narrative_provider_error","message":"Provider stream interrupted"}"#
        )

        try await waitFor { controller.snapshot?.appliedSeq == 6 }
        XCTAssertEqual(controller.domainCommit?.status, .confirmed)
        XCTAssertFalse(controller.suppressesDomainWrites)
        XCTAssertEqual(controller.recommendedGarments.map(\.name), ["亚麻白衬衫"])
        XCTAssertEqual(controller.projectedMessages.first(where: { $0.id == "msg-track-b" })?.content, "这件亚麻衬衫已经保存。")

        let failedRun = try XCTUnwrap(controller.runs.first(where: { $0.runId == runID }))
        XCTAssertEqual(failedRun.status, "failed")
        XCTAssertEqual(failedRun.errorCode, "narrative_provider_error")
        XCTAssertFalse(controller.hasUnsettledSubmission)
        XCTAssertTrue(controller.canSubmitQuestion)
        XCTAssertEqual(controller.currentTurnProjectedMessages.last?.content, "这件亚麻衬衫已经保存。")
        XCTAssertEqual(failedRun.activities.last?.stage, "generating_narrative")
        XCTAssertEqual(
            controller.snapshot?.projection.runtimeProjection["runs"]?[runID]?["openMessages"]?.arrayValue,
            []
        )
        XCTAssertEqual(controller.answerResolutionError, "回答已保存，但正文交付未完成。")
        let readsBeforeExplicitRetry = (await http.requests).filter {
            $0.url?.path == "/v1/ask/conversations/conv-track-b"
        }
        XCTAssertTrue(readsBeforeExplicitRetry.isEmpty, "A failed live stream must not silently hydrate the undisplayed suffix")

        // The user can explicitly request recovery of the full committed answer.
        controller.retryResolveConfirmedAnswer()
        try await waitFor {
            controller.resolvedAnswer?.text == "这件亚麻衬衫已经保存。"
                && askModel.hasAnswered(sessionID: "4b4c2f12-6a5f-4a15-9c9f-123456789012")
        }
        XCTAssertNil(controller.answerResolutionError)
        let readsAfterExplicitRetry = (await http.requests).filter {
            $0.url?.path == "/v1/ask/conversations/conv-track-b"
        }
        XCTAssertEqual(readsAfterExplicitRetry.count, 1)

        try await Task.sleep(for: .milliseconds(80))
        let finalRequests = await http.requests
        XCTAssertEqual(finalRequests.filter { $0.url?.path == "/platform/v1/threads/\(threadID)/runs" }.count, 1)
        XCTAssertTrue(finalRequests.filter { $0.url?.path.hasSuffix("/cancel") == true }.isEmpty)
        let streamRequests = await stream.requests
        XCTAssertEqual(streamRequests.count, 1)

        XCTAssertEqual(AskAssistantFeedback(runs: [], commitStatus: .pendingSync).title, "正在保存这次建议…")
        XCTAssertEqual(AskAssistantFeedback(runs: [], commitStatus: .confirmed).title, "已保存")
        XCTAssertEqual(AskAssistantFeedback(runs: [], commitStatus: .reconciling).title, "正在核对保存结果…")
        XCTAssertEqual(AskAssistantFeedback(runs: [], commitStatus: .failed).phase, .failed)

        await controller.detach()
        await stream.finish()
    }

    @MainActor
    func testNativeInterruptResumeCreatesNewRunAndCoversEveryPendingInterruptExactlyOnce() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "t-resume-app"
        let scope = DurableThreadScope(
            serverURL: baseURL,
            accountId: "dev",
            productCode: DurableProtocol.productCode,
            threadId: threadID
        )
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(
            scope: scope,
            threadGeneration: Self.generation,
            appliedSeq: 0
        ))

        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/platform/v1/tools":
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case "/platform/v1/threads/t-resume-app/runs":
                let requestObject = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
                )
                let input = try XCTUnwrap(requestObject["input"] as? [String: Any])
                let newRunID = try XCTUnwrap(input["runId"] as? String)
                let response = """
                {"thread_id":"\(threadID)","run_id":"\(newRunID)","status":"accepted","accepted_seq_id":"2",
                 "events_url":"/platform/v1/threads/\(threadID)/events",
                 "snapshot_url":"/platform/v1/threads/\(threadID)/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(response.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let controller = DurableAskController(
            api: api,
            wardrobe: WardrobeStore(api: api),
            accountID: "dev",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }

        let originalRunID = "r-interrupted-app"
        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: originalRunID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"t-resume-app","runId":"r-interrupted-app","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2,
            threadId: threadID,
            runId: originalRunID,
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-resume-app","runId":"r-interrupted-app","outcome":{"type":"interrupt","interrupts":[{"id":"i-revision","reason":"revision_conflict","message":"选择是否保留当前版本","responseSchema":{"type":"object","required":["decision"],"properties":{"decision":{"enum":["keep_current","retry_current"]}}},"expiresAt":"2099-12-05T12:00:00Z"},{"id":"i-photo","reason":"missing_input","message":"确认补充照片","responseSchema":{"type":"object","required":["decision"],"properties":{"decision":{"enum":["continue","cancel"]}}},"expiresAt":"2099-12-05T12:00:00Z"}]}}"#
        )
        try await waitFor { controller.activeInterruptedRun?.runId == originalRunID }
        XCTAssertEqual(Set(controller.activeInterruptedRun?.interrupts.map(\.id) ?? []), ["i-revision", "i-photo"])

        let submitted = await controller.submitInterruptResolutions(
            forRunID: originalRunID,
            resolutions: [
                .init(
                    interruptId: "i-revision",
                    status: .resolved,
                    payload: .object(["decision": .string("keep_current")])
                ),
                .init(interruptId: "i-photo", status: .cancelled)
            ]
        )
        XCTAssertTrue(submitted)

        let requests = await http.requests
        let runRequests = requests.filter { $0.url?.path == "/platform/v1/threads/\(threadID)/runs" }
        XCTAssertEqual(runRequests.count, 1)
        let request = try XCTUnwrap(runRequests.first)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Durable-Thread-Generation"), Self.generation)

        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
        )
        let input = try XCTUnwrap(body["input"] as? [String: Any])
        let newRunID = try XCTUnwrap(input["runId"] as? String)
        XCTAssertNotEqual(newRunID, originalRunID)
        let resume = try XCTUnwrap(input["resume"] as? [[String: Any]])
        XCTAssertEqual(resume.count, 2)
        XCTAssertEqual(Set(resume.compactMap { $0["interruptId"] as? String }), ["i-revision", "i-photo"])
        XCTAssertEqual(resume.compactMap { $0["interruptId"] as? String }.count, 2)
        XCTAssertEqual(resume.first(where: { $0["interruptId"] as? String == "i-revision" })?["status"] as? String, "resolved")
        XCTAssertEqual(resume.first(where: { $0["interruptId"] as? String == "i-photo" })?["status"] as? String, "cancelled")

        let streamRequests = await stream.requests
        XCTAssertEqual(streamRequests.count, 1, "Resume must reuse the existing Thread subscription")
        XCTAssertTrue(requests.filter { $0.url?.path.hasSuffix("/cancel") == true }.isEmpty)
        XCTAssertEqual(controller.activeInterruptedRun?.runId, originalRunID, "The original interrupted Run remains historical until the server confirms resolution")

        await controller.detach()
        await stream.finish()
    }

    @MainActor
    func testSchemaDigestMismatchTriggersUpgradeRequired() async {
        let http = AppDurableHTTPStub { _ in
            let body = """
            {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
             "schema_digest":"ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
             "bindings":["text/event-stream"],"capabilities":["aidrobe.ask"]}
            """
            return (200, ["Content-Type": "application/json"], Data(body.utf8))
        }
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let controller = DurableAskController(
            api: api,
            wardrobe: WardrobeStore(api: api),
            accountID: "dev",
            storage: InMemoryDurableThreadStore()
        )
        await controller.probeCapabilities()
        XCTAssertFalse(controller.isDurableAskActive)
        if case .upgradeRequired = controller.connectionState {
            // Expected
        } else {
            XCTFail("Expected .upgradeRequired connection state on schema digest mismatch")
        }
    }

    @MainActor
    func testControllerBackgroundForegroundResumesFromPersistedCursorWithoutCancelOrDuplicates() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "t-lifecycle"
        let scope = DurableThreadScope(
            serverURL: baseURL,
            accountId: "dev",
            productCode: DurableProtocol.productCode,
            threadId: threadID
        )
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(
            scope: scope,
            threadGeneration: Self.generation,
            appliedSeq: 0
        ))

        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/platform/v1/tools":
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let controller = DurableAskController(
            api: api,
            wardrobe: WardrobeStore(api: api),
            accountID: "dev",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        controller.isViewVisible = true

        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }

        // Deliver seq 1..2 (RUN_STARTED + ACTIVITY_SNAPSHOT) on initial subscription.
        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: "run-life",
            eventJSON: #"{"type":"RUN_STARTED","threadId":"t-lifecycle","runId":"run-life","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2,
            threadId: threadID,
            runId: "run-life",
            eventJSON: #"{"type":"ACTIVITY_SNAPSHOT","activityType":"agent.progress","messageId":"p-1","content":{"stage":"processing","progress":50}}"#
        )
        try await waitFor { controller.snapshot?.appliedSeq == 2 }

        // Background: transitions to .backgrounded, marks view invisible, persists cursor=2, does NOT POST /cancel.
        await controller.enterBackground()
        XCTAssertEqual(controller.connectionState, .backgrounded)
        XCTAssertFalse(controller.isViewVisible)
        let persistedAfterBg = try await storage.load(scope: scope)
        XCTAssertEqual(persistedAfterBg?.appliedSeq, 2)
        let cancelCallsAfterBg = (await http.requests).filter { $0.url?.path.hasSuffix("/cancel") == true }
        XCTAssertTrue(cancelCallsAfterBg.isEmpty)

        // Foreground: opens a second and only second subscription starting from after_seq=2 with same generation.
        await controller.enterForeground()
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 2 && controller.connectionState == .live
        }
        XCTAssertTrue(controller.isViewVisible)

        let requestsAfterFg = await stream.requests
        XCTAssertEqual(requestsAfterFg.count, 2)
        let secondURL = try XCTUnwrap(requestsAfterFg[1].url)
        let afterSeq = URLComponents(url: secondURL, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "after_seq" })?.value
        XCTAssertEqual(afterSeq, "2")
        XCTAssertEqual(requestsAfterFg[1].value(forHTTPHeaderField: "X-Durable-Thread-Generation"), Self.generation)

        // Repeated and concurrent enterForeground() calls must not create duplicate subscriptions.
        await controller.enterForeground()
        async let fg1: Void = controller.enterForeground()
        async let fg2: Void = controller.enterForeground()
        async let fg3: Void = controller.enterForeground()
        _ = await (fg1, fg2, fg3)

        // Deliver terminal RUN_FINISHED on the single resumed foreground stream.
        await stream.push(
            seq: 3,
            threadId: threadID,
            runId: "run-life",
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-lifecycle","runId":"run-life","outcome":{"type":"success"}}"#
        )
        try await waitFor { controller.snapshot?.appliedSeq == 3 }

        let finalCount = await stream.connectionCount
        XCTAssertEqual(finalCount, 2)
        XCTAssertTrue(controller.isViewVisible)
        XCTAssertEqual(controller.runs.first(where: { $0.runId == "run-life" })?.status, "completed")
        let cancelCallsAtEnd = (await http.requests).filter { $0.url?.path.hasSuffix("/cancel") == true }
        XCTAssertTrue(cancelCallsAtEnd.isEmpty)

        await controller.detach()
        await stream.finish()
    }

    @MainActor
    func testAccountClearDataInvalidatesControllerBeforeClearingStorageBlocksOldControllerAndRecreatesCleanScope() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "t-clear-data"
        let scope = DurableThreadScope(
            serverURL: baseURL,
            accountId: "dev",
            productCode: DurableProtocol.productCode,
            threadId: threadID
        )

        let timeline = OrderedLifecycleRecorder()
        let storage = RecordingDurableThreadStorage { seq in
            timeline.record("save:\(seq)")
        }
        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/v1/wardrobe-items":
                return (200, ["Content-Type": "application/json"], Data(#"{"items":[],"limit":100,"offset":0,"total":0}"#.utf8))
            case "/platform/v1/tools":
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case "/platform/v1/threads/t-clear-data/runs":
                let body = """
                {"thread_id":"t-clear-data","run_id":"r-should-not-run","status":"accepted","accepted_seq_id":"9",
                 "events_url":"/platform/v1/threads/t-clear-data/events","snapshot_url":"/platform/v1/threads/t-clear-data/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation) {
            timeline.record("stream_terminated")
        }
        let tokens = TokenStore(store: InMemorySecureStore())
        let app = AppModel(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: tokens,
            transport: http,
            clearLocalAccountData: {
                timeline.record("clear_local_data_start")
                try? await storage.clearAll()
                AccountLocalData.clear()
                timeline.record("clear_local_data_end")
            }
        )

        let oldGeneration = app.accountDataGeneration
        let oldController = DurableAskController(
            api: app.api,
            wardrobe: app.wardrobe,
            accountID: "dev",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        oldController.isViewVisible = true
        app.registerDurableAskController(oldController)

        await oldController.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && oldController.connectionState == .live
        }

        // Apply seq 1..2 so persisted storage has a non-empty record before clear-data.
        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: "r-old",
            eventJSON: #"{"type":"RUN_STARTED","threadId":"t-clear-data","runId":"r-old","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2,
            threadId: threadID,
            runId: "r-old",
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-old","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"conv-old","revision":1}]}},"aidrobe":{"item_ids":["\(Self.shirtID)"]}}}
            """
        )
        try await waitFor { oldController.snapshot?.appliedSeq == 2 }
        let savedBeforeClear = try await storage.load(scope: scope)
        XCTAssertEqual(savedBeforeClear?.appliedSeq, 2)

        // Trigger AppModel.clearAccountData(): must invalidate controller/session BEFORE deleting storage.
        await app.clearAccountData()

        // 1. Active stream terminated, zero POST /cancel, observable generation updated.
        try await waitForAsync { await stream.terminatedStreamCount >= 1 }
        XCTAssertTrue(oldController.isInvalidated)
        XCTAssertFalse(oldController.isViewVisible)
        XCTAssertNil(oldController.snapshot)
        XCTAssertEqual(oldController.connectionState, .idle)
        XCTAssertNotEqual(app.accountDataGeneration, oldGeneration)
        let cancelRequests = (await http.requests).filter { $0.url?.path.hasSuffix("/cancel") == true }
        XCTAssertTrue(cancelRequests.isEmpty)

        // 2. Verify ordering: controller invalidation completed before clearLocalAccountData ran.
        let events = timeline.events
        let clearStartIdx = try XCTUnwrap(events.firstIndex(of: "clear_local_data_start"))
        if let termIdx = events.firstIndex(of: "stream_terminated") {
            XCTAssertLessThan(termIdx, clearStartIdx, "Stream must terminate before storage clear: \(events)")
        }
        let savesBeforeClear = await storage.saveHistory.count

        // 3. Repeated and concurrent invalidation calls are idempotent.
        async let inv1: Void = oldController.invalidateForAccountChange()
        async let inv2: Void = oldController.invalidateForAccountChange()
        _ = await (inv1, inv2)
        await oldController.invalidateForAccountChange()

        // 4. Late old-generation frame + old controller actions are ignored and cannot recreate storage.
        await stream.push(
            seq: 3,
            threadId: threadID,
            runId: "r-old",
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-clear-data","runId":"r-old","outcome":{"type":"success"}}"#
        )
        let sentOnOld = await oldController.sendQuestion("不应该发送的旧账号提问")
        XCTAssertFalse(sentOnOld)
        await oldController.attachThread(id: threadID, createIfNew: false)
        await oldController.enterForeground()
        try await Task.sleep(for: .milliseconds(60))

        let recordAfterLateEvents = try await storage.load(scope: scope)
        XCTAssertNil(recordAfterLateEvents)
        let savesAfterLateEvents = await storage.saveHistory.count
        XCTAssertEqual(savesAfterLateEvents, savesBeforeClear)
        let runPostsFromOld = (await http.requests).filter { $0.url?.path.hasSuffix("/runs") == true }
        XCTAssertTrue(runPostsFromOld.isEmpty)
        let streamCountBeforeFresh = await stream.connectionCount
        XCTAssertEqual(streamCountBeforeFresh, 1)

        // 5. Fresh controller created under the new generation starts cleanly at after_seq=0.
        let freshStream = AppDurableStreamStub(generation: Self.generation)
        let freshController = DurableAskController(
            api: app.api,
            wardrobe: app.wardrobe,
            accountID: "dev",
            streamingTransport: freshStream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        app.registerDurableAskController(freshController)
        await freshController.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await freshStream.connectionCount
            return count == 1 && freshController.connectionState == .live
        }

        XCTAssertEqual(freshController.snapshot?.appliedSeq, 0)
        XCTAssertTrue(freshController.recommendedItemIDs.isEmpty)
        let freshRequests = await freshStream.requests
        let freshReq = try XCTUnwrap(freshRequests.first)
        let freshAfterSeq = URLComponents(url: try XCTUnwrap(freshReq.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "after_seq" })?.value
        XCTAssertEqual(freshAfterSeq, "0")

        await freshController.invalidateForAccountChange()
        await freshStream.finish()
        await stream.finish()
    }

    @MainActor
    func testSignOutAndExpiredSessionInvalidateActiveStreamBeforeTokenAndStorageClearWithoutCancel() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "t-signout"
        let scope = DurableThreadScope(
            serverURL: baseURL,
            accountId: "user-1",
            productCode: DurableProtocol.productCode,
            threadId: threadID
        )

        let timeline = OrderedLifecycleRecorder()
        let storage = RecordingDurableThreadStorage()
        let tokens = TokenStore(store: InMemorySecureStore())
        tokens.save(TokenPair(accessToken: "A1", refreshToken: "R1"))

        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/platform/v1/tools":
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation) {
            let stillHasTokens = tokens.tokens != nil
            timeline.record("stream_terminated:tokens=\(stillHasTokens)")
        }

        let app = AppModel(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: nil),
            tokens: tokens,
            transport: http,
            clearLocalAccountData: {
                let tokensAlreadyCleared = tokens.tokens == nil
                timeline.record("clear_local_data:tokensCleared=\(tokensAlreadyCleared)")
                try? await storage.clearAll()
                AccountLocalData.clear()
            }
        )
        app.completeOnboarding()

        let controller = DurableAskController(
            api: app.api,
            wardrobe: app.wardrobe,
            accountID: "user-1",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        controller.isViewVisible = true
        app.registerDurableAskController(controller)

        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }
        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: "r-so",
            eventJSON: #"{"type":"RUN_STARTED","threadId":"t-signout","runId":"r-so","protocolVersion":"1.0"}"#
        )
        try await waitFor { controller.snapshot?.appliedSeq == 1 }

        // Manual sign-out: must tear down active controller/session BEFORE clearing tokens and deleting storage.
        let genBeforeSignOut = app.accountDataGeneration
        await app.signOut()

        try await waitForAsync { await stream.terminatedStreamCount >= 1 }
        XCTAssertTrue(controller.isInvalidated)
        XCTAssertNil(app.tokens.tokens)
        XCTAssertFalse(app.onboardingCompleted)
        XCTAssertNotEqual(app.accountDataGeneration, genBeforeSignOut)
        let recordAfterSignOut = try await storage.load(scope: scope)
        XCTAssertNil(recordAfterSignOut)

        let events = timeline.events
        let clearIdx = try XCTUnwrap(events.firstIndex(where: { $0.hasPrefix("clear_local_data:") }))
        XCTAssertEqual(events[clearIdx], "clear_local_data:tokensCleared=true")
        if let termIdx = events.firstIndex(where: { $0.hasPrefix("stream_terminated:") }) {
            XCTAssertLessThan(termIdx, clearIdx, "Stream must terminate before clearing local data: \(events)")
            XCTAssertEqual(events[termIdx], "stream_terminated:tokens=true")
        }

        // Expired session path (`handle(.expired)`): also tears down an active controller without POST /cancel.
        let expiredStream = AppDurableStreamStub(generation: Self.generation)
        let expiredController = DurableAskController(
            api: app.api,
            wardrobe: app.wardrobe,
            accountID: "user-1",
            streamingTransport: expiredStream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        app.registerDurableAskController(expiredController)
        await expiredController.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await expiredStream.connectionCount
            return count == 1 && expiredController.connectionState == .live
        }

        await app.handle(.expired)
        try await waitForAsync { await expiredStream.terminatedStreamCount >= 1 }
        XCTAssertTrue(expiredController.isInvalidated)
        XCTAssertEqual(app.sessionNotice, "登录已过期，请重新登录")

        let cancelCalls = (await http.requests).filter { $0.url?.path.hasSuffix("/cancel") == true }
        XCTAssertTrue(cancelCalls.isEmpty)

        await stream.finish()
        await expiredStream.finish()
    }

    @MainActor
    func testNotFoundThreadStopsReconnectProvisionsOnFollowUpSendAndLocalizesStages() async throws {
        XCTAssertEqual(
            AskAssistantFeedback.workingCopy("preparing"),
            "正在想怎么帮你…"
        )
        XCTAssertEqual(
            AskAssistantFeedback.workingCopy("consulting_wardrobe"),
            "正在看看你的衣橱…"
        )

        actor ThreadProvisionState {
            var provisionedThreadID: String?
            func markProvisioned(_ id: String) { provisionedThreadID = id }
        }
        let state = ThreadProvisionState()
        let deadThreadID = "thread-dead-404"
        let conversationID = "a168006e-c4b1-49b9-b2ce-8035b897ca37"
        let baseURL = URL(string: "https://api.example.test")!
        let storage = InMemoryDurableThreadStore()
        try await storage.saveConversationBinding(DurableConversationThreadBinding(
            serverURL: baseURL.absoluteString,
            accountId: "dev",
            conversationId: conversationID,
            threadId: deadThreadID,
            threadGeneration: Self.generation
        ))

        let http = AppDurableHTTPStub { req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET" && path == "/platform/v1/tools" {
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            }
            if req.httpMethod == "POST" && path == "/platform/v1/threads" {
                let requestedID = (req.httpBody.flatMap { try? JSONValue.parse($0) })?["thread_id"]?.stringValue ?? UUID().uuidString
                await state.markProvisioned(requestedID)
                let body = """
                {"thread_id":"\(requestedID)","product_code":"aidrobe","latest_seq_id":"0",
                 "home_region":"local","status":"active","thread_generation":"\(Self.generation)"}
                """
                return (201, ["Content-Type": "application/json"], Data(body.utf8))
            }
            if req.httpMethod == "POST" && path.hasPrefix("/platform/v1/threads/") && path.hasSuffix("/runs") {
                let targetID = path.replacingOccurrences(of: "/platform/v1/threads/", with: "")
                    .replacingOccurrences(of: "/runs", with: "")
                if targetID == deadThreadID {
                    let body = #"{"code":"thread_unavailable","message":"Thread unavailable"}"#
                    return (404, ["Content-Type": "application/json"], Data(body.utf8))
                }
                let runID = (req.httpBody.flatMap { try? JSONValue.parse($0) })?["input"]?["runId"]?.stringValue ?? "r-new"
                let body = """
                {"thread_id":"\(targetID)","run_id":"\(runID)","status":"accepted","accepted_seq_id":"1",
                 "events_url":"/platform/v1/threads/\(targetID)/events",
                 "snapshot_url":"/platform/v1/threads/\(targetID)/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }
        let stream = AppDurableStreamStub(generation: Self.generation, failFirstStatus: 404)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let controller = DurableAskController(
            api: api,
            wardrobe: WardrobeStore(api: api),
            accountID: "dev",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(
                acceptPreference: .sseOnly,
                baseReconnectDelay: .milliseconds(20),
                maxReconnectDelay: .milliseconds(40),
                maxReconnectAttempts: nil
            )
        )

        // Attaching a conversation whose mapped Durable Thread returns 404 stops cleanly,
        // prunes the stale binding, and never calls /events with the business conversation ID.
        await controller.attachConversation(id: conversationID)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .idle && controller.snapshot?.isThreadUnavailable == true
        }
        try await Task.sleep(for: .milliseconds(100))
        let countAfter404 = await stream.connectionCount
        XCTAssertEqual(countAfter404, 1)
        XCTAssertEqual(controller.connectionState, .idle)
        let streamRequests = await stream.requests
        XCTAssertTrue(streamRequests.allSatisfy { $0.url?.path.contains(conversationID) == false })
        let prunedBinding = try await storage.loadConversationBinding(
            serverURL: baseURL.absoluteString,
            accountId: "dev",
            productCode: DurableProtocol.productCode,
            conversationId: conversationID
        )
        XCTAssertNil(prunedBinding)

        // Sending a follow-up provisions a brand-new Durable Thread UUID (never the dead thread ID
        // or the business conversation ID) and submits the Run cleanly.
        let sent = await controller.sendQuestion("帮我再加一件薄外套")
        XCTAssertTrue(sent)
        XCTAssertNil(controller.actionError)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 2 && controller.connectionState == .live
        }

        let provisionedThreadID = await state.provisionedThreadID
        let newThreadID = try XCTUnwrap(provisionedThreadID)
        XCTAssertNotEqual(newThreadID, deadThreadID)
        XCTAssertNotEqual(newThreadID, conversationID)

        let requests = await http.requests
        let createPosts = requests.filter { $0.httpMethod == "POST" && $0.url?.path == "/platform/v1/threads" }
        let runPosts = requests.filter { $0.httpMethod == "POST" && $0.url?.path == "/platform/v1/threads/\(newThreadID)/runs" }
        XCTAssertEqual(createPosts.count, 1)
        XCTAssertEqual(runPosts.count, 1)

        await controller.detach()
        await stream.finish()
    }

    @MainActor
    func testCanonicalAnswerStreamRendersBeforeStructuredHydration() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "36DC4BF0-0568-4A2B-B939-B4BCCAA3D85A"
        let conversationID = "46e422aa-4251-4f01-a551-dd292917ddde"
        let answerID = "b6491eb7-d225-4b63-8a84-5745d40a512f"
        let foreignConversationID = "a4b6a2bb-0e5b-4d39-aef2-8c51a35ef0b1"
        let foreignAnswerID = "d42d2c43-9d82-46e8-89b5-0f09e3ac7b21"
        let foreignRunID = "5f1d79c1-5e8c-45b5-9d58-31c64b77d3a2"
        let weatherSummary = "上海 · 12月8日预报 · 小雨 16°C"
        let narrative = "透气面料能让空气和水汽在皮肤与外界之间流动，穿起来更干爽舒适。"
        let canonicalAnswer = weatherSummary + "\n\n" + narrative
        let canonicalAnswerJSON = try XCTUnwrap(
            String(data: JSONEncoder().encode(canonicalAnswer), encoding: .utf8)
        )
        let weatherSummaryJSON = try XCTUnwrap(
            String(data: JSONEncoder().encode(weatherSummary), encoding: .utf8)
        )
        let canonicalContentEvent = try XCTUnwrap(String(
            data: JSONSerialization.data(withJSONObject: [
                "type": "TEXT_MESSAGE_CONTENT", "messageId": "m-answer", "delta": canonicalAnswer,
            ]),
            encoding: .utf8
        ))

        let http = AppDurableHTTPStub { req in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/platform/v1/products/aidrobe/capabilities"):
                let body = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)",
                 "bindings":["text/event-stream"],
                 "capabilities":["aidrobe.ask","aidrobe.canonical_answer_reader/1","aidrobe.canonical_answer_stream/1"]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case ("GET", "/platform/v1/tools"):
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case ("POST", "/platform/v1/threads/\(threadID)/runs"):
                let requestBody = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
                )
                let input = try XCTUnwrap(requestBody["input"] as? [String: Any])
                let acceptedRunID = try XCTUnwrap(input["runId"] as? String)
                let response = """
                {"thread_id":"\(threadID)","run_id":"\(acceptedRunID)","status":"accepted","accepted_seq_id":"0",
                 "events_url":"/platform/v1/threads/\(threadID)/events",
                 "snapshot_url":"/platform/v1/threads/\(threadID)/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(response.utf8))
            case ("GET", "/v1/ask/conversations/\(conversationID)"):
                let body = """
                {
                  "conversation_id": "\(conversationID)",
                  "messages": [
                    {
                      "id": "11111111-1111-4111-8111-111111111111",
                      "role": "user",
                      "content": "Why do breathable fabrics feel comfortable?",
                      "created_at": "2026-12-05T17:10:00Z"
                    },
                    {
                      "id": "22222222-2222-4222-8222-222222222222",
                      "role": "assistant",
                      "content": \(canonicalAnswerJSON),
                      "ask_session_id": "\(answerID)",
                      "item_refs": [],
                      "weather_contexts": [
                        {
                          "date": "2026-12-08",
                          "location_name": "上海",
                          "kind": "daily_forecast",
                          "temperature_c": 16,
                          "condition": "小雨",
                          "rain_probability": 0.8,
                          "feels_like_c": 14,
                          "summary": \(weatherSummaryJSON)
                        }
                      ],
                      "created_at": "2026-12-05T17:10:05Z"
                    }
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let wardrobe = WardrobeStore(api: api)
        let askModel = AskModel(api: api, wardrobe: wardrobe)
        let storage = InMemoryDurableThreadStore()
        let controller = DurableAskController(
            api: api,
            wardrobe: wardrobe,
            accountID: "dev",
            streamingTransport: stream,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        let hydrated = XCTestExpectation(description: "Exact committed answer hydrated into the native timeline")
        hydrated.assertForOverFulfill = true
        controller.onConfirmedConversation = { [weak controller] convID, ansID, response in
            let applied = await askModel.syncConfirmedConversation(
                convID, answerID: ansID, prefetched: response,
                preferredEntryID: controller?.submittedTurn?.entryID
            )
            XCTAssertEqual(convID, conversationID)
            XCTAssertEqual(ansID, answerID)
            XCTAssertTrue(applied, "Authenticated canonical response must update the timeline")
            hydrated.fulfill()
        }

        await controller.probeCapabilities()
        XCTAssertTrue(controller.capabilities?.supportsCanonicalAnswerStream == true)
        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }
        let accepted = await controller.sendQuestion("Why do breathable fabrics feel comfortable?")
        XCTAssertTrue(accepted)
        let runID = try XCTUnwrap(controller.submittedTurn?.runID)
        let submittedEntry = try XCTUnwrap(controller.provisionalEntry(canonicalEntryID: nil, garments: []))
        XCTAssertEqual(submittedEntry.id, UUID(uuidString: runID))
        XCTAssertEqual(submittedEntry.question, "Why do breathable fabrics feel comfortable?")

        // A different Run may settle while this submitted Run is still waiting
        // for its first event. Its commit must not hydrate into the new turn.
        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: foreignRunID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"\#(foreignRunID)","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2,
            threadId: threadID,
            runId: foreignRunID,
            eventJSON: #"{"type":"ACTIVITY_SNAPSHOT","activityType":"agent.progress","messageId":"foreign-progress","content":{"stage":"processing","progress":50}}"#
        )
        await stream.push(
            seq: 3,
            threadId: threadID,
            runId: foreignRunID,
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"\(foreignAnswerID)","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-foreign","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(foreignConversationID)","revision":0},{"aggregate_type":"ask_session","aggregate_id":"\(foreignAnswerID)","revision":1}]}}}}
            """
        )
        await stream.push(
            seq: 4,
            threadId: threadID,
            runId: foreignRunID,
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"\#(threadID)","runId":"\#(foreignRunID)","outcome":{"type":"success"}}"#
        )
        try await waitForAsync { controller.snapshot?.appliedSeq == 4 }
        XCTAssertNil(controller.resolvedAnswer, "A completed foreign Run must not resolve the submitted Run's answer")
        XCTAssertEqual(controller.runTiming?.runID, runID)
        XCTAssertNil(controller.runTiming?.elapsedMilliseconds[.firstActivity])
        XCTAssertNil(controller.runTiming?.elapsedMilliseconds[.firstStreamText])
        XCTAssertNil(controller.runTiming?.elapsedMilliseconds[.terminal])
        let foreignReads = (await http.requests).filter {
            $0.url?.path == "/v1/ask/conversations/\(foreignConversationID)"
        }
        XCTAssertTrue(foreignReads.isEmpty)

        // Now the submitted Run commits and streams the exact canonical answer.
        await stream.push(
            seq: 5,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"\#(runID)","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 6,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"ACTIVITY_SNAPSHOT","activityType":"agent.progress","messageId":"own-progress","content":{"stage":"processing","progress":50}}"#
        )
        await stream.push(
            seq: 7,
            threadId: threadID,
            runId: runID,
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"\(answerID)","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-live","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(conversationID)","revision":0},{"aggregate_type":"ask_session","aggregate_id":"\(answerID)","revision":1}]}}}}
            """
        )
        await stream.push(
            seq: 8,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"TEXT_MESSAGE_START","messageId":"m-answer","role":"assistant"}"#
        )
        await stream.push(
            seq: 9,
            threadId: threadID,
            runId: runID,
            eventJSON: canonicalContentEvent
        )
        await stream.push(
            seq: 10,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"TEXT_MESSAGE_END","messageId":"m-answer"}"#
        )
        try await waitForAsync { controller.snapshot?.appliedSeq == 10 }
        XCTAssertNil(controller.resolvedAnswer, "Do not fetch the full conversation before the canonical stream ends")
        XCTAssertEqual(controller.currentTurnProjectedMessages.last?.content, canonicalAnswer)
        let liveEntry = try XCTUnwrap(controller.provisionalEntry(canonicalEntryID: nil, garments: []))
        XCTAssertEqual(liveEntry.id, submittedEntry.id, "Text deltas must not replace the turn")
        if case let .answered(_, text, _) = liveEntry.state {
            XCTAssertEqual(text, canonicalAnswer)
        } else {
            XCTFail("Expected streamed narrative in the stable timeline entry")
        }
        XCTAssertTrue(liveEntry.weatherContexts.isEmpty)
        let liveTiming = try XCTUnwrap(controller.runTiming)
        let activityMs = try XCTUnwrap(liveTiming.elapsedMilliseconds[.firstActivity])
        let firstTextMs = try XCTUnwrap(liveTiming.elapsedMilliseconds[.firstStreamText])
        XCTAssertLessThanOrEqual(activityMs, firstTextMs)
        XCTAssertEqual(liveTiming.elapsedMilliseconds[.firstAnswerText], firstTextMs)
        XCTAssertNil(liveTiming.elapsedMilliseconds[.canonicalHydration])
        XCTAssertNil(liveTiming.elapsedMilliseconds[.terminal])
        let earlyConversationReads = (await http.requests).filter {
            $0.url?.path == "/v1/ask/conversations/\(conversationID)"
        }
        XCTAssertTrue(earlyConversationReads.isEmpty)

        await stream.push(
            seq: 11,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"\#(threadID)","runId":"\#(runID)","outcome":{"type":"success"}}"#
        )

        // Wait on the actual hydration callback, not a three-second polling
        // race on a loaded simulator. The callback verifies the exact answer
        // identity and successful application before signalling completion.
        let hydrationResult = await XCTWaiter.fulfillment(of: [hydrated], timeout: 15)
        XCTAssertEqual(hydrationResult, .completed,
                       "Terminal hydration failed: seq=\(controller.snapshot?.appliedSeq ?? -1), "
                       + "error=\(controller.answerResolutionError ?? "none")")
        XCTAssertTrue(askModel.hasAnswered(sessionID: answerID))

        // The terminal event unlocks one structured-data hydration for AskModel/history.
        XCTAssertEqual(controller.resolvedAnswer?.text, canonicalAnswer)
        XCTAssertEqual(controller.resolvedAnswer?.conversationID, conversationID)
        XCTAssertEqual(askModel.conversationID, conversationID)
        XCTAssertEqual(askModel.entries.last?.id, submittedEntry.id, "Hydration must update the same timeline row")
        XCTAssertNil(controller.provisionalEntry(canonicalEntryID: submittedEntry.id, garments: []),
                     "Canonical and provisional rows must never coexist for the same Run")
        XCTAssertEqual(askModel.entries.filter { $0.id == submittedEntry.id }.count, 1)
        let canonicalTiming = try XCTUnwrap(controller.runTiming)
        let terminalMs = try XCTUnwrap(canonicalTiming.elapsedMilliseconds[.terminal])
        let hydrationMs = try XCTUnwrap(canonicalTiming.elapsedMilliseconds[.canonicalHydration])
        XCTAssertLessThanOrEqual(firstTextMs, terminalMs)
        XCTAssertLessThanOrEqual(terminalMs, hydrationMs)
        XCTAssertEqual(canonicalTiming.elapsedMilliseconds[.firstStreamText], firstTextMs)
        controller.recordStructuredComponentsPresented(entryID: UUID(), canonical: true)
        XCTAssertNil(controller.runTiming?.elapsedMilliseconds[.firstStructuredComponent])
        controller.recordStructuredComponentsPresented(entryID: submittedEntry.id, canonical: true)
        let firstComponent = try XCTUnwrap(controller.runTiming?.elapsedMilliseconds[.firstStructuredComponent])
        XCTAssertGreaterThanOrEqual(firstComponent, hydrationMs)
        XCTAssertEqual(controller.runTiming?.elapsedMilliseconds[.canonicalComponentsPresented], firstComponent)
        controller.recordStructuredComponentsPresented(entryID: submittedEntry.id, canonical: true)
        XCTAssertEqual(controller.runTiming?.elapsedMilliseconds[.firstStructuredComponent], firstComponent)
        let weatherContexts = try XCTUnwrap(askModel.entries.last?.weatherContexts)
        XCTAssertEqual(weatherContexts.count, 1)
        XCTAssertEqual(weatherContexts[0].locationName, "上海")
        XCTAssertEqual(weatherContexts[0].temperatureC, 16)
        let composition = AskAnswerComposition(text: canonicalAnswer, weatherContexts: weatherContexts)
        XCTAssertEqual(composition.components.map(\.kind), [.weather, .narrative])
        let composedNarrative = composition.components.compactMap { component -> String? in
            guard case let .narrative(text) = component else { return nil }
            return text
        }.first
        XCTAssertEqual(composedNarrative, narrative, "Structured weather summary must not be duplicated in prose")
        if case let .answered(sid, text, _) = askModel.entries.last?.state {
            XCTAssertEqual(sid, answerID)
            XCTAssertEqual(text, canonicalAnswer)
        } else {
            XCTFail("Expected canonical answered entry in AskModel")
        }

        let conversationReads = (await http.requests).filter { $0.url?.path == "/v1/ask/conversations/\(conversationID)" }
        XCTAssertEqual(conversationReads.count, 1, "Render the already verified response instead of fetching it again")

        // Generic ack is preserved ONLY as commit metadata, NEVER in user-facing visibleProjectedMessages.
        XCTAssertNil(controller.commitAckMetadata)
        XCTAssertEqual(controller.visibleProjectedMessages.last?.content, canonicalAnswer)

        // Conversation -> Thread binding was persisted for future history reopen / app relaunch.
        let binding = try await storage.loadConversationBinding(
            serverURL: baseURL.absoluteString,
            accountId: "dev",
            productCode: DurableProtocol.productCode,
            conversationId: conversationID
        )
        XCTAssertEqual(binding?.threadId, threadID)
        XCTAssertEqual(binding?.threadGeneration, Self.generation)

        await controller.detach()
        await stream.finish()
    }


    @MainActor
    func testLegacyCapabilitiesHydrateConfirmedAskBeforeRunTerminal() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "36DC4BF0-0568-4A2B-B939-B4BCCAA3D85A"
        let runID = "DA6D879F-AC5F-4831-A9D3-B45B8300FF5A"
        let conversationID = "46e422aa-4251-4f01-a551-dd292917ddde"
        let answerID = "b6491eb7-d225-4b63-8a84-5745d40a512f"
        let canonicalAnswer = "这是一条来自旧版服务端的已保存回答。"
        let answerJSON = try XCTUnwrap(
            String(data: JSONEncoder().encode(canonicalAnswer), encoding: .utf8)
        )

        let http = AppDurableHTTPStub { req in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/platform/v1/products/aidrobe/capabilities"):
                let body = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)",
                 "bindings":["text/event-stream"],"capabilities":["aidrobe.ask"]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case ("GET", "/platform/v1/tools"):
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case ("GET", "/v1/ask/conversations/\(conversationID)"):
                let body = """
                {
                  "conversation_id": "\(conversationID)",
                  "messages": [
                    {"id":"11111111-1111-4111-8111-111111111111","role":"user",
                     "content":"旧版兼容问题","created_at":"2026-12-07T06:00:00Z"},
                    {"id":"22222222-2222-4222-8222-222222222222","role":"assistant",
                     "content":\(answerJSON),"ask_session_id":"\(answerID)",
                     "item_refs":[],"created_at":"2026-12-07T06:00:05Z"}
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let controller = DurableAskController(
            api: api,
            wardrobe: WardrobeStore(api: api),
            accountID: "dev",
            streamingTransport: stream,
            storage: InMemoryDurableThreadStore(),
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        await controller.probeCapabilities()
        XCTAssertFalse(controller.capabilities?.supportsCanonicalAnswerStream == true)
        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }

        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"\#(runID)","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2,
            threadId: threadID,
            runId: runID,
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"\(answerID)","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-legacy","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(conversationID)","revision":0},{"aggregate_type":"ask_session","aggregate_id":"\(answerID)","revision":1}]}}}}
            """
        )

        try await waitFor {
            controller.resolvedAnswer?.text == canonicalAnswer
        }
        let activeRun = try XCTUnwrap(controller.runs.first(where: { $0.runId == runID }))
        XCTAssertEqual(activeRun.status, "running", "Legacy hydration intentionally does not wait for RUN_FINISHED")
        let conversationReads = (await http.requests).filter {
            $0.url?.path == "/v1/ask/conversations/\(conversationID)"
        }
        XCTAssertEqual(conversationReads.count, 1)

        await stream.push(
            seq: 3,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"\#(threadID)","runId":"\#(runID)","outcome":{"type":"success"}}"#
        )
        await controller.detach()
        await stream.finish()
    }


    @MainActor
    func testCanonicalReaderCapabilityFallsBackAfterSuccessWhenWriterFlagIsOff() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "36DC4BF0-0568-4A2B-B939-B4BCCAA3D85A"
        let runID = "DA6D879F-AC5F-4831-A9D3-B45B8300FF5A"
        let conversationID = "46e422aa-4251-4f01-a551-dd292917ddde"
        let answerID = "b6491eb7-d225-4b63-8a84-5745d40a512f"
        let canonicalAnswer = "写入开关关闭时，仍应在成功后读取已保存的完整回答。"
        let answerJSON = try XCTUnwrap(
            String(data: JSONEncoder().encode(canonicalAnswer), encoding: .utf8)
        )

        let http = AppDurableHTTPStub { req in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/platform/v1/products/aidrobe/capabilities"):
                let body = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)",
                 "bindings":["text/event-stream"],
                 "capabilities":["aidrobe.ask","aidrobe.canonical_answer_reader/1"]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case ("GET", "/platform/v1/tools"):
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case ("GET", "/v1/ask/conversations/\(conversationID)"):
                let body = """
                {
                  "conversation_id": "\(conversationID)",
                  "messages": [
                    {"id":"11111111-1111-4111-8111-111111111111","role":"user",
                     "content":"写入开关关闭的兼容问题","created_at":"2026-12-07T06:00:00Z"},
                    {"id":"22222222-2222-4222-8222-222222222222","role":"assistant",
                     "content":\(answerJSON),"ask_session_id":"\(answerID)",
                     "item_refs":[],"created_at":"2026-12-07T06:00:05Z"}
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let controller = DurableAskController(
            api: api,
            wardrobe: WardrobeStore(api: api),
            accountID: "dev",
            streamingTransport: stream,
            storage: InMemoryDurableThreadStore(),
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        await controller.probeCapabilities()
        XCTAssertTrue(controller.capabilities?.supportsCanonicalAnswerReader == true)
        XCTAssertFalse(controller.capabilities?.supportsCanonicalAnswerStream == true)
        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }

        await stream.push(
            seq: 1,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"\#(runID)","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2,
            threadId: threadID,
            runId: runID,
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"\(answerID)","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-writer-off","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(conversationID)","revision":0},{"aggregate_type":"ask_session","aggregate_id":"\(answerID)","revision":1}]}}}}
            """
        )
        await stream.push(
            seq: 3,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"TEXT_MESSAGE_START","messageId":"m-ack","role":"assistant"}"#
        )
        await stream.push(
            seq: 4,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"TEXT_MESSAGE_CONTENT","messageId":"m-ack","delta":"已保存这条回答。"}"#
        )
        await stream.push(
            seq: 5,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"TEXT_MESSAGE_END","messageId":"m-ack"}"#
        )
        try await waitForAsync { controller.snapshot?.appliedSeq == 5 }
        XCTAssertEqual(controller.runs.map(\.status), ["running"])
        XCTAssertNil(controller.resolvedAnswer)
        XCTAssertTrue(controller.visibleProjectedMessages.isEmpty, "The generic acknowledgement remains metadata, not the answer")
        let earlyReads = (await http.requests).filter {
            $0.url?.path == "/v1/ask/conversations/\(conversationID)"
        }
        XCTAssertTrue(earlyReads.isEmpty, "A reader-capable server must defer hydration until the Run settles")

        await stream.push(
            seq: 6,
            threadId: threadID,
            runId: runID,
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"\#(threadID)","runId":"\#(runID)","outcome":{"type":"success"}}"#
        )
        try await waitFor { controller.resolvedAnswer?.text == canonicalAnswer }
        let finalReads = (await http.requests).filter {
            $0.url?.path == "/v1/ask/conversations/\(conversationID)"
        }
        XCTAssertEqual(finalReads.count, 1)
        await controller.detach()
        await stream.finish()
    }


    @MainActor
    func testReaderOnlyCapabilityKeepsImmediateHydrationForSubmittedRun() async throws {
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "t-reader-live"
        let conversationID = "46e422aa-4251-4f01-a551-dd292917ddde"
        let answerID = "b6491eb7-d225-4b63-8a84-5745d40a512f"
        let canonicalAnswer = "新写入关闭时，本机刚提交的旧路径仍应即时读取已保存回答。"
        let answerJSON = try XCTUnwrap(
            String(data: JSONEncoder().encode(canonicalAnswer), encoding: .utf8)
        )
        let storage = InMemoryDurableThreadStore()
        let scope = DurableThreadScope(
            serverURL: baseURL, accountId: "dev", productCode: DurableProtocol.productCode, threadId: threadID
        )
        try await storage.save(PersistedThreadRecord(
            scope: scope, threadGeneration: Self.generation, appliedSeq: 0
        ))

        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/platform/v1/products/aidrobe/capabilities":
                let body = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)",
                 "bindings":["text/event-stream"],
                 "capabilities":["aidrobe.ask","aidrobe.canonical_answer_reader/1"]}
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/tools":
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case "/platform/v1/threads/\(threadID)/runs":
                let requestObject = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
                )
                let input = try XCTUnwrap(requestObject["input"] as? [String: Any])
                let runID = try XCTUnwrap(input["runId"] as? String)
                let body = """
                {"thread_id":"\(threadID)","run_id":"\(runID)","status":"accepted","accepted_seq_id":"0",
                 "events_url":"/platform/v1/threads/\(threadID)/events",
                 "snapshot_url":"/platform/v1/threads/\(threadID)/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            case "/v1/ask/conversations/\(conversationID)":
                let body = """
                {
                  "conversation_id":"\(conversationID)",
                  "messages":[
                    {"id":"22222222-2222-4222-8222-222222222222","role":"assistant",
                     "content":\(answerJSON),"ask_session_id":"\(answerID)","item_refs":[],
                     "created_at":"2026-12-07T06:00:05Z"}
                  ]
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let stream = AppDurableStreamStub(generation: Self.generation)
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let controller = DurableAskController(
            api: api, wardrobe: WardrobeStore(api: api), accountID: "dev",
            streamingTransport: stream, storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        await controller.probeCapabilities()
        XCTAssertTrue(controller.capabilities?.supportsCanonicalAnswerReader == true)
        XCTAssertFalse(controller.capabilities?.supportsCanonicalAnswerStream == true)
        await controller.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream.connectionCount
            return count == 1 && controller.connectionState == .live
        }
        let accepted = await controller.sendQuestion("reader-only live fallback")
        XCTAssertTrue(accepted)
        let runID = try XCTUnwrap(controller.submittedTurn?.runID)

        await stream.push(
            seq: 1, threadId: threadID, runId: runID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"t-reader-live","runId":"\#(runID)","protocolVersion":"1.0"}"#
        )
        await stream.push(
            seq: 2, threadId: threadID, runId: runID,
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"\(answerID)","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-reader-live","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(conversationID)","revision":0},{"aggregate_type":"ask_session","aggregate_id":"\(answerID)","revision":1}]}}}}
            """
        )
        try await waitFor { controller.resolvedAnswer?.text == canonicalAnswer }
        let activeRun = try XCTUnwrap(controller.runs.first(where: { $0.runId == runID }))
        XCTAssertEqual(activeRun.status, "running", "Reader-only capability must not delay new legacy-writer Runs")
        let reads = (await http.requests).filter { $0.url?.path == "/v1/ask/conversations/\(conversationID)" }
        XCTAssertEqual(reads.count, 1)

        await stream.push(
            seq: 3, threadId: threadID, runId: runID,
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-reader-live","runId":"\#(runID)","outcome":{"type":"success"}}"#
        )
        await controller.detach()
        await stream.finish()
    }

    @MainActor
    func testReopenAfterRelaunchResumesMappedThreadWithoutBusinessId404AndIgnoresUnboundLegacy() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "aidrobe-app-reopen-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseURL = URL(string: "http://127.0.0.1:18081")!
        let threadID = "36DC4BF0-0568-4A2B-B939-B4BCCAA3D85A"
        let generation = "898649d7-0781-423b-a56d-e6bab47864ad"
        let conversationID = "46e422aa-4251-4f01-a551-dd292917ddde"

        let http = AppDurableHTTPStub { req in
            switch req.url?.path {
            case "/platform/v1/tools":
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()),
            transport: http
        )
        let wardrobe = WardrobeStore(api: api)

        // Process 1: Durable Thread runs and confirms ask_conversation, persisting cursor=2 + mapping.
        let stream1 = AppDurableStreamStub(generation: generation)
        let store1 = DurableThreadFileStore(directory: tempDir)
        let controller1 = DurableAskController(
            api: api,
            wardrobe: wardrobe,
            accountID: "dev",
            streamingTransport: stream1,
            storage: store1,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        await controller1.attachThread(id: threadID, createIfNew: false)
        try await waitForAsync {
            let count = await stream1.connectionCount
            return count == 1 && controller1.connectionState == .live
        }
        await stream1.push(
            seq: 1,
            threadId: threadID,
            runId: "r-orig",
            eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"r-orig","protocolVersion":"1.0"}"#
        )
        await stream1.push(
            seq: 2,
            threadId: threadID,
            runId: "r-orig",
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"ans-1","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-1","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(conversationID)","revision":0}]}}}}
            """
        )
        try await waitFor { controller1.snapshot?.appliedSeq == 2 }
        await controller1.detach()
        await stream1.finish()

        // Process 2 (simulated app relaunch with fresh store + controller):
        // reopening the business conversation resolves the real Durable Thread ID, generation, and after_seq=2.
        let stream2 = AppDurableStreamStub(generation: generation)
        let store2 = DurableThreadFileStore(directory: tempDir)
        let controller2 = DurableAskController(
            api: api,
            wardrobe: wardrobe,
            accountID: "dev",
            streamingTransport: stream2,
            storage: store2,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        await controller2.attachConversation(id: conversationID)
        try await waitForAsync {
            let count = await stream2.connectionCount
            return count == 1 && controller2.connectionState == .live
        }

        XCTAssertEqual(controller2.activeThreadID, threadID)
        XCTAssertEqual(controller2.activeConversationID, conversationID)
        let resumedRequests = await stream2.requests
        XCTAssertEqual(resumedRequests.count, 1)
        let resumedURL = try XCTUnwrap(resumedRequests[0].url)
        XCTAssertEqual(resumedURL.path, "/platform/v1/threads/\(threadID)/events")
        let resumedAfterSeq = URLComponents(url: resumedURL, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "after_seq" })?.value
        XCTAssertEqual(resumedAfterSeq, "2")
        XCTAssertEqual(resumedRequests[0].value(forHTTPHeaderField: "X-Durable-Thread-Generation"), generation)

        // Opening an unbound legacy conversation must NOT send a /threads/{conversationId}/events 404 request.
        await controller2.attachConversation(id: "conv-legacy-unbound")
        XCTAssertNil(controller2.activeThreadID)
        XCTAssertEqual(controller2.activeConversationID, "conv-legacy-unbound")
        let finalStreamRequests = await stream2.requests
        XCTAssertEqual(finalStreamRequests.count, 1)
        XCTAssertTrue(finalStreamRequests.allSatisfy { $0.url?.path.contains("conv-legacy-unbound") == false })

        await controller2.detach()
        await stream2.finish()
    }

    @MainActor
    func testFreshDeviceRecoversExactServerBoundHistoryWithoutCreatingRun() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "ask-history-server-binding-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let baseURL = URL(string: "http://127.0.0.1:18081")!
        let threadID = "server-history-thread"
        let generation = "898649d7-0781-423b-a56d-e6bab47864ad"
        let conversationID = "46e422aa-4251-4f01-a551-dd292917ddde"
        let answerID = "45e422aa-4251-4f01-a551-dd292917ddde"
        let runID = "confirmed-answer-run"
        let http = AppDurableHTTPStub { req in
            let payload: String
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/platform/v1/products/aidrobe/capabilities"):
                payload = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)","bindings":["text/event-stream"],
                 "capabilities":["aidrobe.ask","aidrobe.ask_history_binding/1"]}
                """
            case ("GET", "/platform/v1/aidrobe/conversations/\(conversationID)/binding"):
                payload = """
                {"thread_id":"\(threadID)","thread_generation":"\(generation)","run_id":"\(runID)","answer_id":"\(answerID)"}
                """
            case ("GET", "/platform/v1/tools"):
                payload = #"{"tools":[]}"#
            default:
                return (404, [:], Data())
            }
            return (200, ["Content-Type": "application/json"], Data(payload.utf8))
        }
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()), transport: http
        )
        let stream = AppDurableStreamStub(generation: generation)
        let controller = DurableAskController(
            api: api, wardrobe: WardrobeStore(api: api), accountID: "dev",
            streamingTransport: stream, storage: DurableThreadFileStore(directory: directory),
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        await controller.probeCapabilities()
        await controller.attachConversation(id: conversationID)
        try await waitForAsync { await stream.connectionCount == 1 }
        XCTAssertEqual(controller.activeThreadID, threadID)
        XCTAssertEqual(controller.activeConversationID, conversationID)
        await stream.push(seq: 1, threadId: threadID, runId: runID,
            eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"\#(runID)","protocolVersion":"1.0"}"#)
        await stream.push(seq: 2, threadId: threadID, runId: runID,
            eventJSON: #"{"type":"SUBAGENT_STARTED","subagentRunId":"decision","name":"aidrobe.ask"}"#)
        await stream.push(seq: 3, threadId: threadID, runId: runID,
            eventJSON: """
            {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"\(answerID)","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"commit","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(conversationID)","revision":0}]}}}}
            """)
        await stream.push(seq: 4, threadId: threadID, runId: runID,
            eventJSON: #"{"type":"SUBAGENT_FINISHED","subagentRunId":"decision"}"#)
        await stream.push(seq: 5, threadId: threadID, runId: runID,
            eventJSON: #"{"type":"RUN_FINISHED","threadId":"\#(threadID)","runId":"\#(runID)","outcome":{"type":"success"}}"#)
        try await waitFor { controller.historyProcessRunID == runID }
        XCTAssertEqual(controller.historyProcessRunID, runID)
        let requests = await http.requests
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod != "POST" })
        XCTAssertFalse(requests.contains { $0.url?.path.contains("/threads/\(conversationID)") == true })
        // A newer active run cannot inherit the history panel's explicit Run ID.
        await stream.push(seq: 6, threadId: threadID, runId: "new-run",
            eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"new-run","protocolVersion":"1.0"}"#)
        try await waitFor { controller.snapshot?.appliedSeq == 6 }
        XCTAssertNil(controller.historyProcessRunID)
        await controller.detach()
        await stream.finish()
    }

    @MainActor
    func testFirstAskDesignerToolRoundRelaunchBeforeDomainCommitResumesWithoutReposting() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "first-ask-recovery-\(UUID().uuidString)", directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let baseURL = URL(string: "https://api.example.test")!
        let threadID = "first-ask-before-commit"
        let scope = DurableThreadScope(serverURL: baseURL, accountId: "dev", threadId: threadID)
        let store1 = DurableThreadFileStore(directory: directory)
        try await store1.save(PersistedThreadRecord(scope: scope, threadGeneration: Self.generation))
        let http = AppDurableHTTPStub { req in
            switch (req.httpMethod, req.url?.path) {
            case ("GET", "/platform/v1/products/aidrobe/capabilities"):
                let response = """
                {"product_code":"aidrobe","protocol_version":"1.0","delivery_profile":"durable/1",
                 "schema_digest":"\(DurableProtocol.pinnedSchemaDigest)","bindings":["text/event-stream"],
                 "capabilities":["aidrobe.ask","aidrobe.canonical_answer_stream/1","aidrobe.canonical_answer_reader/1"]}
                """
                return (200, ["Content-Type": "application/json"], Data(response.utf8))
            case ("GET", "/platform/v1/tools"):
                return (200, ["Content-Type": "application/json"], Data(#"{"tools":[]}"#.utf8))
            case ("POST", "/platform/v1/threads/\(threadID)/runs"):
                let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])
                let input = try XCTUnwrap(payload["input"] as? [String: Any])
                let runID = try XCTUnwrap(input["runId"] as? String)
                let response = """
                {"thread_id":"\(threadID)","run_id":"\(runID)","status":"accepted","accepted_seq_id":"0",
                 "events_url":"/platform/v1/threads/\(threadID)/events",
                 "snapshot_url":"/platform/v1/threads/\(threadID)/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(response.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()), transport: http
        )
        let wardrobe = WardrobeStore(api: api)
        let stream1 = AppDurableStreamStub(generation: Self.generation)
        let controller1 = DurableAskController(
            api: api, wardrobe: wardrobe, accountID: "dev", streamingTransport: stream1, storage: store1,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        await controller1.probeCapabilities()
        await controller1.attachThread(id: threadID)
        try await waitFor { controller1.connectionState == .live }
        let accepted = await controller1.sendQuestion("第一次提问，还没有会话 ID")
        XCTAssertTrue(accepted)
        let runID = try XCTUnwrap(controller1.submittedTurn?.runID)
        await stream1.push(seq: 1, threadId: threadID, runId: runID,
                           eventJSON: #"{"type":"RUN_STARTED","threadId":"\#(threadID)","runId":"\#(runID)","protocolVersion":"1.0"}"#)
        // The backend publishes this stage while consulting the wardrobe and running the
        // Designer tool loop. It is activity state on the existing Run, not a new request.
        await stream1.push(seq: 2, threadId: threadID, runId: runID,
                           eventJSON: #"{"type":"ACTIVITY_SNAPSHOT","activityType":"agent.progress","messageId":"\#(runID)/activity","content":{"stage":"consulting_wardrobe"}}"#)
        await stream1.push(seq: 3, threadId: threadID, runId: runID,
                           eventJSON: #"{"type":"TEXT_MESSAGE_START","messageId":"m-live","role":"assistant"}"#)
        await stream1.push(seq: 4, threadId: threadID, runId: runID,
                           eventJSON: #"{"type":"TEXT_MESSAGE_CONTENT","messageId":"m-live","delta":"已经开始回答"}"#)
        try await waitFor { controller1.snapshot?.appliedSeq == 4 }
        XCTAssertEqual(
            controller1.snapshot?.projection.runtimeProjection["runs"]?[runID]?["activities"]?["\(runID)/activity"]?["content"]?["stage"]?.stringValue,
            "consulting_wardrobe"
        )
        XCTAssertNil(controller1.confirmedConversationID)
        let persisted = try await store1.loadActiveAsk(
            serverURL: scope.serverURL, accountId: scope.accountId, productCode: scope.productCode
        )
        XCTAssertEqual(persisted?.runId, runID)
        XCTAssertEqual(persisted?.scope, scope)
        let foreignAccount = try await store1.loadActiveAsk(
            serverURL: scope.serverURL, accountId: "other", productCode: scope.productCode
        )
        XCTAssertNil(foreignAccount)

        // A process exit is not an explicit detach/new conversation. Only the
        // subscription stops; the persisted pointer must survive a new store.
        await controller1.enterBackground()
        await stream1.finish()
        let store2 = DurableThreadFileStore(directory: directory)
        let offlineHTTP = AppDurableHTTPStub { _ in (503, [:], Data()) }
        let offlineAPI = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: baseURL, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()), transport: offlineHTTP
        )
        let offlineController = DurableAskController(
            api: offlineAPI, wardrobe: WardrobeStore(api: offlineAPI), accountID: "dev", storage: store2
        )
        await offlineController.probeCapabilities()
        let offlineRestored = await offlineController.restoreActiveSubmission()
        XCTAssertTrue(offlineRestored)
        XCTAssertEqual(offlineController.submittedTurn?.runID, runID)
        XCTAssertTrue(offlineController.hasUnsettledSubmission, "Offline recovery must not permit another Ask")
        XCTAssertFalse(offlineController.canSubmitQuestion)
        XCTAssertNil(offlineController.activeThreadID)
        XCTAssertNotNil(offlineController.actionError)
        let stream2 = AppDurableStreamStub(generation: Self.generation)
        let controller2 = DurableAskController(
            api: api, wardrobe: wardrobe, accountID: "dev", streamingTransport: stream2, storage: store2,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        await controller2.probeCapabilities()
        let restored = await controller2.restoreActiveSubmission()
        XCTAssertTrue(restored)
        try await waitFor { controller2.connectionState == .live && controller2.snapshot?.appliedSeq == 4 }
        XCTAssertEqual(controller2.activeThreadID, threadID)
        XCTAssertEqual(controller2.submittedTurn?.runID, runID)
        XCTAssertNil(controller2.runTiming, "Do not reconstruct monotonic metrics from a previous process")
        XCTAssertEqual(controller2.submittedTurn?.question, controller1.submittedTurn?.question)
        XCTAssertEqual(controller2.currentTurnProjectedMessages.last?.content, "已经开始回答")
        XCTAssertEqual(
            controller2.snapshot?.projection.runtimeProjection["runs"]?[runID]?["activities"]?["\(runID)/activity"]?["content"]?["stage"]?.stringValue,
            "consulting_wardrobe",
            "The in-flight Designer activity must survive process relaunch with its original Run identity."
        )
        XCTAssertFalse(controller2.canSubmitQuestion)
        let requests = await stream2.requests
        XCTAssertEqual(requests.count, 1)
        let cursor = URLComponents(url: try XCTUnwrap(requests[0].url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "after_seq" })?.value
        XCTAssertEqual(cursor, "4")

        await stream2.push(seq: 5, threadId: threadID, runId: runID,
                           eventJSON: #"{"type":"TEXT_MESSAGE_CONTENT","messageId":"m-live","delta":"，继续完成。"}"#)
        await stream2.push(seq: 6, threadId: threadID, runId: runID,
                           eventJSON: #"{"type":"TEXT_MESSAGE_END","messageId":"m-live"}"#)
        await stream2.push(seq: 7, threadId: threadID, runId: runID,
                           eventJSON: #"{"type":"RUN_FINISHED","threadId":"\#(threadID)","runId":"\#(runID)","outcome":{"type":"success"}}"#)
        try await waitFor { controller2.snapshot?.appliedSeq == 7 }
        XCTAssertEqual(controller2.currentTurnProjectedMessages.last?.content, "已经开始回答，继续完成。")
        XCTAssertEqual(controller2.submittedRun?.status, "completed")
        let postRequests = (await http.requests).filter { $0.httpMethod == "POST" }
        XCTAssertEqual(postRequests.count, 1, "Relaunch must not admit another business Run")
        await controller2.detach()
        let cleared = try await store2.loadActiveAsk(
            serverURL: scope.serverURL, accountId: scope.accountId, productCode: scope.productCode
        )
        XCTAssertNil(cleared, "Explicit new conversation must clear the recovery pointer")
        await stream2.finish()
    }

    @MainActor
    private func waitFor(
        timeout: TimeInterval = 3.0, file: StaticString = #filePath, line: UInt = #line,
        _ predicate: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for condition", file: file, line: line)
    }

    @MainActor
    private func waitForAsync(
        timeout: TimeInterval = 3.0, file: StaticString = #filePath, line: UInt = #line,
        _ predicate: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while ContinuousClock.now < deadline {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        let satisfied = await predicate()
        XCTAssertTrue(satisfied, "Timed out waiting for async condition", file: file, line: line)
    }
}
