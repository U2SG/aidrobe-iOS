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
    private var failsWardrobeLoads = false
    private(set) var firstPageRequests = 0
    private let day: String
    private let holdRecommendation: Bool
    private let imageFailureCode: String?
    private(set) var imageRequests = 0

    init(day: String, holdRecommendation: Bool = false, imageFailureCode: String? = nil) {
        self.day = day
        self.holdRecommendation = holdRecommendation
        self.imageFailureCode = imageFailureCode
    }

    func releasePages() {
        released = true
        for page in pages { page.resume() }
        pages.removeAll()
    }

    func failWardrobeLoads() {
        failsWardrobeLoads = true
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
            if failsWardrobeLoads { throw URLError(.notConnectedToInternet) }
            let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "offset" })?.value
            if offset == "0" {
                firstPageRequests += 1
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
        case "/v1/outfits/\(Self.outfit)/share-asset":
            guard let imageFailureCode else { throw URLError(.unsupportedURL) }
            imageRequests += 1
            body = """
                {"asset_id":"30000000-0000-4000-8000-000000000001",
                 "generation_status":"failed","error_code":"\(imageFailureCode)"}
                """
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

    @MainActor func testImageAuthorizationFailureStopsLoadingAndPreservesOutfit() async {
        let transport = TodayTransport(day: JournalDay.today, imageFailureCode: "image_provider_auth_failed")
        let (model, _) = makeModel(using: transport)
        let id = TodayTransport.outfit
        await model.loadGeneratedImage(for: id)
        XCTAssertFalse(model.generatingOutfits.contains(id))
        XCTAssertNil(model.outfitImageProgress[id])
        XCTAssertNil(model.generatedImages[id])
        XCTAssertTrue(model.outfitImageIssues[id]?.contains("授权异常") == true)
        XCTAssertTrue(model.outfitImageIssues[id]?.contains("搭配仍然保留") == true)
        let requests = await transport.imageRequests
        XCTAssertEqual(requests, 1)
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

    @MainActor func testConcurrentWardrobeLoadsShareTheSameRequest() async {
        let transport = TodayTransport(day: JournalDay.today)
        addTeardownBlock { await transport.releasePages() }
        let (_, wardrobe) = makeModel(using: transport)
        let first = Task { await wardrobe.load() }
        guard await XCTWaiter.fulfillment(of: [transport.secondPage], timeout: 10) == .completed else {
            XCTFail("The first wardrobe load did not reach the held page")
            return
        }

        let secondStarted = XCTestExpectation(description: "concurrent wardrobe load invoked")
        let second = Task {
            secondStarted.fulfill()
            await wardrobe.load()
            XCTAssertEqual(wardrobe.phase, .loaded)
        }
        let waiting = await XCTWaiter.fulfillment(of: [secondStarted], timeout: 10)
        XCTAssertEqual(waiting, .completed)
        await transport.releasePages()
        await first.value
        await second.value

        let firstPageRequests = await transport.firstPageRequests
        XCTAssertEqual(firstPageRequests, 1)
        XCTAssertEqual(wardrobe.items.count, 2)
    }

    @MainActor func testWardrobeReloadFailureKeepsLoadedItems() async {
        let transport = TodayTransport(day: JournalDay.today)
        await transport.releasePages()
        let (_, wardrobe) = makeModel(using: transport)
        await wardrobe.load()
        let items = wardrobe.items.map(\.itemId)
        XCTAssertEqual(items.count, 2)

        await transport.failWardrobeLoads()
        await wardrobe.load()

        XCTAssertEqual(wardrobe.phase, .loaded)
        XCTAssertEqual(wardrobe.items.map(\.itemId), items)
    }
    func testMemoryCopyExplainsEvidenceAndSupportsLegacyBackendPayloads() throws {
        let current = try JSONCoding.decoder.decode(Wire.MemoryItemResponse.self, from: Data("""
        {
          "id":"90000000-0000-0000-0000-000000000001",
          "type":"style","label":"红色","display_text":"不喜欢红色","polarity":"negative",
          "source":"feedback","confidence":"low","confidence_score":0.32,"evidence_count":4,
          "last_observed_at":"2026-12-10T08:00:00Z","created_at":"2026-12-10T08:00:00Z",
          "scope":{},"scope_text":"通勤","expires_at":"2026-12-24T08:00:00Z"
        }
        """.utf8))
        XCTAssertEqual(MemoryCopy.sentence(for: current), "不喜欢红色")
        XCTAssertEqual(MemoryCopy.scope(for: current), "通勤")
        XCTAssertEqual(
            MemoryCopy.correctionSuccess(for: current),
            "已纠正，不会再仅凭行为推断这项全局偏好"
        )
        XCTAssertEqual(MemoryCopy.evidenceStrength(for: current), "初步")
        XCTAssertEqual(MemoryCopy.evidence(for: current), "4 次反馈")
        XCTAssertEqual(MemoryCopy.provenance(for: current), "来自你的反馈")
        XCTAssertEqual(MemoryCopy.polarityGroup(for: current), .negative)
        XCTAssertTrue(MemoryCopy.observation(for: current).hasPrefix("最近记录 "))
        XCTAssertTrue(MemoryCopy.validity(for: current).hasPrefix("自动过期 "))

        let explicit = try JSONCoding.decoder.decode(Wire.MemoryItemResponse.self, from: Data("""
        {
          "id":"90000000-0000-0000-0000-000000000003",
          "type":"color","label":"蓝色","display_text":"喜欢蓝色","polarity":"positive",
          "source":"explicit","confidence":"high","confidence_score":0.8,"evidence_count":1,
          "last_observed_at":"2026-12-10T08:00:00Z","created_at":"2026-12-10T08:00:00Z"
        }
        """.utf8))
        XCTAssertEqual(MemoryCopy.evidenceStrength(for: explicit), "较强")
        XCTAssertEqual(MemoryCopy.evidence(for: explicit), "1 次明确表达")
        XCTAssertEqual(MemoryCopy.provenance(for: explicit), "你明确告诉过衣然")
        XCTAssertEqual(MemoryCopy.polarityGroup(for: explicit), .positive)

        let legacy = try JSONCoding.decoder.decode(Wire.MemoryItemResponse.self, from: Data("""
        {
          "id":"90000000-0000-0000-0000-000000000002",
          "type":"color","label":"深色","display_text":"偏好深色","polarity":"like",
          "source":"explicit","confidence":"high","created_at":"2026-12-10T08:00:00Z"
        }
        """.utf8))
        XCTAssertEqual(MemoryCopy.evidenceStrength(for: legacy), "较强")
        XCTAssertEqual(MemoryCopy.evidence(for: legacy), "历史依据暂不可用")
        XCTAssertEqual(MemoryCopy.polarityGroup(for: legacy), .positive)

        let legacyDislike = try JSONCoding.decoder.decode(Wire.MemoryItemResponse.self, from: Data("""
        {
          "id":"90000000-0000-0000-0000-000000000004",
          "type":"color","label":"红色","display_text":"不喜欢红色","polarity":"dislike",
          "source":"feedback","confidence":"low","created_at":"2026-12-10T08:00:00Z"
        }
        """.utf8))
        XCTAssertEqual(MemoryCopy.polarityGroup(for: legacyDislike), .negative)
        XCTAssertTrue(MemoryCopy.observation(for: legacy).hasPrefix("记录于 "))
        XCTAssertEqual(MemoryCopy.validity(for: legacy), "长期保留 · 可随时删除")

        let inferred = try JSONCoding.decoder.decode(Wire.MemoryItemResponse.self, from: Data("""
        {
          "id":"90000000-0000-0000-0000-000000000005",
          "type":"style","label":"极简","display_text":"偏好极简风格","polarity":"positive",
          "source":"inferred","confidence":"medium","confidence_score":0.42,"evidence_count":5,
          "last_observed_at":"2026-12-10T08:00:00Z","created_at":"2026-12-10T08:00:00Z"
        }
        """.utf8))
        XCTAssertEqual(MemoryCopy.evidenceStrength(for: inferred), "中等")
        XCTAssertEqual(MemoryCopy.evidence(for: inferred), "5 条历史记录")
        XCTAssertEqual(MemoryCopy.provenance(for: inferred), "从历史记录推断")

        let scoped = try JSONCoding.decoder.decode(Wire.MemoryItemResponse.self, from: Data("""
        {
          "id":"90000000-0000-0000-0000-000000000007",
          "type":"color","label":"红色","display_text":"工作场合避免红色","polarity":"negative",
          "source":"explicit","confidence":"high","created_at":"2026-12-10T08:00:00Z",
          "scope":{"scene":"commute"},"scope_text":"通勤"
        }
        """.utf8))
        XCTAssertEqual(
            MemoryCopy.correctionSuccess(for: scoped),
            "已纠正，这条场景记忆已移除"
        )

        let unknown = try JSONCoding.decoder.decode(Wire.MemoryItemResponse.self, from: Data("""
        {
          "id":"90000000-0000-0000-0000-000000000006",
          "type":"style","label":"未知","display_text":"已记录的偏好","polarity":"neutral",
          "source":"other","confidence":"low","created_at":"2026-12-10T08:00:00Z"
        }
        """.utf8))
        XCTAssertEqual(MemoryCopy.provenance(for: unknown), "来源暂不可用")
        XCTAssertEqual(MemoryCopy.validity(for: unknown), "有效期暂不可用")
    }

}
