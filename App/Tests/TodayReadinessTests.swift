import AidrobeKit
import Observation
import XCTest
@testable import Aidrobe

/// Holds the final wardrobe page while the real APIClient decodes Today and
/// the real TodayModel handles the wear action.
private actor TodayTransport: HTTPTransport {
    static let outfit = "10000000-0000-4000-8000-000000000001"
    static let shirt = "20000000-0000-4000-8000-000000000002"
    let secondPage = XCTestExpectation(description: "final wardrobe page requested")
    let wear = XCTestExpectation(description: "wear request for the visible outfit")
    private var released = false
    private var started = false
    private var pages: [CheckedContinuation<Void, Never>] = []
    private let day: String
    private let holdRecommendation: Bool

    init(day: String, holdRecommendation: Bool = false) {
        self.day = day
        self.holdRecommendation = holdRecommendation
    }

    func releasePages() {
        released = true
        for page in pages { page.resume() }
        pages.removeAll()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let body: String
        switch url.path {
        case "/v1/recommendations/today":
            if holdRecommendation && !released { await withCheckedContinuation { pages.append($0) } }
            body = """
                {"recommendation_date":"\(day)","status":"ready","outfits":[{
                  "outfit_id":"\(Self.outfit)","type":"safe","title":"今日搭配","reason":"合适",
                  "wear_state":{"worn_date":"\(day)","is_worn":false},
                  "items":[{"item_id":"\(Self.shirt)","title":"上装","category":"top"}]}]}
                """
        case "/v1/wardrobe-items":
            let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "offset" })?.value
            if offset == "0" {
                body = page(id: "20000000-0000-4000-8000-000000000001", offset: 0)
            } else {
                if !started {
                    started = true
                    secondPage.fulfill()
                }
                if !released { await withCheckedContinuation { pages.append($0) } }
                body = page(id: Self.shirt, offset: 1)
            }
        case "/v1/recommendations/feedback-tags":
            body = #"{"tags":[]}"#
        case "/v1/recommendations/outfits/\(Self.outfit)/wear":
            XCTAssertEqual(request.httpMethod, "POST")
            wear.fulfill()
            body = #"{"success":true,"worn_date":"\#(day)"}"#
        default:
            throw URLError(.unsupportedURL)
        }
        return (Data(body.utf8), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    private func page(id: String, offset: Int) -> String {
        """
        {"items":[{"item_id":"\(id)","title":"衬衫","display_name":"亚麻衬衫","category":"top",
         "color_main":"white","status":"wearable","fit_status":"unknown","cutout_status":"ready",
         "cover_image_url":"https://images.example.test/shirt.png"}],"limit":100,"offset":\(offset),"total":2}
        """
    }
}

final class TodayReadinessTests: XCTestCase {
    @MainActor private func makeModel(using transport: TodayTransport) -> (TodayModel, WardrobeStore) {
        let api = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "test"),
            tokens: TokenStore(store: InMemorySecureStore()), transport: transport
        )
        let wardrobe = WardrobeStore(api: api)
        return (TodayModel(api: api, wardrobe: wardrobe), wardrobe)
    }

    @MainActor func testReadyCardCanRecordWearWhileWardrobeIsStillPaging() async throws {
        let day = JournalDay.today
        let transport = TodayTransport(day: day)
        addTeardownBlock { await transport.releasePages() }
        let (model, wardrobe) = makeModel(using: transport)
        let published = XCTestExpectation(description: "Today recommendation published")
        withObservationTracking {
            _ = model.today
        } onChange: {
            published.fulfill()
        }
        let loading = Task { await model.load() }
        let ready = await XCTWaiter.fulfillment(of: [transport.secondPage, published], timeout: 10)
        guard ready == .completed else {
            XCTFail("Today waited for the held wardrobe page")
            return
        }

        XCTAssertEqual(model.phase, .loaded)
        XCTAssertTrue(model.isReady)
        let outfit = try XCTUnwrap(model.outfits.first)
        XCTAssertEqual(model.boardItems(for: outfit).first?.name, "上装")
        XCTAssertNil(model.boardItems(for: outfit).first?.imageURL)
        XCTAssertTrue(model.isPreparingShare(for: outfit))
        XCTAssertEqual(wardrobe.phase, .loading)
        XCTAssertTrue(wardrobe.items.isEmpty, "A partial page must not become an authoritative wardrobe")
        XCTAssertTrue(model.canSetWorn(true, for: outfit.outfitId, on: day))

        let mark = Task { await model.setWorn(true, for: outfit.outfitId, on: day) }
        let posted = await XCTWaiter.fulfillment(of: [transport.wear], timeout: 10)
        XCTAssertEqual(posted, .completed)
        await transport.releasePages()
        await loading.value
        await mark.value
        XCTAssertTrue(model.wear.isWorn(outfit.outfitId, deviceDay: day))
        XCTAssertEqual(wardrobe.phase, .loaded)
        XCTAssertEqual(wardrobe.items.count, 2)
        XCTAssertFalse(model.isPreparingShare(for: outfit))
        XCTAssertEqual(model.boardItems(for: outfit).first?.name, "亚麻衬衫")
        XCTAssertEqual(model.boardItems(for: outfit).first?.imageURL?.lastPathComponent, "shirt.png")
    }

    @MainActor func testSignOutDuringLoadDiscardsTheOldRecommendationAndWardrobe() async {
        let transport = TodayTransport(day: JournalDay.today, holdRecommendation: true)
        let (model, wardrobe) = makeModel(using: transport)
        let loading = Task { await model.load() }
        let waiting = await XCTWaiter.fulfillment(of: [transport.secondPage], timeout: 10)
        XCTAssertEqual(waiting, .completed)
        wardrobe.reset()
        AccountLocalData.clear()
        loading.cancel()
        await transport.releasePages()
        await loading.value
        XCTAssertNil(model.today)
        XCTAssertFalse(model.isReady)
        XCTAssertTrue(wardrobe.items.isEmpty)
        XCTAssertEqual(wardrobe.phase, .idle)
    }
}

