import AidrobeKit
import XCTest
@testable import Aidrobe

/// The same persisted receipt is returned by create and by a fresh model's list
/// request. Assert the actual body delivered by APIClient as well as both views.
private actor PackingTransport: HTTPTransport {
    let receipt: Data
    let status: Int
    private(set) var postedBody: Data?

    init(receipt: Data, status: Int = 200) {
        self.receipt = receipt
        self.status = status
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let collection = request.httpMethod == "PATCH" ? url.deletingLastPathComponent() : url
        XCTAssertEqual(collection.path, "/v1/packing-lists")
        let data: Data
        switch request.httpMethod {
        case "POST":
            postedBody = request.httpBody
            data = receipt
        case "GET":
            data = Data("[".utf8) + receipt + Data("]".utf8)
        case "PATCH":
            data = receipt
        default:
            throw URLError(.unsupportedURL)
        }
        return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
    }
}

final class PackingCapsuleTests: XCTestCase {
    private let listID = "10000000-0000-4000-8000-000000000001"
    private let wardrobe = [
        "20000000-0000-4000-8000-000000000001",
        "20000000-0000-4000-8000-000000000002",
        "20000000-0000-4000-8000-000000000003",
    ]

    private func draft(days: Int = 3, meeting: Int = 2) -> PackingItinerary {
        var trip = PackingItinerary(days: days)
        trip.limitsItems = true
        trip.dayOverrides[meeting] = "business"
        return trip
    }

    private func request(_ trip: PackingItinerary) -> Wire.CreatePackingListRequest {
        trip.request(destination: " 上海 ", weather: "", departureDate: nil)
    }

