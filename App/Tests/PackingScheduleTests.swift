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

    func testTripDaysUseCalendarDateAcrossYearBoundary() {
        XCTAssertEqual(PackingCopy.dayTitle(1, departure: "2026-12-31"), "第 1 天 · 12月31日")
        XCTAssertEqual(PackingCopy.dayTitle(2, departure: "2026-12-31"), "第 2 天 · 1月1日")
        XCTAssertEqual(PackingCopy.dayTitle(3, departure: nil), "第 3 天")
    }
}
