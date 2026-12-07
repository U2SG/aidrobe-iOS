import Foundation
import SwiftProtobuf
import Testing
@testable import AidrobeKit

enum DurableFixtures {
    static var rootURL: URL {
        guard let url = Bundle.module.url(forResource: "Durable", withExtension: nil, subdirectory: "Fixtures") else {
            fatalError("Missing Fixtures/Durable test resources in AidrobeKitTests bundle")
        }
        return url
    }

    static func data(_ relativePath: String) throws -> Data {
        try Data(contentsOf: rootURL.appending(path: relativePath))
    }

    static func json(_ relativePath: String) throws -> JSONValue {
        try JSONValue.parse(try data(relativePath))
    }
}

@Suite struct DurableWireVectorTests {
    @Test func schemaDigestMatchesPinnedFile() throws {
        let raw = try String(data: DurableFixtures.data("ag-ui/1.0/schema.sha256"), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(raw == DurableProtocol.pinnedSchemaDigest)
    }

    @Test func decodesAllFourWireVectorsToExpectedRecord() throws {
        let expectedJSON = try DurableFixtures.json("fixtures/wire/expected.json")
        let expectedEvent = try #require(expectedJSON["event"])

        // 1. Standard SSE
        var stdSSE = StandardSSEDecoder()
        let stdSSEEvents = try stdSSE.push(try DurableFixtures.data("fixtures/wire/standard.sse"))
            + (try stdSSE.finish())
        #expect(stdSSEEvents == [expectedEvent])

        // 2. Standard Protobuf
        var stdProto = StandardProtobufDecoder()
        let stdProtoEvents = try stdProto.push(try DurableFixtures.data("fixtures/wire/standard.bin"))
        try stdProto.finish()
        #expect(stdProtoEvents == [expectedEvent])

        // 3. Durable SSE (including 64-bit seq_id 9007199254740993 > 2^53)
        var durSSE = DurableSSEDecoder()
        let durSSEFrames = try durSSE.push(try DurableFixtures.data("fixtures/wire/durable.sse"))
            + (try durSSE.finish())
        #expect(durSSEFrames.count == 1)
        #expect(durSSEFrames[0].seqId == 9_007_199_254_740_993)
        #expect(durSSEFrames[0].toJSON() == expectedJSON)

        // 4. Durable Protobuf (same 64-bit seq_id & inner event)
        var durProto = DurableProtobufDecoder()
        let durProtoFrames = try durProto.push(try DurableFixtures.data("fixtures/wire/durable.bin"))
        try durProto.finish()
        #expect(durProtoFrames.count == 1)
        #expect(durProtoFrames[0].seqId == 9_007_199_254_740_993)
        #expect(durProtoFrames[0].toJSON() == expectedJSON)
    }

    @Test func binarySegmentationByteByByteAndCombinedAndTruncated() throws {
        let expectedJSON = try DurableFixtures.json("fixtures/wire/expected.json")
        let expectedEvent = try #require(expectedJSON["event"])

        // Standard binary: two concatenated copies, delivered in one chunk and byte-by-byte.
        let stdSingle = try DurableFixtures.data("fixtures/wire/standard.bin")
        let stdDouble = stdSingle + stdSingle

        var oneChunkStd = StandardProtobufDecoder()
        let oneChunkStdEvents = try oneChunkStd.push(stdDouble)
        try oneChunkStd.finish()
        #expect(oneChunkStdEvents == [expectedEvent, expectedEvent])

        var byteByByteStd = StandardProtobufDecoder()
        var byteEventsStd: [JSONValue] = []
        for byte in stdDouble {
            byteEventsStd.append(contentsOf: try byteByByteStd.push(Data([byte])))
        }
        try byteByByteStd.finish()
        #expect(byteEventsStd == [expectedEvent, expectedEvent])

        // Omit last byte -> emits first frame, then finish() throws truncatedStream.
        var truncatedStd = StandardProtobufDecoder()
        var partialStd: [JSONValue] = []
        for byte in stdDouble.dropLast() {
            partialStd.append(contentsOf: try truncatedStd.push(Data([byte])))
        }
        #expect(partialStd == [expectedEvent])
        #expect(throws: DurableError.truncatedStream) {
            try truncatedStd.finish()
        }

        // Durable binary: two concatenated copies, byte-by-byte and truncated.
        let durSingle = try DurableFixtures.data("fixtures/wire/durable.bin")
        let durDouble = durSingle + durSingle

        var byteByByteDur = DurableProtobufDecoder()
        var byteFramesDur: [DurableDeliveryFrame] = []
        for byte in durDouble {
            byteFramesDur.append(contentsOf: try byteByByteDur.push(Data([byte])))
        }
        try byteByByteDur.finish()
        #expect(byteFramesDur.count == 2)
        #expect(byteFramesDur.allSatisfy { $0.toJSON() == expectedJSON })

        var truncatedDur = DurableProtobufDecoder()
        var partialDur: [DurableDeliveryFrame] = []
        for byte in durDouble.dropLast() {
            partialDur.append(contentsOf: try truncatedDur.push(Data([byte])))
        }
        #expect(partialDur.count == 1)
        #expect(throws: DurableError.truncatedStream) {
            try truncatedDur.finish()
        }
    }

    @Test func rejectsOversizedBinaryFrameOver16MiB() {
        var reader = LengthPrefixedFrameReader()
        let oversize = UInt32(DurableProtocol.maxFrameSize + 1)
        var header = Data(count: 4)
        header[0] = UInt8((oversize >> 24) & 0xFF)
        header[1] = UInt8((oversize >> 16) & 0xFF)
        header[2] = UInt8((oversize >> 8) & 0xFF)
        header[3] = UInt8(oversize & 0xFF)

        #expect(throws: DurableError.frameTooLarge(DurableProtocol.maxFrameSize + 1)) {
            _ = try reader.push(header)
        }
    }

    @Test func incrementalUTF8HandlesMultibyteChineseAndEmojiByteByByte() throws {
        // Exercises D-21 text ("衣橱 🧥") split across every single UTF-8 byte boundary
        // plus keep-alive comments.
        let sse = """
        : keep-alive

        id: 1
        durable: {"envelope_version":1,"thread_id":"t1","run_id":"r1","occurred_at_unix_ms":1796385600000,"schema_digest":"\(DurableProtocol.pinnedSchemaDigest)"}
        data: {"type":"TEXT_MESSAGE_CONTENT","messageId":"m1","delta":"衣橱 🧥"}

        : keep-alive

        """
        var decoder = DurableSSEDecoder()
        var frames: [DurableDeliveryFrame] = []
        for byte in Data(sse.utf8) {
            frames.append(contentsOf: try decoder.push(Data([byte])))
        }
        frames.append(contentsOf: try decoder.finish())
        #expect(frames.count == 1)
        #expect(frames[0].event["delta"]?.stringValue == "衣橱 🧥")
    }

    @Test func rejectsDigestMismatchAndEnvelopeAttributionMismatch() throws {
        let badDigestSSE =
            "id: 1\n"
            + "durable: {\"envelope_version\":1,\"thread_id\":\"t1\",\"run_id\":\"r1\",\"occurred_at_unix_ms\":1796385600000,\"schema_digest\":\"0000000000000000000000000000000000000000000000000000000000000000\"}\n"
            + "data: {\"type\":\"RUN_STARTED\",\"threadId\":\"t1\",\"runId\":\"r1\"}\n\n"
        var decoder1 = DurableSSEDecoder()
        #expect(throws: DurableError.schemaDigestMismatch(
            expected: DurableProtocol.pinnedSchemaDigest,
            actual: "0000000000000000000000000000000000000000000000000000000000000000"
        )) {
            _ = try decoder1.push(Data(badDigestSSE.utf8))
        }

        let badAttributionSSE =
            "id: 1\n"
            + "durable: {\"envelope_version\":1,\"thread_id\":\"t1\",\"run_id\":\"r1\",\"occurred_at_unix_ms\":1796385600000,\"schema_digest\":\"\(DurableProtocol.pinnedSchemaDigest)\"}\n"
            + "data: {\"type\":\"RUN_STARTED\",\"threadId\":\"t2\",\"runId\":\"r1\"}\n\n"
        var decoder2 = DurableSSEDecoder()
        #expect(throws: DurableError.self) {
            _ = try decoder2.push(Data(badAttributionSSE.utf8))
        }
    }

    @Test func decodesAndAdaptsAll98CanonicalProtobufFixtures() throws {
        let bytesDir = DurableFixtures.rootURL.appending(path: "ag-ui/1.0/canonical-bytes")
        let jsonDir = DurableFixtures.rootURL.appending(path: "ag-ui/1.0/canonical-json")
        let files = try FileManager.default.contentsOfDirectory(
            at: bytesDir,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "bin" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

        #expect(files.count == 98)

        for file in files {
            let raw = try Data(contentsOf: file)
            let protoEvent = try AgUi_Event(serializedBytes: raw)

            // 1. Verify selected oneof arm matches filename prefix (same contract as codegen/clients/swift.swift).
            let protoJSONObj = try JSONSerialization.jsonObject(with: try protoEvent.jsonUTF8Data()) as? [String: Any]
            let expectedArmPrefix = file.lastPathComponent.components(separatedBy: "Event__")[0].lowercased()
            #expect(protoJSONObj?.count == 1, "Expected single oneof key for \(file.lastPathComponent)")
            #expect(protoJSONObj?.keys.first?.lowercased() == expectedArmPrefix, "Arm mismatch for \(file.lastPathComponent)")

            // 2. Round-trip re-encode and decode equality check.
            let reencoded = try protoEvent.serializedData()
            let roundtripped = try AgUi_Event(serializedBytes: reencoded)
            #expect(roundtripped == protoEvent, "Roundtrip mismatch for \(file.lastPathComponent)")

            // 3. Compare adapted AG-UI 1.0 JSON against the corresponding canonical JSON fixture.
            let adapted = try AGUIProtoAdapter.toJSON(protoEvent)
            let parts = file.lastPathComponent.replacingOccurrences(of: ".bin", with: "")
                .components(separatedBy: "__")
            #expect(parts.count == 2)
            let expectedFile = jsonDir.appending(path: "\(parts[0])/valid/\(parts[1])")
            let expected = try JSONValue.parse(try Data(contentsOf: expectedFile))

            // Note: RFC 6902 extra non-string `from` extension on non-move/copy ops has no wire carrier
            // (see protocol.py lines 286-289); normalize only that documented wire omission if present.
            let normalizedExpected = stripNonStringFromOnPatchOps(expected)
            #expect(adapted == normalizedExpected, "Adapted JSON mismatch for \(file.lastPathComponent)")
        }
    }

    private func stripNonStringFromOnPatchOps(_ value: JSONValue) -> JSONValue {
        guard case var .object(dict) = value else { return value }
        for key in ["delta", "patch"] {
            if case let .array(ops)? = dict[key] {
                dict[key] = .array(ops.map { op in
                    guard case var .object(opDict) = op else { return op }
                    if let fromVal = opDict["from"], fromVal.stringValue == nil {
                        opDict.removeValue(forKey: "from")
                    }
                    return .object(opDict)
                })
            }
        }
        return .object(dict)
    }
}
