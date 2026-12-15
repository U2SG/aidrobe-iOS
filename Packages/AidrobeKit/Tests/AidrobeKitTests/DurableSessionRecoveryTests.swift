import Foundation
import Testing
@testable import AidrobeKit

// MARK: - Test Transports

private actor MockDurableHTTPTransport: HTTPTransport {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, [String: String], Data)
    private var requestsLog: [URLRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestsLog.append(request)
        let (status, headers, data) = try await handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        return (data, response)
    }

    var requests: [URLRequest] { requestsLog }
}

private actor MaterialAdmissionGate {
    private var calls = 0
    func firstAttempt() -> Bool {
        calls += 1
        return calls == 1
    }
}

private actor MockDurableStreamingTransport: HTTPStreamingTransport {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (Int, [String: String], AsyncThrowingStream<Data, any Error>)
    private var requestsLog: [URLRequest] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse) {
        let index = requestsLog.count
        requestsLog.append(request)
        let (status, headers, stream) = try await handler(request, index)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        return (stream, response)
    }

    var requests: [URLRequest] { requestsLog }
    var connectionCount: Int { requestsLog.count }
}

private actor FocusRecorderTool: FrontendToolExecutor {
    let toolName = "ui.focus_garment_slot"
    private var executedCalls: [(callId: String, args: String)] = []
    private let outcome: FrontendToolExecutionOutcome

    init(outcome: FrontendToolExecutionOutcome = .acknowledged) {
        self.outcome = outcome
    }

    func execute(argumentsJSON: String, callId: String, runId: String) async -> FrontendToolExecutionOutcome {
        executedCalls.append((callId, argumentsJSON))
        return outcome
    }

    var calls: [(callId: String, args: String)] { executedCalls }
}

private func sseFrame(
    seq: Int64,
    threadId: String,
    runId: String,
    eventJSON: String,
    occurredAt: Int64 = 1_796_385_600_000
) -> Data {
    let text = "id: \(seq)\n"
        + "durable: {\"envelope_version\":1,\"thread_id\":\"\(threadId)\",\"run_id\":\"\(runId)\",\"occurred_at_unix_ms\":\(occurredAt),\"schema_digest\":\"\(DurableProtocol.pinnedSchemaDigest)\"}\n"
        + "data: \(eventJSON)\n\n"
    return Data(text.utf8)
}

private func durableSSEHeaders(generation: String) -> [String: String] {
    [
        "Content-Type": DurableProtocol.sseMediaType,
        "X-AGUI-Delivery-Profile": DurableProtocol.deliveryProfile,
        "X-AGUI-Schema-Digest": DurableProtocol.pinnedSchemaDigest,
        "X-Durable-Thread-Generation": generation,
    ]
}

private func makeAPIClient(
    transport: any HTTPTransport,
    tokens: TokenPair? = nil
) -> (APIClient, TokenStore) {
    let store = TokenStore(store: InMemorySecureStore())
    if let tokens { store.save(tokens) }
    let env = AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.aidrobe.test")!, devUserID: "dev-user")
    let client = APIClient(environment: env, tokens: store, transport: transport)
    return (client, store)
}

private func waitUntil(
    timeout: Duration = .seconds(3),
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(15))
    }
    Issue.record("Timed out waiting for condition")
}

// MARK: - Recovery & Lifecycle Matrix Tests

