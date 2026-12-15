import Foundation
import Testing
@testable import AidrobeKit

@Suite struct AskMaterialScopeTests {
    @Test func materialScopeCommandsUseOnlyExpectedSource() throws {
        let reuse = try AskMaterialScopeCommand(mode: .reuse, expectedSource: "confirmed-run")
        #expect(reuse.payload == .object([
            "version": .number(1), "mode": .string("reuse"), "expected_source": .string("confirmed-run")
        ]))
        let clear = try AskMaterialScopeCommand(mode: .clear, expectedSource: "confirmed-run")
        #expect(clear.payload["mode"] == .string("clear"))
        #expect(throws: (any Error).self) { try AskMaterialScopeCommand(mode: .reuse, expectedSource: nil) }
        #expect(throws: (any Error).self) { try AskMaterialScopeCommand(mode: .clear, expectedSource: "") }
    }

    @Test func validatesBoundedSourceSummaryWithoutRawMaterial() throws {
        let value = try JSONDecoder().decode(AskMaterialScopeSummary.self, from: Data("""
        {"source_run_id":"source","available":true,"count":3,"image_count":1,"pdf_text_count":1,
         "pdf_partial_count":1,"pdf_ocr_count":1,"docx_text_count":1}
        """.utf8))
        try value.validate()
        #expect(value.sourceRunID == "source" && value.available)
        let two = try JSONDecoder().decode(AskMaterialScopeSummary.self, from: Data("""
        {"source_run_id":"source","available":true,"count":3,"image_count":2,"docx_text_count":1}
        """.utf8))
        try two.validate()
        #expect(two.imageCount == 2)
        for json in [
            #"{"source_run_id":null,"available":true,"count":1}"#,
            #"{"source_run_id":"old","available":false,"count":2}"#,
            #"{"source_run_id":"old","available":true,"count":4}"#,
            #"{"source_run_id":"old","available":true,"count":3,"image_count":3}"#,
            #"{"source_run_id":"old","available":true,"count":1,"pdf_text_count":1,"image_count":1}"#
        ] {
            let bad = try JSONDecoder().decode(AskMaterialScopeSummary.self, from: Data(json.utf8))
            #expect(throws: (any Error).self) { try bad.validate() }
        }
    }

    @Test func validatesMaterialHistoryAndExactRevocationReceipt() throws {
        let payload = #"""
        {"sources":[
          {"input_run_id":"old-source","created_at":"2026-12-13T10:00:00.123456+00:00",
           "count":3,"image_count":2,"state":"retained","is_current":true},
          {"input_run_id":"removed","created_at":"2026-12-12T10:00:00+00:00",
           "count":1,"image_count":0,"state":"revoked","is_current":false}
        ],"next_before_run_id":null}
        """#
        let page = try JSONDecoder().decode(AskMaterialHistoryPage.self, from: Data(payload.utf8))
        try page.validate()
        #expect(page.sources.count == 2)
        #expect(page.sources[0].date != nil)
        #expect(page.sources[1].state == .revoked)
        let wrong = try JSONDecoder().decode(AskMaterialHistoryPage.self, from: Data(
            payload.replacingOccurrences(of: #""count":3"#, with: #""count":4"#).utf8
        ))
        #expect(throws: (any Error).self) { try wrong.validate() }
        let receipt = try JSONDecoder().decode(AskMaterialRevocationReceipt.self, from: Data(
            #"{"input_run_id":"old-source","revoked":true,"source_run_id":"new-source"}"#.utf8
        ))
        try receipt.validate(expected: "old-source")
        #expect(throws: (any Error).self) { try receipt.validate(expected: "different") }
        #expect(receipt.sourceRunID == "new-source")
    }

}
