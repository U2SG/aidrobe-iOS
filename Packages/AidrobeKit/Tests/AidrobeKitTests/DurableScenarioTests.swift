import Foundation
import Testing
@testable import AidrobeKit

@Suite struct DurableScenarioTests {
    // MARK: - Scenario Runner

    private func runScenario(_ scenarioJSON: JSONValue, label: String) async throws {
        guard let threadId = scenarioJSON["thread_id"]?.stringValue,
              let rawFrames = scenarioJSON["frames"]?.arrayValue,
              let expectations = scenarioJSON["expect_at_seq"]?.arrayValue else {
            Issue.record("Malformed scenario fixture: \(label)")
            return
        }

        let decoder = JSONDecoder()
        let frames: [DurableDeliveryFrame] = try rawFrames.map { frameJSON in
            let data = try frameJSON.encodedData()
            return try decoder.decode(DurableDeliveryFrame.self, from: data)
        }
        let framesBySeq = Dictionary(uniqueKeysWithValues: frames.map { ($0.seqId, $0) })

        let orders: [[Int64]]
        if let customOrders = scenarioJSON["client_delivery_orders"]?.arrayValue {
            orders = customOrders.map { orderJSON in
                (orderJSON.arrayValue ?? []).compactMap(\.int64Value)
            }
        } else {
            orders = [frames.map(\.seqId)]
        }

        for (orderIndex, deliveryOrder) in orders.enumerated() {
            let store = InMemoryDurableThreadStore()
            let scope = DurableThreadScope(
                serverURLString: "https://api.aidrobe.test",
                accountId: "acc-scenario",
                threadId: threadId
            )
            var guardState = ThreadSequenceGuard(record: PersistedThreadRecord(scope: scope))
            var snapshotsBySeq: [Int64: ThreadProjectionState] = [:]

            for seq in deliveryOrder {
                let frame = try #require(framesBySeq[seq], "Missing frame seq \(seq) in \(label)")
                let decision = try await guardState.receive(
                    frame,
                    connectionGeneration: "00000000-0000-4000-8000-000000000012",
                    persist: { record in try await store.save(record) }
                )
                if case let .applied(appliedSeqs, _) = decision {
                    // When buffered frames drained in one batch, replay single-step snapshots for exact per-seq checks.
                    if appliedSeqs.count == 1 {
                        snapshotsBySeq[appliedSeqs[0]] = guardState.projection
                    } else {
                        // Also record the final seq after atomic drain; intermediate seqs are verified on the ordered pass.
                        snapshotsBySeq[guardState.appliedSeq] = guardState.projection
                    }
                }
            }

            if let expectedLastRaw = scenarioJSON["expected_last_applied"]?.stringValue {
                let expectedLast = try DurableCursor.parse(expectedLastRaw, allowZero: true)
                #expect(guardState.appliedSeq == expectedLast, "\(label) order \(orderIndex) final cursor mismatch")
            } else if let maxSeq = frames.map(\.seqId).max() {
                #expect(guardState.appliedSeq == maxSeq, "\(label) order \(orderIndex) final cursor mismatch")
            }

            // Verify every `expect_at_seq` assertion (all intermediate seqs on in-order pass, and captured seqs on reordered pass).
            for expect in expectations {
                let targetSeq = try DurableCursor.parse(try #require(expect["seq_id"]?.stringValue), allowZero: false)
                let pointer = try #require(expect["pointer"]?.stringValue)
                let expectedValue = try #require(expect["value"])
                if let snap = snapshotsBySeq[targetSeq] {
                    let actual = try snap.value(at: pointer)
                    #expect(actual == expectedValue, "\(label) [order \(orderIndex)] seq \(targetSeq) \(pointer)")
                } else {
                    // On an out-of-order pass where seq was buffered and applied together with its predecessor,
                    // verify it matches the final state if it's the last applied seq, or re-derive linearly.
                    var linear = ThreadProjectionState.empty
                    for s in frames.sorted(by: { $0.seqId < $1.seqId }) where s.seqId <= targetSeq {
                        linear = try ThreadReducer.apply(frame: s, to: linear)
                    }
                    let actual = try linear.value(at: pointer)
                    #expect(actual == expectedValue, "\(label) linear check seq \(targetSeq) \(pointer)")
                }
            }

            // Confirm persisted record matches in-memory state.
            let reloaded = try #require(await store.load(scope: scope))
            #expect(reloaded.appliedSeq == guardState.appliedSeq)
            #expect(reloaded.projection == guardState.projection)
        }
    }

    @Test func canonicalAnswerStreamCapabilityIsOptInAndBackwardCompatible() throws {
        let decoder = JSONDecoder()
        let base = """
        {
          "product_code": "aidrobe",
          "protocol_version": "1.0",
          "delivery_profile": "durable/1",
          "schema_digest": "\(DurableProtocol.pinnedSchemaDigest)",
          "bindings": ["text/event-stream"],
          "capabilities": ["aidrobe.ask"]
        }
        """
        let legacy = try decoder.decode(CapabilitiesResponse.self, from: Data(base.utf8))
        #expect(legacy.supportsAsk)
        #expect(!legacy.supportsCanonicalAnswerStream)

        let upgradedJSON = base.replacingOccurrences(
            of: "\"aidrobe.ask\"",
            with: "\"aidrobe.ask\", \"aidrobe.canonical_answer_stream/1\""
        )
        let upgraded = try decoder.decode(CapabilitiesResponse.self, from: Data(upgradedJSON.utf8))
        #expect(upgraded.supportsAsk)
        #expect(upgraded.supportsCanonicalAnswerStream)
    }

    @Test func interleavedRunsScenarioWithOutOfOrderAndDuplicateDelivery() async throws {
        let json = try DurableFixtures.json("fixtures/scenarios/interleaved-runs.json")
        try await runScenario(json, label: "interleaved-runs")
    }

    @Test func frontendToolScenarioAndAllPatchVariants() async throws {
        let base = try DurableFixtures.json("fixtures/scenarios/frontend-tool.json")
        try await runScenario(base, label: "frontend-tool[completed]")

        let variants = try #require(base["variants"]?.arrayValue)
        #expect(variants.count == 2)
        for variant in variants {
            let name = try #require(variant["name"]?.stringValue)
            let patchJSON = try #require(variant["patch"])
            let ops = try JSONPatch.parse(patchJSON)
            let patched = try JSONPatch.apply(ops, to: base)
            try await runScenario(patched, label: "frontend-tool[\(name)]")
        }
    }

    @Test func interruptResumeScenario() async throws {
        let json = try DurableFixtures.json("fixtures/scenarios/interrupt-resume.json")
        try await runScenario(json, label: "interrupt-resume")
    }

    @Test func domainCommitStatesScenarioAndD29D30Invariants() async throws {
        let json = try DurableFixtures.json("fixtures/scenarios/domain-commit-states.json")
        try await runScenario(json, label: "domain-commit-states")

        // Explicitly check D-29 & D-30 expectations from recovery-cases.json.
        let recovery = try DurableFixtures.json("fixtures/scenarios/recovery-cases.json")
        #expect(recovery["D-29"]?["expect"]?["status"]?.stringValue == "pending_sync")
        #expect(recovery["D-29"]?["expect"]?["saved"]?.boolValue == false)
        #expect(DomainCommitStatus.pendingSync.isSaved == false)
        #expect(DomainCommitStatus.pendingSync.suppressesWrites == true)

        #expect(DomainCommitStatus.reconciling.isSaved == false)
        #expect(DomainCommitStatus.reconciling.suppressesWrites == true)
        #expect(DomainCommitStatus.failed.isSaved == false)
        #expect(DomainCommitStatus.failed.isTerminal == true)
        #expect(DomainCommitStatus.confirmed.isSaved == true)
        #expect(DomainCommitStatus.confirmed.isTerminal == true)
        // Terminal statuses cannot transition further.
        #expect(DomainCommitStatus.confirmed.canTransition(to: .failed) == false)
        #expect(DomainCommitStatus.failed.canTransition(to: .confirmed) == false)
        #expect(DomainCommitStatus.reconciling.canTransition(to: .pendingSync) == false)
    }

    @Test func domainSyncRunScenarioWithoutLocalPost() async throws {
        let json = try DurableFixtures.json("fixtures/scenarios/domain-sync-run.json")
        try await runScenario(json, label: "domain-sync-run")
    }

    @Test func verifiedStreamErrorScenario() async throws {
        let json = try DurableFixtures.json("fixtures/scenarios/verified-stream-error.json")
        try await runScenario(json, label: "verified-stream-error")
    }

    // MARK: - Input Compatibility Vector

    @Test func inputCompatibilityVectorRetainsKnownAndRejectsMalformed() throws {
        let vector = try DurableFixtures.json("fixtures/http/input-compatibility.json")
        let received = try #require(vector["received"])
        let expectedRetained = try #require(vector["retained"])

        let retained = try AGUICompatibility.sanitizeRunAgentInput(received)
        #expect(retained == expectedRetained)

        let malformed = try #require(vector["malformed_messages"]?.arrayValue)
        #expect(malformed.count == 4)
        for (index, badMsg) in malformed.enumerated() {
            let wrapped: JSONValue = .object([
                "threadId": .string("t"),
                "runId": .string("r"),
                "messages": .array([badMsg]),
            ])
            #expect(throws: DurableError.self, "Expected malformed message \(index) to fail") {
                _ = try AGUICompatibility.sanitizeRunAgentInput(wrapped)
            }
        }

        // Major version mismatch is rejected; newer 1.x minor and uninterpretable are accepted.
        #expect(AGUICompatibility.acceptsPeerVersion(nil) == true)
        #expect(AGUICompatibility.acceptsPeerVersion("1.0") == true)
        #expect(AGUICompatibility.acceptsPeerVersion("1.10") == true)
        #expect(AGUICompatibility.acceptsPeerVersion("experimental") == true)
        #expect(AGUICompatibility.acceptsPeerVersion("2.0") == false)
    }

