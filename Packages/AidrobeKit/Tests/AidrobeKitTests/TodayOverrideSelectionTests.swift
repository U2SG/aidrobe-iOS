import Foundation
import Testing
@testable import AidrobeKit

@Suite struct TodayOverrideSelectionTests {
    @Test(arguments: [ContextChip.walk, .comfy])
    func todayRestoresTheActualChipForTheSameComfortConstraint(_ chip: ContextChip) async throws {
        let transport = StubTransport { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.path == "/v1/recommendations/today")
            return (200, """
                {"code":0,"data":{"recommendation_date":"2026-12-02","status":"ready",
                 "applied_context":{"source":"chip","chip_id":"\(chip.id)","constraints":["comfort"]}}}
                """)
        }
        let client = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()), transport: transport
        )
        let today = try await client.send(Endpoints.today())
        #expect(TodayOverrideSelection.applied(today.appliedContext) == .chip(chip))
    }

    @Test func readsDoNotGuessFromConstraintsOrRestoreFreeText() throws {
        for context in [
            "null",
            #"{"constraints":["comfort"]}"#,
            #"{"source":"chip","constraints":["comfort"]}"#,
            #"{"source":"chip","chip_id":"new_chip","override_text":"要走很多路"}"#,
            #"{"source":"free_text","chip_id":"walk","constraints":["comfort"],"override_text":"下午有约"}"#,
        ] {
            let body = #"{"recommendation_date":"2026-12-03","status":"ready","applied_context":\#(context)}"#
            let today = try JSONCoding.decoder.decode(Wire.TodayRecommendationResponse.self, from: Data(body.utf8))
            #expect(TodayOverrideSelection.applied(today.appliedContext) == nil)
        }
    }

    @Test func aRefreshEchoBelongsToThatSubmission() throws {
        let body = #"{"source":"free_text","constraints":["comfort"],"override_text":"下午有约"}"#
        let context = try JSONCoding.decoder.decode(Wire.AppliedContextResponse.self, from: Data(body.utf8))
        #expect(TodayOverrideSelection.applied(context, submittedText: " 下午有约 ") == .text("下午有约"))
        #expect(TodayOverrideSelection.applied(context, submittedText: "另一句话") == nil)
        #expect(TodayOverrideSelection.applied(context, submittedChip: .walk) == nil)
        #expect(TodayOverrideSelection.applied(context) == nil)
    }

    @Test func legacyRefreshCanConfirmItsOwnChipWithoutInventingOneOnRead() throws {
        let body = #"{"constraints":["comfort"]}"#
        let context = try JSONCoding.decoder.decode(Wire.AppliedContextResponse.self, from: Data(body.utf8))
        #expect(TodayOverrideSelection.applied(context, submittedChip: .walk) == .chip(.walk))
        #expect(TodayOverrideSelection.applied(context, submittedChip: .comfy) == .chip(.comfy))
        #expect(TodayOverrideSelection.applied(context) == nil)
        #expect(TodayOverrideSelection.applied(nil, submittedChip: .walk) == nil)
    }

    @Test func explicitChipTakesPrecedenceOverTheSubmissionAndDisplayText() throws {
        let body = #"{"source":"chip","chip_id":"comfy","constraints":["comfort"],"override_text":"要走很多路"}"#
        let context = try JSONCoding.decoder.decode(Wire.AppliedContextResponse.self, from: Data(body.utf8))
        #expect(TodayOverrideSelection.applied(context, submittedChip: .walk) == .chip(.comfy))
    }

    @Test(arguments: [
        #"""
        {"recommendation_date":"2026-12-03","status":"ready",
         "applied_context":{"source":"chip","chip_id":"meeting","constraints":["formal","comfort"]}}
        """#,
        #"""
        {"recommendation_date":"2026-12-03","status":"ready","context":{"constraints":["formal"]}}
        """#,
    ])
    func formalRecommendationsOfferASwapReasonOnlyForTops(_ body: String) throws {
        let today = try JSONCoding.decoder.decode(Wire.TodayRecommendationResponse.self, from: Data(body.utf8))
        #expect(today.offersTooCasualSwapReason(for: "top"))
        for role in ["outerwear", "bottom", "dress", "shoes", "accessory"] {
            #expect(!today.offersTooCasualSwapReason(for: role))
        }
    }

    @Test(arguments: [
        #"""
        {"recommendation_date":"2026-12-03","status":"ready",
         "applied_context":{"constraints":["comfort"]},"context":{"constraints":["formal"]}}
        """#,
        #"""
        {"recommendation_date":"2026-12-03","status":"ready","context":{"scene":"work"}}
        """#,
    ])
    func topsWithoutAnEffectiveFormalConstraintDoNotOfferASwapReason(_ body: String) throws {
        let today = try JSONCoding.decoder.decode(Wire.TodayRecommendationResponse.self, from: Data(body.utf8))
        #expect(!today.offersTooCasualSwapReason(for: "top"))
    }
}