@Suite struct DurableSessionRecoveryTests {
    // D-26: Existing Thread opens with persisted cursor=8, sends 2 runs, opens exactly 1 subscription at after_seq=8.
    @Test func d26ExistingThreadReusesSingleSubscriptionAcrossMultiplePosts() async throws {
        let gen = "00000000-0000-4000-8000-000000000012"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-existing")
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(scope: scope, threadGeneration: gen, appliedSeq: 8))

        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/threads/t-existing/runs" {
                let body = """
                {"thread_id":"t-existing","run_id":"r","status":"accepted","accepted_seq_id":"9",
                 "events_url":"/platform/v1/threads/t-existing/events","snapshot_url":"/platform/v1/threads/t-existing/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }

        let streamControl = StreamBox()
        let streaming = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                Task { await streamControl.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let durableAPI = DurableAPIClient(api: api, streamingTransport: streaming)
        let session = DurableThreadSession(
            scope: scope,
            client: durableAPI,
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        try await session.open()
        try await waitUntil { await streaming.connectionCount == 1 }

        _ = try await session.sendAsk(question: "今天穿什么", runId: "r-1", idempotencyKey: "k-1", includeConversationPrecondition: false)
        _ = try await session.sendAsk(question: "换件外套", runId: "r-2", idempotencyKey: "k-2", includeConversationPrecondition: false)

        let streamRequests = await streaming.requests
        #expect(streamRequests.count == 1)
        let url = try #require(streamRequests[0].url)
        let afterSeq = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "after_seq" })?.value
        #expect(afterSeq == "8")
        #expect(streamRequests[0].value(forHTTPHeaderField: "X-Durable-Thread-Generation") == gen)

        let postRequests = (await http.requests).filter { $0.httpMethod == "POST" && $0.url?.path.hasSuffix("/runs") == true }
        #expect(postRequests.count == 2)

        await session.close()
        await streamControl.finish()
    }

    @Test(arguments: [false, true])
    func lostMaterialAdmissionRetriesExactOriginalDocumentParts(multi: Bool) async throws {
        let gen = "00000000-0000-4000-8000-000000000012"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test",
                                       accountId: "material-owner", threadId: "t-material")
        let storage = InMemoryDurableThreadStore()
        let oldPart: JSONValue = .object([
            "id": .string("old-user"), "role": .string("user"), "content": .array([
                .object(["type": .string("text"), "text": .string("Old question")]),
                .object(["type": .string("image"), "source": .object([
                    "type": .string("data"), "mimeType": .string("image/jpeg"), "value": .string("OLD_PRIVATE_BYTES")
                ])])
            ])
        ])
        try await storage.save(PersistedThreadRecord(
            scope: scope, threadGeneration: gen, appliedSeq: 0,
            projection: ThreadProjectionState(messagesProjection: [oldPart])
        ))
        let reference = try AskImageMaterial.prepare(from: referencePhotoFixture())
        let material = try AskTextMaterial(
            bytes: Data("[PDF page 2, OCR]\nDress code: formal.".utf8), mimeType: "text/plain",
            pdfTextSource: AskPDFTextSource(totalPages: 3, textPages: [], ocrPages: [2])
        )
        let word = try AskTextMaterial(bytes: Data("Indoor dinner".utf8), mimeType: "text/plain", docxTextSource: true)
        let documents = multi ? [material] : [material, word]
        let images = multi ? [reference, try AskImageMaterial.prepare(from: referencePhotoFixture(alternate: true))]
            : [reference]
        let gate = MaterialAdmissionGate()
        let http = MockDurableHTTPTransport { req in
            guard req.url?.path == "/platform/v1/threads/t-material/runs" else {
                return (404, [:], Data())
            }
            if await gate.firstAttempt() { throw URLError(.timedOut) }
            let response = """
            {"thread_id":"t-material","run_id":"material-run","status":"accepted","accepted_seq_id":"1",
             "events_url":"/platform/v1/threads/t-material/events","snapshot_url":"/platform/v1/threads/t-material/snapshot",
             "protocol_version":"1.0","delivery_profile":"durable/1"}
            """
            return (202, ["Content-Type": "application/json"], Data(response.utf8))
        }
        let streaming = MockDurableStreamingTransport { _, _ in
            (200, durableSSEHeaders(generation: gen), AsyncThrowingStream { _ in })
        }
        let (api, _) = makeAPIClient(transport: http)
        let client = DurableAPIClient(api: api, streamingTransport: streaming)
        let session = DurableThreadSession(scope: scope, client: client, storage: storage,
                                          configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1))
        do {
            _ = try await session.sendAsk(question: "Use this invitation.", runId: "material-run",
                                          idempotencyKey: "stable-material", textMaterials: documents,
                                          referenceImages: images,
                                          materialScope: AskMaterialScopeCommand(mode: .retain, expectedSource: nil))
            Issue.record("Expected transport timeout")
        } catch DurableError.network {
            // The exact body is saved before admission, including document bytes.
        }
        let saved = try #require(try await storage.load(scope: scope))
        let intent = try #require(saved.pendingRunIntent)
        let content = try #require(intent.requestBody["input"]?["messages"]?.arrayValue?.last?["content"]?.arrayValue)
        let expected: [JSONValue] = [.object(["type": .string("text"), "text": .string("Use this invitation.")])]
            + documents.map(\.contentPart) + images.map(\.contentPart)
        #expect(content == expected)
        #expect(intent.requestBody["input"]?["messages"]?.arrayValue?.first?["content"] == .string("Old question"))
        #expect(!String(decoding: try intent.requestBody.encodedData(), as: UTF8.self).contains("OLD_PRIVATE_BYTES"))
        #expect(intent.requestBody["input"]?["forwardedProps"]?["aidrobe_material_scope"] == .object([
            "version": .number(1), "mode": .string("retain"), "expected_source": .null
        ]))
        #expect(intent.runId == "material-run")
        #expect(intent.idempotencyKey == "stable-material")
        await session.close()

        let resumed = DurableThreadSession(scope: scope, client: client, storage: storage,
                                           configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1))
        let accepted = try await resumed.retryPendingRunIntent()
        #expect(accepted?.runId == "material-run")
        let posts = (await http.requests).filter { $0.httpMethod == "POST" }
        #expect(posts.count == 2)
        let firstBody = try #require(posts.first?.httpBody)
        let retryBody = try #require(posts.last?.httpBody)
        #expect(try JSONValue.parse(String(decoding: firstBody, as: UTF8.self))
                == JSONValue.parse(String(decoding: retryBody, as: UTF8.self)))
        #expect(posts.first?.value(forHTTPHeaderField: "Idempotency-Key") == "stable-material")
        #expect(posts.last?.value(forHTTPHeaderField: "Idempotency-Key") == "stable-material")
        #expect(try await storage.load(scope: scope)?.pendingRunIntent == nil)
        await resumed.close()
    }

    @Test func materialHistoryRevocationUsesExactSourceAndDoesNotPostAsk() async throws {
        let generation = "00000000-0000-4000-8000-000000000012"
        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/aidrobe/threads/materials/materials/history" {
                let body = #"{"sources":[{"input_run_id":"source","created_at":"2026-12-13T10:00:00+00:00","count":1,"image_count":0,"state":"historical","is_current":false}],"next_before_run_id":null}"#
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            if req.url?.path == "/platform/v1/aidrobe/threads/materials/materials/revoke" {
                let body = #"{"input_run_id":"source","revoked":true,"source_run_id":"replacement"}"#
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }
        let (api, _) = makeAPIClient(transport: http)
        let client = DurableAPIClient(api: api)
        let page = try await client.listAskMaterialHistory(threadId: "materials", beforeRunID: "a+b")
        #expect(page.sources.map(\.id) == ["source"])
        let receipt = try await client.revokeAskMaterial(
            threadId: "materials", inputRunID: "source", threadGeneration: generation
        )
        #expect(receipt.revoked && receipt.sourceRunID == "replacement")
        let requests = await http.requests
        #expect(requests.count == 2)
        #expect(requests[0].httpMethod == "GET")
        #expect(URLComponents(url: requests[0].url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first?.value == "a+b")
        #expect(requests[1].httpMethod == "POST")
        #expect(requests[1].value(forHTTPHeaderField: "X-Durable-Thread-Generation") == generation)
        let body = try #require(requests[1].httpBody)
        #expect(try JSONValue.parse(String(decoding: body, as: UTF8.self)) == .object(["input_run_id": .string("source")]))
        #expect(!requests.contains { $0.url?.path.hasSuffix("/runs") == true })
    }

    // D-27: New Thread allows concurrent POST run + GET after_seq=0 and catches up seq 1, 2.
    @Test func d27NewThreadCatchesUpEarlyEventsFromCursorZero() async throws {
        let gen = "00000000-0000-4000-8000-000000000099"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-new")
        let storage = InMemoryDurableThreadStore()

        let http = MockDurableHTTPTransport { req in
            switch req.url?.path {
            case "/platform/v1/threads":
                let body = """
                {"thread_id":"t-new","product_code":"aidrobe","latest_seq_id":"0","home_region":"local","status":"active","thread_generation":"\(gen)"}
                """
                return (201, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/threads/t-new/runs":
                let body = """
                {"thread_id":"t-new","run_id":"r1","status":"accepted","accepted_seq_id":"1",
                 "events_url":"/platform/v1/threads/t-new/events","snapshot_url":"/platform/v1/threads/t-new/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }

        let streamControl = StreamBox()
        let streaming = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                cont.yield(sseFrame(seq: 1, threadId: "t-new", runId: "r1", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-new","runId":"r1","protocolVersion":"1.0"}"#))
                cont.yield(sseFrame(seq: 2, threadId: "t-new", runId: "r1", eventJSON: #"{"type":"ACTIVITY_SNAPSHOT","activityType":"agent.progress","messageId":"p1","content":{"stage":"queued","progress":0}}"#))
                Task { await streamControl.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        _ = try await session.createThread()
        _ = try await session.sendAsk(question: "周末出门穿什么", runId: "r1", idempotencyKey: "k-new-1", includeConversationPrecondition: false)

        try await waitUntil { await session.currentSnapshot().appliedSeq == 2 }
        let snap = await session.currentSnapshot()
        #expect(snap.appliedSeq == 2)
        #expect(snap.projection.runs["r1"]?.activities.first?.stage == "queued")

        await session.close()
        await streamControl.finish()
    }

    @Test func initialLegacyConversationPreconditionUsesExecutionBodyWithoutIfMatch() async throws {
        let gen = "00000000-0000-4000-8000-000000000088"
        let scope = DurableThreadScope(
            serverURLString: "https://api.aidrobe.test", accountId: "acc-legacy", threadId: "t-legacy"
        )
        let storage = InMemoryDurableThreadStore()
        let http = MockDurableHTTPTransport { request in
            switch request.url?.path {
            case "/platform/v1/threads":
                let body = """
                {"thread_id":"t-legacy","product_code":"aidrobe","latest_seq_id":"0",
                 "home_region":"local","status":"active","thread_generation":"\(gen)"}
                """
                return (201, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/threads/t-legacy/runs":
                let body = """
                {"thread_id":"t-legacy","run_id":"legacy-followup","status":"accepted","accepted_seq_id":"1",
                 "events_url":"/platform/v1/threads/t-legacy/events","snapshot_url":"/platform/v1/threads/t-legacy/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let streamControl = StreamBox()
        let streaming = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                Task { await streamControl.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }
        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        let conversationID = "00000000-0000-4000-8000-000000000099"
        let precondition = try DomainPrecondition(aggregateId: conversationID, expectedRevision: 3)

        _ = try await session.createThread()
        _ = try await session.sendAsk(
            question: "沿用刚才保存的设计继续调整。",
            runId: "legacy-followup",
            idempotencyKey: "legacy-followup-key",
            initialConversationPrecondition: precondition
        )

        let post = try #require((await http.requests).first {
            $0.httpMethod == "POST" && $0.url?.path == "/platform/v1/threads/t-legacy/runs"
        })
        #expect(post.value(forHTTPHeaderField: "If-Match") == nil)
        let data = try #require(post.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let execution = try #require(body["execution"] as? [String: Any])
        let conditions = try #require(execution["domain_preconditions"] as? [[String: Any]])
        #expect(conditions.count == 1)
        #expect(conditions[0]["aggregate_type"] as? String == "ask_conversation")
        #expect(conditions[0]["aggregate_id"] as? String == conversationID)
        #expect(conditions[0]["expected_revision"] as? Int == 3)

        await session.close()
        await streamControl.finish()
    }

    // 410 cursor_expired + thread_generation change -> installs snapshot, discards old pending intent & receipts, resubscribes from through_seq_id.
    @Test func handles410SnapshotResyncAndDiscardsOldGenerationState() async throws {
        let oldGen = "00000000-0000-4000-8000-000000000011"
        let newGen = "00000000-0000-4000-8000-000000000012"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-410")
        let storage = InMemoryDurableThreadStore()
        let oldReceipt = FrontendToolReceiptRecord(
            threadGeneration: oldGen,
            previousRunId: "old-run",
            toolCallId: "old-call",
            toolCallName: "ui.focus_garment_slot",
            argumentsJSON: "{}",
            content: #"{"acknowledged":true}"#
        )
        let oldIntent = PendingRunIntent(
            threadGeneration: oldGen,
            idempotencyKey: "old-key",
            runId: "old-pending",
            requestBody: .object([:]),
            ifMatch: nil
        )
        try await storage.save(PersistedThreadRecord(
            scope: scope,
            threadGeneration: oldGen,
            appliedSeq: 5,
            handledToolCalls: [oldReceipt.dedupeKey: oldReceipt],
            pendingRunIntent: oldIntent
        ))

        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/threads/t-410/snapshot" {
                let body = """
                {
                  "thread_id":"t-410",
                  "thread_generation":"\(newGen)",
                  "through_seq_id":"10",
                  "state_projection":{"com.example.durable":{"projection_version":1},"aidrobe":{"item_ids":[]}},
                  "messages_projection":[{"id":"m1","role":"assistant","content":"已重建"}],
                  "runtime_projection":{"runs":{}}
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }

        let streamControl = StreamBox()
        let streaming = MockDurableStreamingTransport { req, attempt in
            if attempt == 0 {
                let err = #"{"code":"cursor_expired","message":"Install snapshot","data":{"snapshot_url":"/platform/v1/threads/t-410/snapshot"}}"#
                let errStream = AsyncThrowingStream<Data, any Error> { c in
                    c.yield(Data(err.utf8))
                    c.finish()
                }
                return (410, ["Content-Type": "application/json"], errStream)
            }
            let liveStream = AsyncThrowingStream<Data, any Error> { c in
                Task { await streamControl.set(c) }
            }
            return (200, durableSSEHeaders(generation: newGen), liveStream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, baseReconnectDelay: .milliseconds(10), maxReconnectAttempts: 3)
        )

        try await session.open()
        try await waitUntil {
            let s = await session.currentSnapshot()
            return s.threadGeneration == newGen && s.connectionState == .live
        }

        let snap = await session.currentSnapshot()
        #expect(snap.appliedSeq == 10)
        #expect(snap.threadGeneration == newGen)
        #expect(snap.hasPendingRunIntent == false)
        #expect(snap.projection.messages.first?.content == "已重建")

        let persisted = try #require(await storage.load(scope: scope))
        #expect(persisted.handledToolCalls.isEmpty)
        #expect(persisted.pendingRunIntent == nil)

        // Second subscription must use new through_seq_id=10 and new generation header.
        let reqs = await streaming.requests
        #expect(reqs.count == 2)
        let secondURL = try #require(reqs[1].url)
        #expect(URLComponents(url: secondURL, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "after_seq" })?.value == "10")
        #expect(reqs[1].value(forHTTPHeaderField: "X-Durable-Thread-Generation") == newGen)

        await session.close()
        await streamControl.finish()
    }

    // Legacy storage with appliedSeq > 0 but missing thread_generation must install snapshot before subscribing.
    @Test func legacyStorageWithoutGenerationInstallsSnapshotFirst() async throws {
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-legacy")
        let storage = InMemoryDurableThreadStore()
        // Seed legacy record with applied_seq=4 and no thread_generation.
        let legacyJSON = """
        {
          "storage_version": 1,
          "scope": {"serverURL":"https://api.aidrobe.test","accountId":"acc-1","productCode":"aidrobe","threadId":"t-legacy"},
          "applied_seq": "4"
        }
        """
        await storage.seedRawJSON(Data(legacyJSON.utf8), for: scope)

        let serverGen = "00000000-0000-4000-8000-000000000077"
        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/threads/t-legacy/snapshot" {
                let body = """
                {
                  "thread_id":"t-legacy",
                  "thread_generation":"\(serverGen)",
                  "through_seq_id":"7",
                  "state_projection":{"com.example.durable":{"projection_version":1},"aidrobe":{"item_ids":[]}},
                  "messages_projection":[],
                  "runtime_projection":{"runs":{}}
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }

        let streamControl = StreamBox()
        let streaming = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { c in Task { await streamControl.set(c) } }
            return (200, durableSSEHeaders(generation: serverGen), stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        try await session.open()
        try await waitUntil { await streaming.connectionCount == 1 }

        let snap = await session.currentSnapshot()
        #expect(snap.threadGeneration == serverGen)
        #expect(snap.appliedSeq == 7)
        let streamReq = try #require(await streaming.requests.first)
        #expect(URLComponents(url: streamReq.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "after_seq" })?.value == "7")

        await session.close()
        await streamControl.finish()
    }

    // Repeated EOF truncation at the same seq triggers read-only replay -> 503 ledger_unavailable preserves cursor/projection without re-POSTing.
    @Test func repeatedTruncationDiagnoses503LedgerUnavailableWithoutDuplicateWrites() async throws {
        let gen = "00000000-0000-4000-8000-000000000012"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-503")
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(scope: scope, threadGeneration: gen, appliedSeq: 3))

        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/threads/t-503/replay" {
                let body = #"{"code":"ledger_unavailable","message":"Event integrity check failed","data":{}}"#
                return (503, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }

        let streaming = MockDurableStreamingTransport { _, _ in
            // Immediate EOF after 200 header (simulating post-header integrity truncation).
            let eofStream = AsyncThrowingStream<Data, any Error> { c in c.finish() }
            return (200, durableSSEHeaders(generation: gen), eofStream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, baseReconnectDelay: .milliseconds(10), maxReconnectDelay: .milliseconds(20), maxReconnectAttempts: 3)
        )

        // Observe published transitions rather than polling: unavailable can
        // legitimately be followed by reconnecting before the next poll.
        let updates = await session.updates()
        try await session.open()
        let observed = try await withThrowingTaskGroup(of: DurableSessionSnapshot?.self) { group in
            group.addTask {
                for await snapshot in updates {
                    if case let .unavailable(code, _) = snapshot.connectionState, code == "ledger_unavailable" {
                        return snapshot
                    }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        let snap = try #require(observed)
        #expect(snap.appliedSeq == 3)
        let requests = await http.requests
        #expect(requests.contains { $0.url?.path == "/platform/v1/threads/t-503/replay" })
        let runPosts = requests.filter { $0.url?.path.hasSuffix("/runs") == true }
        #expect(runPosts.isEmpty)
        await session.close()
    }

    // Frontend tool intersection + execution ONLY after RUN_FINISHED(success.pendingToolCallIds) + dedupe + receipt run submission.
    @Test func frontendToolExecutesOnceAfterSuccessAndSubmitsReceiptRun() async throws {
        let gen = "00000000-0000-4000-8000-000000000055"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-tool")
        let storage = InMemoryDurableThreadStore()
        let focusTool = FocusRecorderTool(outcome: .acknowledged)
        let registry = FrontendToolRegistry(executors: [focusTool])

        let streamControl = StreamBox()
        let http = MockDurableHTTPTransport { req in
            switch req.url?.path {
            case "/platform/v1/tools":
                let catalog = try DurableFixtures.data("durable-profile/frontend-tools.json")
                let wrapped = Data("{\"tools\":".utf8) + catalog + Data("}".utf8)
                return (200, ["Content-Type": "application/json"], wrapped)
            case "/platform/v1/threads/t-tool/runs":
                let body = """
                {"thread_id":"t-tool","run_id":"receipt-run","status":"accepted","accepted_seq_id":"6",
                 "events_url":"/platform/v1/threads/t-tool/events","snapshot_url":"/platform/v1/threads/t-tool/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }

        let streaming = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                Task { await streamControl.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            toolRegistry: registry,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        let enabled = try await session.refreshToolCatalog()
        #expect(enabled.map(\.name) == ["ui.focus_garment_slot"])

        try await session.open()
        try await waitUntil { await session.currentSnapshot().connectionState == .live }

        // Deliver TOOL_CALL_START / ARGS / END first -> must NOT execute before RUN_FINISHED!
        await streamControl.yield(sseFrame(seq: 1, threadId: "t-tool", runId: "issued", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-tool","runId":"issued","protocolVersion":"1.0"}"#))
        await streamControl.yield(sseFrame(seq: 2, threadId: "t-tool", runId: "issued", eventJSON: #"{"type":"TOOL_CALL_START","toolCallId":"call-1","toolCallName":"ui.focus_garment_slot"}"#))
        await streamControl.yield(sseFrame(seq: 3, threadId: "t-tool", runId: "issued", eventJSON: #"{"type":"TOOL_CALL_ARGS","toolCallId":"call-1","delta":"{\"item_id\":\"018e64d2-5760-71e8-912b-000000000001\"}"}"#))
        await streamControl.yield(sseFrame(seq: 4, threadId: "t-tool", runId: "issued", eventJSON: #"{"type":"TOOL_CALL_END","toolCallId":"call-1"}"#))

        try await waitUntil { await session.currentSnapshot().appliedSeq == 4 }
        #expect(await focusTool.calls.isEmpty)

        // Now deliver RUN_FINISHED confirming pendingToolCallIds -> executes once & auto-submits receipt Run.
        await streamControl.yield(sseFrame(seq: 5, threadId: "t-tool", runId: "issued", eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-tool","runId":"issued","outcome":{"type":"success","pendingToolCallIds":["call-1"]}}"#))

        try await waitUntil {
            let posts = await http.requests.filter { $0.url?.path == "/platform/v1/threads/t-tool/runs" }
            return !posts.isEmpty
        }

        let executed = await focusTool.calls
        #expect(executed.count == 1)
        #expect(executed[0].callId == "call-1")

        // Verify posted receipt Run contains trailing tool message with acknowledged=true.
        let runPost = try #require(await http.requests.first { $0.url?.path == "/platform/v1/threads/t-tool/runs" })
        let postedJSON = try JSONValue.parse(try #require(runPost.httpBody))
        let lastMessage = try #require(postedJSON["input"]?["messages"]?.arrayValue?.last)
        #expect(lastMessage["role"]?.stringValue == "tool")
        #expect(lastMessage["toolCallId"]?.stringValue == "call-1")
        #expect(lastMessage["content"]?.stringValue == #"{"acknowledged":true}"#)

        // Trigger again manually -> must NOT re-execute (deduped by generation + callId).
        await session.triggerPendingFrontendToolsIfNeeded()
        #expect(await focusTool.calls.count == 1)

        // Deliver server receipt confirmation -> clears pendingToolCallIds on issued run.
        await streamControl.yield(sseFrame(seq: 6, threadId: "t-tool", runId: "receipt-run", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-tool","runId":"receipt-run","protocolVersion":"1.0"}"#))
        await streamControl.yield(sseFrame(seq: 7, threadId: "t-tool", runId: "receipt-run", eventJSON: #"{"type":"CUSTOM","name":"durable.frontend_tool.resolved","value":{"receipts":[{"previous_run_id":"issued","tool_call_id":"call-1"}]}}"#))
        try await waitUntil { await session.currentSnapshot().appliedSeq == 7 }
        #expect(await session.currentSnapshot().projection.confirmedPendingFrontendToolCalls.isEmpty)

        await session.close()
        await streamControl.finish()
    }

    // Background persistence does NOT cancel server run; explicit cancel sends POST /cancel;
    // 412 precondition_mismatch refreshes snapshot; sign-out/account switch isolates storage.
    @Test func backgroundPersistsWithoutCancellingAndAccountSwitchIsolatesStorage() async throws {
        let gen = "00000000-0000-4000-8000-000000000088"
        let scopeA = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "account-A", threadId: "same-thread")
        let scopeB = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "account-B", threadId: "same-thread")
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(scope: scopeA, threadGeneration: gen, appliedSeq: 12))
        try await storage.save(PersistedThreadRecord(scope: scopeB, threadGeneration: gen, appliedSeq: 3))

        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/runs/r-active/cancel" {
                let body = """
                {"thread_id":"same-thread","run_id":"r-active","status":"cancel_requested","outcome_code":null,"start_seq_id":"13","end_seq_id":null}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }
        let streaming = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { _ in }
            return (200, durableSSEHeaders(generation: gen), stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let sessionA = DurableThreadSession(
            scope: scopeA,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        try await sessionA.open()
        try await waitUntil { await sessionA.currentSnapshot().connectionState == .live }

        // Backgrounding must NOT POST /cancel.
        await sessionA.enterBackground()
        #expect(await sessionA.currentSnapshot().connectionState == .backgrounded)
        #expect((await http.requests).isEmpty)

        // Explicit cancel DOES POST /platform/v1/runs/{run_id}/cancel with thread generation header.
        let cancelled = try await sessionA.cancelRun(runId: "r-active")
        #expect(cancelled.status == "cancel_requested")
        let cancelReq = try #require(await http.requests.first)
        #expect(cancelReq.value(forHTTPHeaderField: "X-Durable-Thread-Generation") == gen)

        // Clearing account-A leaves account-B untouched.
        try await storage.clear(accountId: "account-A")
        #expect(try await storage.load(scope: scopeA) == nil)
        #expect(try await storage.load(scope: scopeB)?.appliedSeq == 3)
    }

    // Observe run omits tools, resume, preconditions and uses empty messages.
    @Test func observeRunSendsEmptyMessagesWithoutToolsOrPreconditions() async throws {
        let gen = "00000000-0000-4000-8000-000000000012"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-obs")
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(scope: scope, threadGeneration: gen, appliedSeq: 0))

        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/threads/t-obs/runs" {
                let body = """
                {"thread_id":"t-obs","run_id":"obs-1","status":"accepted","accepted_seq_id":"1",
                 "events_url":"/platform/v1/threads/t-obs/events","snapshot_url":"/platform/v1/threads/t-obs/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }
        let streaming = MockDurableStreamingTransport { _, _ in
            return (200, durableSSEHeaders(generation: gen), AsyncThrowingStream { _ in })
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )
        _ = try await session.observeResource(
            kind: .import,
            resourceId: "00000000-0000-4000-8000-000000000001",
            runId: "obs-1",
            idempotencyKey: "watch-1"
        )

        let post = try #require(await http.requests.first)
        #expect(post.value(forHTTPHeaderField: "If-Match") == nil)
        let body = try JSONValue.parse(try #require(post.httpBody))
        #expect(body["input"]?["messages"] == .array([]))
        #expect(body["input"]?["tools"] == nil)
        #expect(body["input"]?["resume"] == nil)
        #expect(body["execution"]?["domain_preconditions"] == nil)
        #expect(body["execution"]?["observe"]?["kind"]?.stringValue == "import")
        await session.close()
    }

    // 412 precondition_mismatch refreshes current snapshot and surfaces error without automatic overwrite.
    @Test func handles412PreconditionMismatchByRefreshingSnapshot() async throws {
        let gen = "00000000-0000-4000-8000-000000000012"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-412")
        let storage = InMemoryDurableThreadStore()
        let initialState = AidrobeStateProjection(
            domainCommit: DomainCommitProjection(
                id: "commit-old",
                status: .confirmed,
                domainRevisions: [DomainRevision(aggregateType: "ask_conversation", aggregateId: "conv-1", revision: 11)]
            ),
            aidrobe: AidrobeDomainProjection(itemIds: [])
        )
        try await storage.save(PersistedThreadRecord(
            scope: scope,
            threadGeneration: gen,
            appliedSeq: 4,
            projection: ThreadProjectionState(stateProjection: initialState.toJSON())
        ))

        let http = MockDurableHTTPTransport { req in
            switch req.url?.path {
            case "/platform/v1/threads/t-412/runs":
                #expect(req.value(forHTTPHeaderField: "If-Match") == "\"11\"")
                let body = #"{"code":"precondition_mismatch","message":"If-Match requires the bound conversation at this revision","data":{}}"#
                return (412, ["Content-Type": "application/json"], Data(body.utf8))
            case "/platform/v1/threads/t-412/snapshot":
                let body = """
                {
                  "thread_id":"t-412",
                  "thread_generation":"\(gen)",
                  "through_seq_id":"9",
                  "state_projection":{
                    "com.example.durable":{
                      "projection_version":1,
                      "domain_commit":{
                        "id":"commit-new",
                        "status":"confirmed",
                        "domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"conv-1","revision":12}]
                      }
                    },
                    "aidrobe":{"item_ids":[]}
                  },
                  "messages_projection":[],
                  "runtime_projection":{"runs":{}}
                }
                """
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            default:
                return (404, [:], Data())
            }
        }
        let streaming = MockDurableStreamingTransport { _, _ in
            return (200, durableSSEHeaders(generation: gen), AsyncThrowingStream { _ in })
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        let unrelated = try DomainPrecondition(aggregateId: "conv-unrelated", expectedRevision: 11)
        do {
            _ = try await session.sendAsk(
                question: "不要发送到其他搭配。",
                runId: "wrong-conversation",
                initialConversationPrecondition: unrelated
            )
            Issue.record("Expected selected conversation mismatch")
        } catch DurableError.invalidRequest(_) {
            #expect((await http.requests).filter { $0.url?.path == "/platform/v1/threads/t-412/runs" }.isEmpty)
        }

        let olderSameConversation = try DomainPrecondition(aggregateId: "conv-1", expectedRevision: 10)
        do {
            _ = try await session.sendAsk(
                question: "沿用已保存的搭配。",
                runId: "edit-11",
                idempotencyKey: "k-412",
                initialConversationPrecondition: olderSameConversation
            )
            Issue.record("Expected 412 preconditionMismatch")
        } catch let DurableError.preconditionMismatch(failure) {
            #expect(failure.code == "precondition_mismatch")
        }

        let snap = await session.currentSnapshot()
        #expect(snap.appliedSeq == 9)
        #expect(snap.projection.domainCommit?.askConversationRevision?.revision == 12)
        await session.close()
    }

    // 401 on stream subscription triggers APIClient single-flight token refresh and reconnects with rotated Bearer token.
    @Test func stream401RefreshesTokenOnceAndSubscribesWithNewBearer() async throws {
        let gen = "00000000-0000-4000-8000-000000000044"

        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/v1/auth/refresh" {
                let body = #"{"code":0,"message":"ok","data":{"user_id":"u","access_token":"A2","refresh_token":"R2","token_type":"bearer","expires_in":3600}}"#
                return (200, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }

        let durableBin = try DurableFixtures.data("fixtures/wire/durable.bin")
        let streaming = MockDurableStreamingTransport { req, _ in
            if req.value(forHTTPHeaderField: "Authorization") != "Bearer A2" {
                let err = AsyncThrowingStream<Data, any Error> { c in
                    c.yield(Data(#"{"code":"authentication_failed","message":"Token expired","data":{}}"#.utf8))
                    c.finish()
                }
                return (401, ["Content-Type": "application/json"], err)
            }
            let headers = [
                "Content-Type": DurableProtocol.durableProtoMediaType,
                "X-AGUI-Delivery-Profile": DurableProtocol.deliveryProfile,
                "X-AGUI-Schema-Digest": DurableProtocol.pinnedSchemaDigest,
                "X-Durable-Thread-Generation": gen,
            ]
            let protoStream = AsyncThrowingStream<Data, any Error> { c in
                c.yield(durableBin)
            }
            return (200, headers, protoStream)
        }

        let (api, tokenStore) = makeAPIClient(
            transport: http,
            tokens: TokenPair(accessToken: "A1", refreshToken: "R1")
        )
        let durableAPI = DurableAPIClient(api: api, streamingTransport: streaming)
        let sub = try await durableAPI.subscribeThread(threadId: "t1", afterSeq: 0, preference: .preferProtobuf)
        #expect(sub.binding == .protobuf)
        #expect(tokenStore.tokens == TokenPair(accessToken: "A2", refreshToken: "R2"))

        var iterator = sub.frames.makeAsyncIterator()
        let first = try #require(try await iterator.next())
        #expect(first.seqId == 9_007_199_254_740_993)
        #expect(first.threadId == "t1")
        #expect(first.runId == "r1")
        #expect((await http.requests).filter { $0.url?.path == "/v1/auth/refresh" }.count == 1)
    }

    // Interrupt validation: expired interrupts reject .resolved, require full bundle coverage, and accept .cancelled.
    @Test func interruptResumeValidatesCoverageAndExpiration() async throws {
        let gen = "00000000-0000-4000-8000-000000000012"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-int")
        let storage = InMemoryDurableThreadStore()

        // Pre-populate an interrupted run with one active and one expired interrupt.
        var proj = ThreadProjectionState.empty
        proj = try ThreadReducer.apply(
            event: .object(["type": .string("RUN_STARTED"), "threadId": .string("t-int"), "runId": .string("orig")]),
            runId: "orig",
            seqId: 1,
            to: proj
        )
        proj = try ThreadReducer.apply(
            event: .object([
                "type": .string("RUN_FINISHED"),
                "threadId": .string("t-int"),
                "runId": .string("orig"),
                "outcome": .object([
                    "type": .string("interrupt"),
                    "interrupts": .array([
                        .object(["id": .string("i-expired"), "reason": .string("revision_conflict"), "expiresAt": .string("2000-01-01T00:00:00Z")]),
                        .object(["id": .string("i-active"), "reason": .string("revision_conflict"), "expiresAt": .string("2099-01-01T00:00:00Z")]),
                    ]),
                ]),
            ]),
            runId: "orig",
            seqId: 2,
            to: proj
        )
        try await storage.save(PersistedThreadRecord(scope: scope, threadGeneration: gen, appliedSeq: 2, projection: proj))

        let http = MockDurableHTTPTransport { req in
            if req.url?.path == "/platform/v1/threads/t-int/runs" {
                let body = """
                {"thread_id":"t-int","run_id":"resumed-1","status":"accepted","accepted_seq_id":"3",
                 "events_url":"/platform/v1/threads/t-int/events","snapshot_url":"/platform/v1/threads/t-int/snapshot",
                 "protocol_version":"1.0","delivery_profile":"durable/1"}
                """
                return (202, ["Content-Type": "application/json"], Data(body.utf8))
            }
            return (404, [:], Data())
        }
        let streaming = MockDurableStreamingTransport { _, _ in
            return (200, durableSSEHeaders(generation: gen), AsyncThrowingStream { _ in })
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        // Partial coverage rejected locally.
        await #expect(throws: DurableError.self) {
            _ = try await session.resumeInterrupts(
                resolutions: [InterruptResolutionInput(interruptId: "i-active", status: .resolved, payload: .object(["decision": .string("keep_current")]))],
                newRunId: "resumed-bad-1"
            )
        }
        // Resolving an expired interrupt rejected locally.
        await #expect(throws: DurableError.self) {
            _ = try await session.resumeInterrupts(
                resolutions: [
                    InterruptResolutionInput(interruptId: "i-expired", status: .resolved, payload: .object(["decision": .string("keep_current")])),
                    InterruptResolutionInput(interruptId: "i-active", status: .resolved, payload: .object(["decision": .string("keep_current")])),
                ],
                newRunId: "resumed-bad-2"
            )
        }
        // Cancelling expired + resolving active succeeds.
        let accepted = try await session.resumeInterrupts(
            resolutions: [
                InterruptResolutionInput(interruptId: "i-expired", status: .cancelled),
                InterruptResolutionInput(interruptId: "i-active", status: .resolved, payload: .object(["decision": .string("retry_current")])),
            ],
            newRunId: "resumed-1",
            idempotencyKey: "resume-key-1"
        )
        #expect(accepted.runId == "resumed-1")
        await session.close()
    }

    // Standard /agui/v1/agent Protobuf + SSE stream decoding & TEXT_MESSAGE_CHUNK expansion.
    @Test func standardAgentStreamDecodesProtobufAndExpandsChunks() async throws {
        let stdBin = try DurableFixtures.data("fixtures/wire/standard.bin")
        let streaming = MockDurableStreamingTransport { req, _ in
            #expect(req.url?.path == "/agui/v1/agent")
            let stream = AsyncThrowingStream<Data, any Error> { c in
                c.yield(stdBin)
                c.finish()
            }
            return (200, ["Content-Type": DurableProtocol.standardProtoMediaType], stream)
        }
        let http = MockDurableHTTPTransport { _ in (404, [:], Data()) }
        let (api, _) = makeAPIClient(transport: http)
        let durableAPI = DurableAPIClient(api: api, streamingTransport: streaming)

        let input: JSONValue = .object([
            "threadId": .string("t1"),
            "runId": .string("r1"),
            "protocolVersion": .string("1.0"),
            "messages": .array([.object(["id": .string("m1"), "role": .string("user"), "content": .string("hello")])]),
        ])
        let stream = try await durableAPI.runStandardAgent(input: input, preference: .preferProtobuf)
        #expect(stream.binding == .protobuf)
        var collected: [JSONValue] = []
        for try await event in stream.events {
            collected.append(event)
        }
        #expect(collected.count == 1)
        #expect(collected[0]["type"]?.stringValue == "RUN_STARTED")

        // Verify TEXT_MESSAGE_CHUNK expansion in ThreadReducer.
        var state = ThreadProjectionState.empty
        state = try ThreadReducer.apply(event: collected[0], runId: "r1", to: state)
        state = try ThreadReducer.apply(
            event: .object(["type": .string("TEXT_MESSAGE_CHUNK"), "messageId": .string("c1"), "delta": .string("衣橱")]),
            runId: "r1",
            to: state
        )
        state = try ThreadReducer.apply(
            event: .object(["type": .string("TEXT_MESSAGE_CHUNK"), "delta": .string(" 🧥")]),
            runId: "r1",
            to: state
        )
        #expect(state.messages.first?.content == "衣橱 🧥")
    }

    // Track B disconnect after confirmed snapshot + partial text, reconnect catches up RUN_ERROR without repeating business POST.
    @Test func trackBReconnectAfterDisconnectPreservesConfirmedCommitPrefixAndAvoidsDuplicatePost() async throws {
        let gen = "00000000-0000-4000-8000-000000000033"
        let itemID = "018e64d2-5760-71e8-912b-000000000001"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-1", threadId: "t-trackb")
        let storage = InMemoryDurableThreadStore()

        let http = MockDurableHTTPTransport { _ in (404, [:], Data()) }
        let streamControl = StreamBox()
        let streaming = MockDurableStreamingTransport { _, attempt in
            if attempt == 0 {
                // First stream delivers RUN_STARTED, confirmed STATE_SNAPSHOT, TEXT_MESSAGE_START, TEXT_MESSAGE_CONTENT, then drops (EOF).
                let stream = AsyncThrowingStream<Data, any Error> { c in
                    c.yield(sseFrame(seq: 1, threadId: "t-trackb", runId: "r-tb", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-trackb","runId":"r-tb","protocolVersion":"1.0"}"#))
                    c.yield(sseFrame(seq: 2, threadId: "t-trackb", runId: "r-tb", eventJSON: """
                    {"type":"STATE_SNAPSHOT","snapshot":{"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-tb","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"conv-tb","revision":1}]}},"aidrobe":{"item_ids":["\(itemID)"]}}}
                    """))
                    c.yield(sseFrame(seq: 3, threadId: "t-trackb", runId: "r-tb", eventJSON: #"{"type":"TEXT_MESSAGE_START","messageId":"m-tb","role":"assistant"}"#))
                    c.yield(sseFrame(seq: 4, threadId: "t-trackb", runId: "r-tb", eventJSON: #"{"type":"TEXT_MESSAGE_CONTENT","messageId":"m-tb","delta":"已保存：先穿白衬衫"}"#))
                    c.finish()
                }
                return (200, durableSSEHeaders(generation: gen), stream)
            }
            // Reconnect resumes from after_seq=4 and delivers RUN_ERROR(narrative_provider_error).
            let stream = AsyncThrowingStream<Data, any Error> { c in
                c.yield(sseFrame(seq: 5, threadId: "t-trackb", runId: "r-tb", eventJSON: #"{"type":"RUN_ERROR","code":"narrative_provider_error","message":"Stream interrupted"}"#))
                Task { await streamControl.set(c) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, baseReconnectDelay: .milliseconds(10), maxReconnectAttempts: 3)
        )

        try await session.open()
        try await waitUntil { await session.currentSnapshot().appliedSeq == 5 }

        let snap = await session.currentSnapshot()
        #expect(snap.appliedSeq == 5)
        #expect(snap.projection.domainCommit?.status == .confirmed)
        #expect(snap.projection.recommendedItemIds == [itemID])
        #expect(snap.projection.messages.first?.content == "已保存：先穿白衬衫")
        #expect(snap.projection.runs["r-tb"]?.status == "failed")
        #expect(snap.projection.runs["r-tb"]?.errorCode == "narrative_provider_error")
        #expect(try snap.projection.value(at: "/runtime_projection/runs/r-tb/openMessages") == .array([]))
        #expect(await http.requests.isEmpty)

        // Second stream request must resume from after_seq=4 (not re-fetch from 0).
        let streamReqs = await streaming.requests
        #expect(streamReqs.count == 2)
        let afterSeq2 = URLComponents(url: try #require(streamReqs[1].url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "after_seq" })?.value
        #expect(afterSeq2 == "4")

        await session.close()
        await streamControl.finish()
    }

    // Simulated process recreation: session A applies events to persisted file storage and closes;
    // a brand-new DurableThreadSession on the same storage restores projection & generation and subscribes at last applied after_seq.
    @Test func processRecreationRestoresProjectionGenerationAndResumesFromLastAppliedSeq() async throws {
        let gen = "00000000-0000-4000-8000-000000000071"
        let itemID = "018e64d2-5760-71e8-912b-000000000009"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-relaunch", threadId: "t-relaunch")

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "aidrobe-relaunch-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let http = MockDurableHTTPTransport { _ in (404, [:], Data()) }
        let (api, _) = makeAPIClient(transport: http)

        // Process incarnation A: apply seq 1..4 via live subscription and persist to disk.
        let storageA = DurableThreadFileStore(directory: tempDir)
        let streamBoxA = StreamBox()
        let streamingA = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                Task { await streamBoxA.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }
        let sessionA = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streamingA),
            storage: storageA,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        try await sessionA.open()
        try await waitUntil { await sessionA.currentSnapshot().connectionState == .live }

        await streamBoxA.yield(sseFrame(seq: 1, threadId: "t-relaunch", runId: "r-relaunch", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-relaunch","runId":"r-relaunch","protocolVersion":"1.0"}"#))
        await streamBoxA.yield(sseFrame(seq: 2, threadId: "t-relaunch", runId: "r-relaunch", eventJSON: """
        {"type":"STATE_SNAPSHOT","snapshot":{"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-rel","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"conv-rel","revision":3}]}},"aidrobe":{"item_ids":["\(itemID)"]}}}
        """))
        await streamBoxA.yield(sseFrame(seq: 3, threadId: "t-relaunch", runId: "r-relaunch", eventJSON: #"{"type":"TEXT_MESSAGE_START","messageId":"m-rel","role":"assistant"}"#))
        await streamBoxA.yield(sseFrame(seq: 4, threadId: "t-relaunch", runId: "r-relaunch", eventJSON: #"{"type":"TEXT_MESSAGE_CONTENT","messageId":"m-rel","delta":"已保存的搭配"}"#))

        try await waitUntil { await sessionA.currentSnapshot().appliedSeq == 4 }
        let snapshotA = await sessionA.currentSnapshot()
        await sessionA.close()
        await streamBoxA.finish()

        // Process incarnation B: fresh DurableThreadFileStore & DurableThreadSession pointing to the same persisted directory.
        let storageB = DurableThreadFileStore(directory: tempDir)
        let streamBoxB = StreamBox()
        let streamingB = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                Task { await streamBoxB.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }
        let sessionB = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streamingB),
            storage: storageB,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        try await sessionB.open()
        try await waitUntil {
            let count = await streamingB.connectionCount
            let state = await sessionB.currentSnapshot().connectionState
            return count == 1 && state == .live
        }

        let restoredB = await sessionB.currentSnapshot()
        #expect(restoredB.appliedSeq == 4)
        #expect(restoredB.threadGeneration == gen)
        #expect(restoredB.projection == snapshotA.projection)
        #expect(restoredB.projection.domainCommit?.status == .confirmed)
        #expect(restoredB.projection.recommendedItemIds == [itemID])
        #expect(restoredB.projection.messages.first?.content == "已保存的搭配")

        let reqB = try #require(await streamingB.requests.first)
        let afterSeqB = URLComponents(url: try #require(reqB.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "after_seq" })?.value
        #expect(afterSeqB == "4")
        #expect(reqB.value(forHTTPHeaderField: "X-Durable-Thread-Generation") == gen)

        // Continue catching up from seq 5..7 on the recreated session.
        await streamBoxB.yield(sseFrame(seq: 5, threadId: "t-relaunch", runId: "r-relaunch", eventJSON: #"{"type":"TEXT_MESSAGE_CONTENT","messageId":"m-rel","delta":"，可直接穿。"}"#))
        await streamBoxB.yield(sseFrame(seq: 6, threadId: "t-relaunch", runId: "r-relaunch", eventJSON: #"{"type":"TEXT_MESSAGE_END","messageId":"m-rel"}"#))
        await streamBoxB.yield(sseFrame(seq: 7, threadId: "t-relaunch", runId: "r-relaunch", eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-relaunch","runId":"r-relaunch","outcome":{"type":"success"}}"#))

        try await waitUntil { await sessionB.currentSnapshot().appliedSeq == 7 }
        let finalB = await sessionB.currentSnapshot()
        #expect(finalB.projection.messages.first?.content == "已保存的搭配，可直接穿。")
        #expect(finalB.projection.runs["r-relaunch"]?.status == "completed")
        #expect(await http.requests.isEmpty)

        await sessionB.close()
        await streamBoxB.finish()
    }

    // Background suspends without POST /cancel; foreground resumes exactly one subscription at last applied cursor;
    // repeated/concurrent foreground calls do not create duplicate subscriptions.
    @Test func backgroundThenForegroundResumesSingleSubscriptionWithoutCancelOrDuplicates() async throws {
        let gen = "00000000-0000-4000-8000-000000000072"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-bg", threadId: "t-bg-fg")
        let storage = InMemoryDurableThreadStore()

        let http = MockDurableHTTPTransport { _ in (404, [:], Data()) }
        let streamBox0 = StreamBox()
        let streamBox1 = StreamBox()
        let streaming = MockDurableStreamingTransport { _, attempt in
            let box = attempt == 0 ? streamBox0 : streamBox1
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                Task { await box.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        try await session.open()
        try await waitUntil { await session.currentSnapshot().connectionState == .live }

        await streamBox0.yield(sseFrame(seq: 1, threadId: "t-bg-fg", runId: "r-bg", eventJSON: #"{"type":"RUN_STARTED","threadId":"t-bg-fg","runId":"r-bg","protocolVersion":"1.0"}"#))
        await streamBox0.yield(sseFrame(seq: 2, threadId: "t-bg-fg", runId: "r-bg", eventJSON: #"{"type":"ACTIVITY_SNAPSHOT","activityType":"agent.progress","messageId":"p1","content":{"stage":"processing","progress":40}}"#))
        try await waitUntil { await session.currentSnapshot().appliedSeq == 2 }

        // Enter background: suspends stream, persists cursor=2, must NOT POST /cancel.
        await session.enterBackground()
        #expect(await session.currentSnapshot().connectionState == .backgrounded)
        #expect(try await storage.load(scope: scope)?.appliedSeq == 2)
        #expect(await http.requests.isEmpty)

        // Return to foreground: opens exactly one new subscription starting at after_seq=2.
        try await session.enterForeground()
        try await waitUntil {
            let count = await streaming.connectionCount
            let state = await session.currentSnapshot().connectionState
            return count == 2 && state == .live
        }

        // Repeated and concurrent enterForeground() / open() calls must NOT create duplicate subscriptions.
        try await session.enterForeground()
        async let fgA: Void = session.enterForeground()
        async let fgB: Void = session.enterForeground()
        async let reopenC: Void = session.open()
        _ = try await (fgA, fgB, reopenC)

        // Deliver completion on the single resumed foreground stream.
        await streamBox1.yield(sseFrame(seq: 3, threadId: "t-bg-fg", runId: "r-bg", eventJSON: #"{"type":"RUN_FINISHED","threadId":"t-bg-fg","runId":"r-bg","outcome":{"type":"success"}}"#))
        try await waitUntil { await session.currentSnapshot().appliedSeq == 3 }

        let streamReqs = await streaming.requests
        #expect(streamReqs.count == 2)
        let resumedAfterSeq = URLComponents(url: try #require(streamReqs[1].url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "after_seq" })?.value
        #expect(resumedAfterSeq == "2")
        #expect(streamReqs[1].value(forHTTPHeaderField: "X-Durable-Thread-Generation") == gen)

        let snap = await session.currentSnapshot()
        #expect(snap.appliedSeq == 3)
        #expect(snap.projection.runs["r-bg"]?.status == "completed")
        #expect(await http.requests.isEmpty)

        await session.close()
        await streamBox0.finish()
        await streamBox1.finish()
    }

    // Definitive 404 thread_unavailable on GET /events stops subscription without reconnect storm.
    @Test func subscriptionStopsOnNotFoundWithoutReconnectStorm() async throws {
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-404", threadId: "legacy-conv")
        let storage = InMemoryDurableThreadStore()
        let http = MockDurableHTTPTransport { _ in (404, [:], Data()) }
        let streaming = MockDurableStreamingTransport { _, _ in
            let body = Data(#"{"code":"thread_unavailable","message":"Thread unavailable"}"#.utf8)
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                cont.yield(body)
                cont.finish()
            }
            return (404, ["Content-Type": "application/json"], stream)
        }
        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(
                acceptPreference: .sseOnly,
                baseReconnectDelay: .milliseconds(20),
                maxReconnectDelay: .milliseconds(40),
                maxReconnectAttempts: nil
            )
        )

        try await session.open()
        try await waitUntil {
            let count = await streaming.connectionCount
            let state = await session.currentSnapshot().connectionState
            return count == 1 && state == .idle
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(await streaming.connectionCount == 1)
        #expect(await session.currentSnapshot().connectionState == .idle)
        #expect(await session.currentSnapshot().isThreadUnavailable == true)
        await session.close()
    }

    // 410 cursor_expired whose snapshot also returns 404 (genuinely expired/deleted thread)
    // must stop polling cleanly and mark the thread unavailable without repeated 404s.
    @Test func expiredThread410With404SnapshotStopsCleanlyWithoutRepeated404s() async throws {
        let gen = "00000000-0000-4000-8000-000000000091"
        let scope = DurableThreadScope(serverURLString: "https://api.aidrobe.test", accountId: "acc-exp", threadId: "t-expired-410")
        let storage = InMemoryDurableThreadStore()
        try await storage.save(PersistedThreadRecord(scope: scope, threadGeneration: gen, appliedSeq: 5))

        let http = MockDurableHTTPTransport { req in
            if req.url?.path.hasSuffix("/snapshot") == true {
                return (404, ["Content-Type": "application/json"], Data(#"{"code":"thread_unavailable","message":"Thread unavailable"}"#.utf8))
            }
            return (404, [:], Data())
        }
        let streaming = MockDurableStreamingTransport { _, _ in
            let body = Data(#"{"code":"cursor_expired","message":"Cursor expired","data":{"snapshot_url":"/platform/v1/threads/t-expired-410/snapshot"}}"#.utf8)
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                cont.yield(body)
                cont.finish()
            }
            return (410, ["Content-Type": "application/json"], stream)
        }

        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storage,
            configuration: .init(
                acceptPreference: .sseOnly,
                baseReconnectDelay: .milliseconds(20),
                maxReconnectDelay: .milliseconds(40),
                maxReconnectAttempts: nil
            )
        )

        try await session.open()
        try await waitUntil {
            let snap = await session.currentSnapshot()
            return snap.isThreadUnavailable && snap.connectionState == .idle
        }
        try await Task.sleep(for: .milliseconds(100))

        #expect(await streaming.connectionCount == 1)
        let snapshotCalls = (await http.requests).filter { $0.url?.path.hasSuffix("/snapshot") == true }
        #expect(snapshotCalls.count == 1)
        #expect(await session.currentSnapshot().isThreadUnavailable == true)
        await session.close()
    }

    // Business ask_conversation -> Durable thread mapping persists across separate DurableThreadFileStore
    // instances (app relaunch), supports pre-binding persisted records via fallback scan, and clears per account.
    @Test func conversationBindingPersistsAcrossRelaunchAndClearsByAccount() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "aidrobe-binding-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serverURL = "http://127.0.0.1:18081"
        let threadID = "36DC4BF0-0568-4A2B-B939-B4BCCAA3D85A"
        let gen = "898649d7-0781-423b-a56d-e6bab47864ad"
        let conversationID = "46e422aa-4251-4f01-a551-dd292917ddde"
        let scope = DurableThreadScope(serverURLString: serverURL, accountId: "acc-a", threadId: threadID)

        let storeA = DurableThreadFileStore(directory: tempDir)
        let http = MockDurableHTTPTransport { _ in (404, [:], Data()) }
        let streamBox = StreamBox()
        let streaming = MockDurableStreamingTransport { _, _ in
            let stream = AsyncThrowingStream<Data, any Error> { cont in
                Task { await streamBox.set(cont) }
            }
            return (200, durableSSEHeaders(generation: gen), stream)
        }
        let (api, _) = makeAPIClient(transport: http)
        let session = DurableThreadSession(
            scope: scope,
            client: DurableAPIClient(api: api, streamingTransport: streaming),
            storage: storeA,
            configuration: .init(acceptPreference: .sseOnly, maxReconnectAttempts: 1)
        )

        try await session.open()
        try await waitUntil { await session.currentSnapshot().connectionState == .live }
        await streamBox.yield(sseFrame(seq: 1, threadId: threadID, runId: "r-bind", eventJSON: """
        {"type":"RUN_STARTED","threadId":"\(threadID)","runId":"r-bind","protocolVersion":"1.0"}
        """))
        await streamBox.yield(sseFrame(seq: 2, threadId: threadID, runId: "r-bind", eventJSON: """
        {"type":"STATE_SNAPSHOT","snapshot":{"aidrobe":{"answer_id":"b6491eb7-d225-4b63-8a84-5745d40a512f","item_ids":[]},"com.example.durable":{"projection_version":1,"domain_commit":{"id":"c-bind","status":"confirmed","domain_revisions":[{"aggregate_type":"ask_conversation","aggregate_id":"\(conversationID)","revision":0}]}}}}
        """))
        try await waitUntil { await session.currentSnapshot().appliedSeq == 2 }
        await session.close()
        await streamBox.finish()

        // Fresh store instance (simulates process recreation / app relaunch).
        let storeB = DurableThreadFileStore(directory: tempDir)
        let restored = try await storeB.loadConversationBinding(
            serverURL: serverURL,
            accountId: "acc-a",
            productCode: DurableProtocol.productCode,
            conversationId: conversationID
        )
        #expect(restored?.threadId == threadID)
        #expect(restored?.threadGeneration == gen)

        // Removing the explicit binding file still resolves via fallback scan of the persisted thread record.
        try await storeB.removeConversationBinding(
            serverURL: serverURL,
            accountId: "acc-a",
            productCode: DurableProtocol.productCode,
            conversationId: conversationID
        )
        let fallbackBinding = try await storeB.loadConversationBinding(
            serverURL: serverURL,
            accountId: "acc-a",
            productCode: DurableProtocol.productCode,
            conversationId: conversationID
        )
        #expect(fallbackBinding?.threadId == threadID)
        #expect(fallbackBinding?.threadGeneration == gen)

        // Clearing account A removes both its thread record and binding while preserving account B.
        try await storeB.saveConversationBinding(DurableConversationThreadBinding(
            serverURL: serverURL,
            accountId: "acc-b",
            conversationId: "conv-b",
            threadId: "thread-b",
            threadGeneration: gen
        ))
        try await storeB.clear(accountId: "acc-a")
        let afterClearA = try await storeB.loadConversationBinding(
            serverURL: serverURL,
            accountId: "acc-a",
            productCode: DurableProtocol.productCode,
            conversationId: conversationID
        )
        let afterClearB = try await storeB.loadConversationBinding(
            serverURL: serverURL,
            accountId: "acc-b",
            productCode: DurableProtocol.productCode,
            conversationId: "conv-b"
        )
        #expect(afterClearA == nil)
        #expect(afterClearB?.threadId == "thread-b")
    }
}

private actor StreamBox {
    private var continuation: AsyncThrowingStream<Data, any Error>.Continuation?
    private var queued: [Data] = []
    private var finished = false

    func set(_ cont: AsyncThrowingStream<Data, any Error>.Continuation) {
        continuation = cont
        for item in queued { cont.yield(item) }
        queued.removeAll()
        if finished { cont.finish() }
    }

    func yield(_ data: Data) {
        if let continuation {
            continuation.yield(data)
        } else {
            queued.append(data)
        }
    }

    func finish() {
        finished = true
        continuation?.finish()
    }
}
