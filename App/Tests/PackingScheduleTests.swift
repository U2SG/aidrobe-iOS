import AidrobeKit
import XCTest
@testable import Aidrobe

final class PackingScheduleTests: XCTestCase {
    func testExplicitDailyScenesAndLegacyCycleKeepOrder() {
        XCTAssertEqual(PackingCopy.dayScenes(["formal", "casual", "formal"], days: 3),
                       ["formal", "casual", "formal"])
        XCTAssertEqual(PackingCopy.dayScenes(["business", "casual"], days: 4),
                       ["business", "casual", "business", "casual"])
        XCTAssertEqual(PackingCopy.resizedSchedule(["formal", "sport"], days: 3),
                       ["formal", "sport", "casual"])
        XCTAssertEqual(PackingCopy.resizedSchedule(["formal", "sport"], days: 1), ["formal"])
    }

    func testOnlyExactSavedSelectionExposesPlannerReasons() throws {
        let data = Data(#"""
        {"packing_list_id":"fixture","days":2,"scenes":["formal","casual"],"status":"draft",
         "items":[{"item_id":"a","day":1,"scene":"formal"},{"item_id":"b","day":1,"scene":"formal"}],
         "plan":{"summary":"Fixture","daily_outfits":[{"day":1,"occasion":"formal","item_ids":["b","a"],
           "reasoning":["沿用已保存搭配","天气未核实"]}]}}
        """#.utf8)
        var list = try JSONDecoder().decode(Wire.PackingListResponse.self, from: data)
        XCTAssertEqual(PackingCopy.dayReasons(list, day: 1), ["沿用已保存搭配", "天气未核实"])
        XCTAssertEqual(PackingCopy.dayReasons(list, day: 2), [])
        list.items.removeLast()
        XCTAssertEqual(PackingCopy.dayReasons(list, day: 1), [])
        list.plan = nil
        XCTAssertEqual(PackingCopy.dayReasons(list, day: 1), [])
    }

    @MainActor
    func testAskTripCarriesDestinationCalendarDayAndPlainConversation() throws {
        let data = Data(#"""
        {"is_trip":true,"duration_days":3,"destination":"苏州","departure_date":"2026-12-23","scene":"casual"}
        """#.utf8)
        let intent = try JSONDecoder().decode(Wire.AskTripIntent.self, from: data)
        XCTAssertEqual(intent.destination, "苏州")
        XCTAssertEqual(intent.durationDays, 3)
        let date = try XCTUnwrap(PackingCopy.departure(intent.departureDate, now: .distantPast))
        XCTAssertEqual(PackingModel.calendarDay(date), "2026-12-23")
        XCTAssertNil(PackingCopy.departure("2026-02-30", now: .distantPast))
        XCTAssertNil(PackingCopy.departure("2026-12-23", now: .distantFuture))
        let source = try XCTUnwrap(PackingDesignSource.ask("chat", revision: nil))
        XCTAssertEqual(source.conversationID, "chat")
        XCTAssertEqual(source.revision, 0)
        XCTAssertEqual(PackingDesignSource.ask("design", revision: 4)?.revision, 4)
        XCTAssertNil(PackingDesignSource.ask(nil, revision: nil))
    }

    @MainActor
    func testFailedTripRecoveryUsesOriginalTurnOnceWithNoAssumedDate() throws {
        let intent = try JSONDecoder().decode(Wire.AskTripIntent.self, from: Data(#"""
        {"is_trip":true,"duration_days":2,"destination":"附近","scene":"casual","single_outfit":true}
        """#.utf8))
        let session = UUID().uuidString
        var entry = AskModel.Entry(
            question: "我想在附近玩两天，打包一套衣服",
            state: .answered(sessionID: session, text: "生成失败", garments: []),
            tripIntent: intent, failureReason: "invalid_output"
        )
        let request = try XCTUnwrap(entry.recoveryRequest(conversationID: "original"))
        XCTAssertEqual(request, entry.recoveryRequest(conversationID: "original"))
        XCTAssertEqual(request.requestId, session)
        XCTAssertEqual(request.conversationId, "original")
        XCTAssertEqual(request.expectedRevision, 0)
        XCTAssertEqual(request.destination, "附近")
        XCTAssertEqual(request.days, 2)
        XCTAssertEqual(request.singleOutfit, true)
        XCTAssertNil(request.departureDate)
        entry.failureReason = nil
        XCTAssertNil(entry.recoveryRequest(conversationID: "original"))
        entry.failureReason = "invalid_output"
        entry.tripIntent?.departureDate = "2026-12-23"
        XCTAssertNil(entry.recoveryRequest(conversationID: "original"))
    }

    func testSharedOutfitPreviewRequiresEveryDayAndExactItemIDs() throws {
        let data = Data(#"""
        {"packing_list_id":"fixture","days":2,"scenes":["casual"],"status":"draft",
         "items":[{"item_id":"a","day":1,"scene":"casual"},{"item_id":"b","day":1,"scene":"casual"},
                  {"item_id":"b","day":2,"scene":"casual"},{"item_id":"a","day":2,"scene":"casual"}]}
        """#.utf8)
        var list = try JSONDecoder().decode(Wire.PackingListResponse.self, from: data)
        XCTAssertTrue(list.sharesOneOutfit)
        list.days = 3
        XCTAssertFalse(list.sharesOneOutfit)
        list.days = 2
        list.items.removeLast()
        XCTAssertFalse(list.sharesOneOutfit)
    }

    func testTripDaysUseCalendarDateAcrossYearBoundary() {
        XCTAssertEqual(PackingCopy.dayTitle(1, departure: "2026-12-31"), "第 1 天 · 12月31日")
        XCTAssertEqual(PackingCopy.dayTitle(2, departure: "2026-12-31"), "第 2 天 · 1月1日")
        XCTAssertEqual(PackingCopy.dayTitle(3, departure: nil), "第 3 天")
    }
}