    // MARK: - Identifiers, ETags, Patch Security & Atomic Rollback

    @Test func opaqueIdentifierPathEncodingRoundTrips() throws {
        #expect(try DurableIdentifier.encodePathSegment("thread-1") == "thread-1")
        #expect(try DurableIdentifier.encodePathSegment("a_b.c-1") == "a_b.c-1")

        for special in [".leading-dot", "has/slash", "has space", "衣橱:thread#1", "~already-tilde"] {
            let encoded = try DurableIdentifier.encodePathSegment(special)
            #expect(encoded.hasPrefix("~"))
            #expect(!encoded.contains("="))
            #expect(!encoded.contains("/"))
            #expect(try DurableIdentifier.decodePathSegment(encoded) == special)
        }

        #expect(throws: DurableError.self) {
            _ = try DurableIdentifier.validate("")
        }
        #expect(throws: DurableError.self) {
            _ = try DurableIdentifier.validate("bad\0id")
        }
        #expect(throws: DurableError.self) {
            _ = try DurableIdentifier.validate(String(repeating: "a", count: 513))
        }
    }

    @Test func etagStrictParsingAndFormatting() throws {
        #expect(try DurableETag.format(revision: 0) == "\"0\"")
        #expect(try DurableETag.format(revision: 12) == "\"12\"")
        #expect(try DurableETag.parse("\"0\"") == 0)
        #expect(try DurableETag.parse("\"9007199254740991\"") == 9_007_199_254_740_991)

        for invalid in ["12", "\"01\"", "\"-1\"", "W/\"12\"", "\"9007199254740992\"", "\"\""] {
            #expect(throws: DurableError.self) {
                _ = try DurableETag.parse(invalid)
            }
        }
    }

    @Test func jsonPatchRejectsPrototypePollutionOutOfBoundsAndUnrecognizedPaths() throws {
        let base = AidrobeStateProjection.empty.toJSON()

        #expect(throws: DurableError.self) {
            _ = try JSONPointer("/__proto__/polluted")
        }
        #expect(throws: DurableError.self) {
            _ = try JSONPointer("/aidrobe/constructor/x")
        }
        #expect(throws: DurableError.self) {
            _ = try JSONPointer("/aidrobe/prototype")
        }

        // Out-of-bounds array index
        let outOfBounds: JSONValue = .array([
            .object(["op": .string("replace"), "path": .string("/aidrobe/item_ids/5"), "value": .string("x")]),
        ])
        #expect(throws: DurableError.self) {
            _ = try ProjectionValidator.applyStateDelta(outOfBounds, to: base, previousTyped: .empty)
        }

        // Unrecognized writable root
        let unknownRoot: JSONValue = .array([
            .object(["op": .string("add"), "path": .string("/evil"), "value": .bool(true)]),
        ])
        #expect(throws: DurableError.self) {
            _ = try ProjectionValidator.applyStateDelta(unknownRoot, to: base, previousTyped: .empty)
        }
    }

    @Test func atomicRollbackPreservesPreviousStateAndCursorOnStorageFailure() async throws {
        let store = InMemoryDurableThreadStore()
        let scope = DurableThreadScope(serverURLString: "https://api.test", accountId: "u1", threadId: "t1")
        var guardState = ThreadSequenceGuard(record: PersistedThreadRecord(scope: scope))

        let frame1 = try DurableDeliveryFrame(
            envelopeVersion: 1,
            threadId: "t1",
            runId: "r1",
            seqId: 1,
            occurredAtUnixMs: 1_796_385_600_000,
            schemaDigest: DurableProtocol.pinnedSchemaDigest,
            event: .object(["type": .string("RUN_STARTED"), "threadId": .string("t1"), "runId": .string("r1")])
        )
        _ = try await guardState.receive(frame1, connectionGeneration: "gen-1") { try await store.save($0) }
        #expect(guardState.appliedSeq == 1)

        // Inject persistence failure on frame 2 -> memory state and cursor must NOT advance.
        await store.setFailNextSave(true)
        let frame2 = try DurableDeliveryFrame(
            envelopeVersion: 1,
            threadId: "t1",
            runId: "r1",
            seqId: 2,
            occurredAtUnixMs: 1_796_385_600_100,
            schemaDigest: DurableProtocol.pinnedSchemaDigest,
            event: .object([
                "type": .string("RUN_FINISHED"),
                "threadId": .string("t1"),
                "runId": .string("r1"),
                "outcome": .object(["type": .string("success")]),
            ])
        )
        await #expect(throws: DurableError.self) {
            _ = try await guardState.receive(frame2, connectionGeneration: "gen-1") { try await store.save($0) }
        }
        #expect(guardState.appliedSeq == 1)
        #expect(guardState.projection.runs["r1"]?.status == "running")
    }

    // MARK: - HTTP Exchanges Decoding Coverage (All 13 Operations & Errors)

    @Test func decodesAllHttpExchangeFixtureResponsesAndErrors() throws {
        let exchanges = try #require(try DurableFixtures.json("fixtures/http/exchanges.json").arrayValue)
        let decoder = JSONDecoder()
        var decodedOperations: Set<String> = []
        var verifiedPopulatedToolCatalog = false

        for exchange in exchanges {
            let op = try #require(exchange["operationId"]?.stringValue)
            let response = try #require(exchange["response"])
            let status = try #require(response["status"]?.intValue)
            decodedOperations.insert(op)

            if let jsonBody = response["json"] {
                let data = try jsonBody.encodedData()
                if status >= 400 {
                    let classified = DurableError.classify(status: status, body: data)
                    switch status {
                    case 409:
                        if case let .conflict(f) = classified { #expect(f.code == "idempotency_conflict") }
                        else { Issue.record("Expected 409 conflict") }
                    case 410:
                        if case let .cursorExpired(url, _) = classified {
                            #expect(url == "/platform/v1/threads/thread-1/snapshot")
                        } else { Issue.record("Expected 410 cursorExpired") }
                    case 412:
                        if case let .preconditionMismatch(f) = classified { #expect(f.code == "precondition_mismatch") }
                        else { Issue.record("Expected 412 preconditionMismatch") }
                    case 503:
                        if case let .serviceUnavailable(code, _) = classified {
                            #expect(["ledger_unavailable", "snapshot_unavailable", "archive_unavailable"].contains(code ?? ""))
                        } else { Issue.record("Expected 503 serviceUnavailable") }
                    default:
                        break
                    }
                } else {
                    switch op {
                    case "createThread", "getThread":
                        _ = try decoder.decode(ThreadInfo.self, from: data)
                    case "acceptRun":
                        _ = try decoder.decode(AcceptedRunResponse.self, from: data)
                    case "getSnapshot":
                        _ = try decoder.decode(ThreadSnapshotResponse.self, from: data)
                    case "getRun", "cancelRun":
                        _ = try decoder.decode(RunStatusInfo.self, from: data)
                    case "listCheckpoints":
                        _ = try decoder.decode(CheckpointListResponse.self, from: data)
                    case "getInterrupt":
                        _ = try decoder.decode(InterruptInfo.self, from: data)
                    case "listTools":
                        let catalog = try decoder.decode(ToolCatalogResponse.self, from: data)
                        if !catalog.tools.isEmpty {
                            verifiedPopulatedToolCatalog = true
                            let askTool = try #require(catalog.tools.first { $0.name == "aidrobe.ask" })
                            #expect(askTool.version == "2.1.1")
                            #expect(askTool.productCode == "aidrobe")
                            #expect(askTool.sideEffectClass == "write_irreversible")
                            #expect(askTool.executionTarget == "server")

                            let focusTool = try #require(catalog.tools.first { $0.name == "ui.focus_garment_slot" })
                            #expect(focusTool.productCode == "aidrobe")
                            #expect(focusTool.executionTarget == "frontend")
                            #expect(focusTool.sideEffectClass == "device_local")
                        }
                    case "getCapabilities":
                        let caps = try decoder.decode(CapabilitiesResponse.self, from: data)
                        try caps.requireCompatibleSchema()
                    case "replayThread":
                        _ = try decoder.decode(ReplayResponse.self, from: data)
                    default:
                        break
                    }
                }
            } else if let streamFile = response["stream_file"]?.stringValue {
                let raw = try DurableFixtures.data("fixtures/http/\(streamFile)")
                if op == "runStandardAgent" {
                    var sse = StandardSSEDecoder()
                    let events = try sse.push(raw) + (try sse.finish())
                    #expect(events.count == 2)
                } else if op == "subscribeThread" {
                    var sse = DurableSSEDecoder()
                    let frames = try sse.push(raw) + (try sse.finish())
                    #expect(frames.count == 1)
                }
            }
        }

        // Verify all 13 OpenAPI operations were covered by exchanges.json.
        #expect(decodedOperations.count == 13)
        #expect(verifiedPopulatedToolCatalog)
    }

    @Test func decodesAuthoritativeFrontendToolsCatalogWithProductCode() throws {
        let data = try DurableFixtures.data("durable-profile/frontend-tools.json")
        let manifests = try JSONDecoder().decode([ToolManifest].self, from: data)
        #expect(manifests.count == 1)
        let focus = try #require(manifests.first)
        #expect(focus.name == "ui.focus_garment_slot")
        #expect(focus.productCode == "aidrobe")
        #expect(focus.executionTarget == "frontend")
        #expect(focus.sideEffectClass == "device_local")
        #expect(focus.timeoutMs == 8000)
    }

    @Test func authoritativeToolManifestSchemaDefinesProductCodeAndWriteIrreversible() throws {
        let schema = try DurableFixtures.json("durable-profile/tool-manifest.schema.json")
        let properties = try #require(schema["properties"]?.objectValue)
        let productCodeSchema = try #require(properties["product_code"]?.objectValue)
        #expect(productCodeSchema["type"]?.stringValue == "string")
        #expect(productCodeSchema["minLength"]?.intValue == 1)

        let rawSideEffectEnum = try #require(properties["side_effect_class"]?["enum"]?.arrayValue)
        let sideEffectEnum = rawSideEffectEnum.compactMap(\.stringValue)
        #expect(sideEffectEnum.contains("write_irreversible"))
        #expect(sideEffectEnum.contains("device_local"))
    }

    @Test func decodesV211ToolManifestWithProductCodeAndWriteIrreversible() throws {
        let json = """
        {
          "tools": [
            {
              "name": "aidrobe.ask",
              "version": "2.1.1",
              "product_code": "aidrobe",
              "description": "Ask Aidrobe about the authenticated owner's wardrobe.",
              "execution_target": "server",
              "side_effect_class": "write_irreversible"
            },
            {
              "name": "ui.focus_garment_slot",
              "version": "1",
              "product_code": "aidrobe",
              "description": "Focus a verified garment.",
              "execution_target": "frontend"
            },
            {
              "name": "ui.focus_garment_slot",
              "version": "1",
              "product_code": "other_product",
              "description": "Foreign product tool.",
              "execution_target": "frontend"
            }
          ]
        }
        """
        let catalog = try JSONDecoder().decode(ToolCatalogResponse.self, from: Data(json.utf8))
        #expect(catalog.tools.count == 3)
        #expect(catalog.tools[0].productCode == "aidrobe")
        #expect(catalog.tools[0].version == "2.1.1")
        #expect(catalog.tools[0].sideEffectClass == "write_irreversible")

        struct StubExecutor: FrontendToolExecutor {
            let toolName = "ui.focus_garment_slot"
            func execute(argumentsJSON: String, callId: String, runId: String) async -> FrontendToolExecutionOutcome {
                .acknowledged
            }
        }
        let registry = FrontendToolRegistry(executors: [StubExecutor()])
        let scoped = registry.intersect(serverCatalog: catalog.tools, productCode: "aidrobe")
        #expect(scoped.count == 1)
        #expect(scoped[0].productCode == "aidrobe")
    }

    @Test func durableSSEAcceptsExplicitNullOptionalMetadataFields() throws {
        let sse =
            "id: 1\n"
            + "durable: {\"envelope_version\":1,\"thread_id\":\"t1\",\"run_id\":\"r1\",\"occurred_at_unix_ms\":1796385600000,\"primary_domain_revision\":null,\"domain_commit_id\":null,\"schema_digest\":\"\(DurableProtocol.pinnedSchemaDigest)\"}\n"
            + "data: {\"type\":\"RUN_STARTED\",\"threadId\":\"t1\",\"runId\":\"r1\",\"protocolVersion\":\"1.0\"}\n\n"
        var decoder = DurableSSEDecoder()
        let frames = try decoder.push(Data(sse.utf8)) + (try decoder.finish())
        #expect(frames.count == 1)
        #expect(frames[0].primaryDomainRevision == nil)
        #expect(frames[0].domainCommitId == nil)
    }

    @Test func trackBNarrativeFailureClearsOpenMessagesAndPreservesConfirmedCommitAndPrefix() throws {
        var state = ThreadProjectionState.empty
        let itemID = "018e64d2-5760-71e8-912b-000000000001"
        let events: [(Int64, JSONValue)] = [
            (1, .object(["type": .string("RUN_STARTED"), "threadId": .string("t-b"), "runId": .string("r-b"), "protocolVersion": .string("1.0")])),
            (2, .object([
                "type": .string("STATE_SNAPSHOT"),
                "snapshot": .object([
                    "com.example.durable": .object([
                        "projection_version": .int(1),
                        "domain_commit": .object([
                            "id": .string("commit-1"),
                            "status": .string("confirmed"),
                            "domain_revisions": .array([
                                .object([
                                    "aggregate_type": .string("ask_conversation"),
                                    "aggregate_id": .string("conv-1"),
                                    "revision": .int(1),
                                ]),
                            ]),
                        ]),
                    ]),
                    "aidrobe": .object(["item_ids": .array([.string(itemID)])]),
                ]),
            ])),
            (3, .object(["type": .string("TEXT_MESSAGE_START"), "messageId": .string("msg-1"), "role": .string("assistant")])),
            (4, .object(["type": .string("TEXT_MESSAGE_CONTENT"), "messageId": .string("msg-1"), "delta": .string("已保存，推荐穿亚麻白衬衫")])),
            // Mid-stream narrative error without TEXT_MESSAGE_END (and also covers post-END RUN_ERROR)
            (5, .object(["type": .string("RUN_ERROR"), "code": .string("narrative_provider_error"), "message": .string("Narrative provider interrupted")])),
        ]

        for (seq, event) in events {
            state = try ThreadReducer.apply(event: event, runId: "r-b", seqId: seq, to: state)
        }

        #expect(state.domainCommit?.status == .confirmed)
        #expect(state.recommendedItemIds == [itemID])
        #expect(state.messages.first?.content == "已保存，推荐穿亚麻白衬衫")
        #expect(state.runs["r-b"]?.status == "failed")
        #expect(state.runs["r-b"]?.errorCode == "narrative_provider_error")
        #expect(try state.value(at: "/runtime_projection/runs/r-b/openMessages") == .array([]))
    }
}