/// The transport counts the actual wardrobe requests by server revision. Returning a value
/// different from the previous count ± 1 makes an optimistic local adjustment observable.
private actor WearPaginationTransport: HTTPTransport {
    let size: Int
    let day: String
    private var worn: Bool
    private var revision = 0
    private(set) var offsets: [Int: [Int]] = [:]
    private(set) var methods: [String] = []

    init(size: Int, day: String, initiallyWorn: Bool) {
        self.size = size
        self.day = day
        self.worn = initiallyWorn
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let body: String
        switch url.path {
        case "/v1/recommendations/today":
            body = """
                {"recommendation_date":"\(day)","status":"ready","outfits":[{
                 "outfit_id":"\(TodayTransport.outfit)","type":"safe","title":"Outfit","reason":"Ready",
                 "wear_state":{"worn_date":"\(day)","is_worn":\(worn)},
                 "items":[{"item_id":"\(TodayTransport.shirt)","title":"Shirt","category":"top"}]}]}
                """
        case "/v1/recommendations/feedback-tags":
            body = #"{"tags":[]}"#
        case "/v1/recommendations/outfits/\(TodayTransport.outfit)/wear":
            let method = try XCTUnwrap(request.httpMethod)
            XCTAssertEqual(method, worn ? "DELETE" : "POST")
            if method == "DELETE" { XCTAssertEqual(query.first { $0.name == "worn_date" }?.value, day) }
            methods.append(method)
            worn = method == "POST"
            revision += 1
            body = #"{"success":true,"worn_date":"\#(day)","removed":true}"#
        case "/v1/wardrobe-items":
            let offset = try XCTUnwrap(query.first { $0.name == "offset" }?.value.flatMap(Int.init))
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "100")
            guard (0..<size).contains(offset) else { throw URLError(.badURL) }
            offsets[revision, default: []].append(offset)
            let items = (offset..<min(offset + 100, size)).map { index in
                let target = index == size - 1
                let id = target ? TodayTransport.shirt : String(format: "30000000-0000-4000-8000-%012d", index)
                let previousWears = revision == 0 ? 3 : 8
                let count = target ? previousWears + (worn ? 1 : 0) : 2
                let date = target && worn ? day : "2021-07-11"
                return """
                    {"item_id":"\(id)","title":"Shirt","display_name":"Shirt","category":"top","color_main":"white",
                     "fit_status":"unknown","status":"wearable","wear_count":\(count),"last_worn":"\(date)"}
                    """
            }
            body = #"{"items":[\#(items.joined(separator: ","))],"limit":100,"offset":\#(offset),"total":\#(size)}"#
        default:
            throw URLError(.unsupportedURL)
        }
        let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), http)
    }
}

extension TodayReadinessTests {
    @MainActor func testEverySuccessfulWearChangeLoadsExactlyOneAuthoritativeWardrobe() async throws {
        let day = JournalDay.today
        for size in [1, 100, 101, 201] {
            for initiallyWorn in [false, true] {
                let transport = WearPaginationTransport(size: size, day: day, initiallyWorn: initiallyWorn)
                let environment = AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "test")
                let api = APIClient(environment: environment, tokens: TokenStore(store: InMemorySecureStore()), transport: transport)
                let wardrobe = WardrobeStore(api: api)
                let app = AppModel(environment: environment)
                let model = TodayModel(api: api, wardrobe: wardrobe, onWearChange: app.outfitActionsDidChange, pendingWear: app.pendingWear)
                await model.load()
                let outfit = try XCTUnwrap(model.outfits.first?.outfitId)
                for (step, worn) in [!initiallyWorn, initiallyWorn, !initiallyWorn].enumerated() {
                    let context = "size=\(size), initial wear=\(initiallyWorn), step=\(step), set worn=\(worn)"
                    let key = app.todayChange
                    XCTAssertTrue(model.canSetWorn(worn, for: outfit, on: day), context)
                    await model.setWorn(worn, for: outfit, on: day)
                    // The Today tab can consume its invalidation after the writer has returned.
                    if app.todayChange != key { await model.load() }
                    let revision = step + 1
                    let offsets = await transport.offsets[revision]
                    XCTAssertEqual(offsets, Array(stride(from: 0, to: size, by: 100)), context)
                    let methods = await transport.methods
                    XCTAssertEqual(methods.count, revision, context)
                    XCTAssertEqual(methods.last, worn ? "POST" : "DELETE", context)
                    XCTAssertEqual(model.wear.isWorn(outfit, deviceDay: day), worn, context)
                    XCTAssertEqual(wardrobe.items.count, size, context)
                    let item = try XCTUnwrap(wardrobe.item(TodayTransport.shirt))
                    XCTAssertEqual(item.wearCount, worn ? 9 : 8, context)
                    XCTAssertEqual(item.lastWorn, worn ? day : "2021-07-11", context)
                }
            }
        }
    }
}