    @MainActor private func makeModel(_ transport: PackingTransport) -> PackingModel {
        PackingModel(api: APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "test"),
            tokens: TokenStore(store: InMemorySecureStore()), transport: transport
        ))
    }

    /// The form supports 1–14 days. Every client day survives serialization in
    /// its exact position, including adjacent repeat occurrences of "casual".
    func testEveryMeetingDayAndCapReachTheCreateEndpoint() throws {
        for days in 1...14 {
            for meeting in 1...days {
                var trip = draft(days: days, meeting: meeting)
                var expected = Array(repeating: "casual", count: days)
                expected[meeting - 1] = "business"
                for limit in [1, 6, 12] {
                    trip.itemLimit = limit
                    let body = try XCTUnwrap(Endpoints.createPackingList(request(trip)).body)
                    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                    XCTAssertEqual(json["max_items"] as? Int, limit)
                    XCTAssertEqual(json["scenes"] as? [String], expected)
                }
            }
        }
        var unlimited = draft()
        unlimited.limitsItems = false
        unlimited.scenes = ["business", "casual"]
        let body = try XCTUnwrap(Endpoints.createPackingList(request(unlimited)).body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["max_items"])
        XCTAssertEqual(json["scenes"] as? [String], ["casual", "business"])
    }

    /// A receipt can have clothing on no days, some days or all three. Each
    /// wear reuses the same physical wardrobe, and each omitted day has a gap.
    private func receipt(wornDays: Set<Int>, cap: Int?, meetingReasoning: [String] = []) throws -> Data {
        let scenes = ["casual", "business", "casual"]
        var rows: [[String: Any]] = []
        var gaps: [[String: Any]] = []
        for day in 1...3 {
            if wornDays.contains(day) {
                rows += wardrobe.map { ["day": day, "scene": scenes[day - 1], "item_id": $0] }
            } else {
                gaps.append(["day": day, "category": "shoes", "reason": "缺少适合当天场合的鞋。"])
            }
        }
        let outfits: [[String: Any]] = meetingReasoning.isEmpty ? [] : [
            ["day": 2, "occasion": "business", "item_ids": wardrobe, "reasoning": meetingReasoning],
        ]
        var result: [String: Any] = [
            "packing_list_id": listID, "days": 3, "scenes": scenes, "status": "active", "items": rows,
            "plan": ["summary": "行李清单", "missing_items": gaps, "daily_outfits": outfits] as [String: Any],
        ]
        if let cap { result["max_items"] = cap }
        return try JSONSerialization.data(withJSONObject: result)
    }

    @MainActor func testReuseAndDatedGapsSurviveCreateAndReloadForEveryCoveragePattern() async throws {
        for pattern in 0..<8 {
            let worn = Set((1...3).filter { (pattern & (1 << ($0 - 1))) != 0 })
            let transport = try PackingTransport(receipt: receipt(wornDays: worn, cap: 6))
            let original = makeModel(transport)
            let created = await original.create(request(draft()))
            XCTAssertEqual(created, listID)
            let posted = await transport.postedBody
            let body = try XCTUnwrap(posted)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["max_items"] as? Int, 6)
            XCTAssertEqual(json["scenes"] as? [String], ["casual", "business", "casual"])

            let reopened = makeModel(transport)
            await reopened.load()
            for model in [original, reopened] {
                let list = try XCTUnwrap(model.list(listID))
                XCTAssertEqual(list.maxItems, 6)
                XCTAssertEqual(list.items.count, worn.count * wardrobe.count)
                XCTAssertEqual(Set(list.pieces.map(\.itemID)), worn.isEmpty ? Set<String>() : Set(wardrobe))
                XCTAssertTrue(list.pieces.allSatisfy { $0.days == worn.sorted() })
                XCTAssertEqual(list.packingDays.map(\.id), [1, 2, 3])
                for day in list.packingDays {
                    XCTAssertEqual(day.scene, day.id == 2 ? "business" : "casual")
                    if worn.contains(day.id) {
                        XCTAssertEqual(Set(day.items.map(\.itemId)), Set(wardrobe))
                        XCTAssertTrue(day.gaps.isEmpty)
                    } else {
                        XCTAssertTrue(day.items.isEmpty)
                        XCTAssertEqual(day.gaps.map(\.reason), ["缺少适合当天场合的鞋。"])
                    }
                }
            }
        }
    }

    @MainActor func testReloadShowsPlannerAdviceOnlyOnItsCappedMeetingDay() async throws {
        let advice = ["商务", "请确认这套搭配的正式程度适合见客户。"]
        let limits: [Int?] = [nil, 6]
        for limit in limits {
            let data = try receipt(wornDays: [1, 2, 3], cap: limit, meetingReasoning: advice)
            let reopened = makeModel(PackingTransport(receipt: data))
            await reopened.load()
            let list = try XCTUnwrap(reopened.list(listID))
            XCTAssertEqual(list.packingDays.map(\.reasoning), [[], limit == nil ? [] : advice, []])
        }
    }

    @MainActor func testPackingTickKeepsAnOmittedPlanOnlyForUnlimitedChecklists() async throws {
        let limits: [Int?] = [nil, 6]
        for limit in limits {
            let data = try receipt(wornDays: [1, 3], cap: limit)
            let original = try JSONCoding.decoder.decode(Wire.PackingListResponse.self, from: data)
            var updated = original
            updated.plan = nil
            let itemID = wardrobe[0]
            for index in updated.items.indices where updated.items[index].itemId == itemID {
                updated.items[index].packed = true
            }
            let model = try makeModel(PackingTransport(receipt: JSONCoding.encoder.encode(updated)))
            model.receive(original)
            await model.setPacked(true, itemID: itemID, in: listID)

            let saved = try XCTUnwrap(model.list(listID))
            XCTAssertNil(model.notice)
            XCTAssertEqual(saved.pieces.first { $0.itemID == itemID }?.isPacked, true)
            if limit == nil {
                XCTAssertEqual(saved.plan, original.plan)
                XCTAssertEqual(saved.packingDays.map(\.id), [1, 2, 3])
            } else {
                XCTAssertNil(saved.plan)
                XCTAssertEqual(saved.packingDays.map(\.id), [1, 3])
            }
        }
    }

    @MainActor func testUnconfirmedOrExceededCapDoesNotAdvanceTheNewTripSheet() async throws {
        let cases: [(requested: Int, confirmed: Int?)] = [(6, nil), (6, 7), (2, 2)]
        for (limit, cap) in cases {
            var trip = draft()
            trip.itemLimit = limit
            let transport = try PackingTransport(receipt: receipt(wornDays: [1, 2, 3], cap: cap))
            let model = makeModel(transport)
            let created = await model.create(request(trip))
            XCTAssertNil(created)
            XCTAssertNotNil(model.notice)
            XCTAssertNotNil(model.list(listID))
        }
    }

    @MainActor func testDisabledCapsulePlannerLeavesTheTripAvailableToRetry() async {
        let error = #"{"code":503,"message":"unavailable","data":{"reason":"packing_planner_unavailable"}}"#
        let model = makeModel(PackingTransport(receipt: Data(error.utf8), status: 503))
        let created = await model.create(request(draft()))
        XCTAssertNil(created)
        XCTAssertTrue(model.lists.isEmpty)
        XCTAssertTrue(model.notice?.contains("件数") == true)
        XCTAssertFalse(model.isCreating)
    }
}
