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

    func testTripDaysUseCalendarDateAcrossYearBoundary() {
        XCTAssertEqual(PackingCopy.dayTitle(1, departure: "2026-12-31"), "第 1 天 · 12月31日")
        XCTAssertEqual(PackingCopy.dayTitle(2, departure: "2026-12-31"), "第 2 天 · 1月1日")
        XCTAssertEqual(PackingCopy.dayTitle(3, departure: nil), "第 3 天")
    }
}
