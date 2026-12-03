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

/// A response takes its snapshot at request arrival and can be delivered after a later write or sign-out.
private actor WearResponseGate {
    let arrived = XCTestExpectation(description: "held response reached transport")
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func hold() async {
        guard !released, waiter == nil else { return }
        await withCheckedContinuation {
            waiter = $0
            arrived.fulfill()
        }
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

/// The transport counts the actual wardrobe requests by server revision. Returning a value
/// different from the previous count ± 1 makes an optimistic local adjustment observable.
private actor WearPaginationTransport: HTTPTransport {
    enum Response: Hashable, Sendable { case page(Int, Int), receipt, today(Int), history }
    static let secondShirt = "40000000-0000-4000-8000-000000000002"
    static let secondOutfit = "40000000-0000-4000-8000-000000000001"
    private let hasHistory: Bool
    private let gates: [Response: WearResponseGate]
    private(set) var secondAccountOffsets: [Int] = []
    let size: Int
    let day: String
    private var worn: Bool
    private var revision = 0
    private var failingOffset: Int?
    private(set) var offsets: [Int: [Int]] = [:]
    private(set) var methods: [String] = []

    init(size: Int, day: String, initiallyWorn: Bool, hasHistory: Bool = true, gates: [Response: WearResponseGate] = [:]) {
        self.hasHistory = hasHistory
        self.gates = gates
        self.size = size
        self.day = day
        self.worn = initiallyWorn
    }

    func failNextPage(at offset: Int) {
        failingOffset = offset
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let secondAccount = request.value(forHTTPHeaderField: "Authorization") == "Bearer account-B"
        let outfit = secondAccount ? Self.secondOutfit : TodayTransport.outfit
        let shirt = secondAccount ? Self.secondShirt : TodayTransport.shirt
        let body: String
        var gate: WearResponseGate?
        switch url.path {
        case "/v1/recommendations/today":
            gate = gates[.today(revision)]
            body = """
                {"recommendation_date":"\(day)","status":"ready","outfits":[{
                 "outfit_id":"\(outfit)","type":"safe","title":"Outfit","reason":"Ready",
                 "wear_state":{"worn_date":"\(day)","is_worn":\(secondAccount ? false : worn)},
                 "items":[{"item_id":"\(shirt)","title":"Shirt","category":"top"}]}]}
                """
        case "/v1/ask/history":
            gate = gates[.history]
            body = "[]"
        case "/v1/recommendations/feedback-tags":
            body = #"{"tags":[]}"#
        case "/v1/recommendations/outfits/\(outfit)/wear":
            let method = try XCTUnwrap(request.httpMethod)
            XCTAssertEqual(method, worn ? "DELETE" : "POST")
            if method == "DELETE" { XCTAssertEqual(query.first { $0.name == "worn_date" }?.value, day) }
            methods.append(method)
            worn = method == "POST"
            revision += 1
            gate = gates[.receipt]
            body = #"{"success":true,"worn_date":"\#(day)","removed":true}"#
        case "/v1/wardrobe-items":
            let offset = try XCTUnwrap(query.first { $0.name == "offset" }?.value.flatMap(Int.init))
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "100")
            let size = secondAccount ? 1 : self.size
            guard (0..<size).contains(offset) else { throw URLError(.badURL) }
            if secondAccount {
                secondAccountOffsets.append(offset)
            } else {
                offsets[revision, default: []].append(offset)
                if failingOffset == offset {
                    failingOffset = nil
                    throw URLError(.networkConnectionLost)
                }
                gate = gates[.page(revision, offset)]
            }
            let items = (offset..<min(offset + 100, size)).map { index in
                let target = index == size - 1
                let id = target ? shirt : String(format: "30000000-0000-4000-8000-%012d", index)
                let serverHistory = revision == 0 ? 3 : 8
                let outfitWears = (hasHistory ? serverHistory : 0) + (worn ? 1 : 0)
                let count = secondAccount ? 72 : (target ? outfitWears : 2)
                let date = target && worn && !secondAccount ? day : "2021-07-11"
                let lastWorn = target && !secondAccount && !hasHistory && !worn ? "null" : "\"\(date)\""
                return """
                    {"item_id":"\(id)","title":"Shirt","display_name":"Shirt","category":"top","color_main":"white",
                     "fit_status":"unknown","status":"wearable","wear_count":\(count),"last_worn":\(lastWorn)}
                    """
            }
            body = #"{"items":[\#(items.joined(separator: ","))],"limit":100,"offset":\#(offset),"total":\#(size)}"#
        default:
            throw URLError(.unsupportedURL)
        }
        if !secondAccount { await gate?.hold() }
        let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), http)
    }
}

extension TodayReadinessTests {
    @MainActor private func wearApp(_ transport: WearPaginationTransport) -> AppModel {
        let environment = AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "test")
        return AppModel(environment: environment, tokens: TokenStore(store: InMemorySecureStore()), transport: transport)
    }

    @MainActor private func today(in app: AppModel) -> TodayModel {
        TodayModel(api: app.api, wardrobe: app.wardrobe, onWearChange: app.wearDidChange, pendingWear: app.pendingWear)
    }

    @MainActor func testEverySuccessfulWearChangeLoadsExactlyOneAuthoritativeWardrobe() async throws {
        let day = JournalDay.today
        for size in [1, 100, 101, 201] {
            for (initiallyWorn, hasHistory) in [(false, false), (true, false), (false, true), (true, true)] {
                let transport = WearPaginationTransport(size: size, day: day, initiallyWorn: initiallyWorn, hasHistory: hasHistory)
                let app = wearApp(transport)
                let model = today(in: app)
                let wardrobe = app.wardrobe
                await model.load()
                let outfit = try XCTUnwrap(model.outfits.first?.outfitId)
                for (step, worn) in [!initiallyWorn, initiallyWorn, !initiallyWorn].enumerated() {
                    let context = "size=\(size), initial wear=\(initiallyWorn), history=\(hasHistory), step=\(step), set worn=\(worn)"
                    let key = app.todayChange.id
                    XCTAssertTrue(model.canSetWorn(worn, for: outfit, on: day), context)
                    await model.setWorn(worn, for: outfit, on: day)
                    // The Today tab can consume its invalidation after the writer has returned.
                    XCTAssertNotEqual(app.todayChange.id, key, context)
                    await model.load(for: app.todayChange)
                    let revision = step + 1
                    let offsets = await transport.offsets[revision]
                    XCTAssertEqual(offsets, Array(stride(from: 0, to: size, by: 100)), context)
                    let methods = await transport.methods
                    XCTAssertEqual(methods.count, revision, context)
                    XCTAssertEqual(methods.last, worn ? "POST" : "DELETE", context)
                    XCTAssertEqual(model.wear.isWorn(outfit, deviceDay: day), worn, context)
                    XCTAssertEqual(wardrobe.items.count, size, context)
                    let item = try XCTUnwrap(wardrobe.item(TodayTransport.shirt))
                    XCTAssertEqual(item.wearCount, (hasHistory ? 8 : 0) + (worn ? 1 : 0), context)
                    XCTAssertEqual(item.lastWorn, worn ? day : (hasHistory ? "2021-07-11" : nil), context)
                    XCTAssertTrue(wardrobe.items.filter { $0.itemId != item.itemId }.allSatisfy {
                        $0.wearCount == 2 && $0.lastWorn == "2021-07-11"
                    }, context)
                }
            }
        }
    }
}

extension TodayReadinessTests {
    @MainActor func testTodayAndAskJoinOnePostWriteReadWhileThePreWriteTailIsHeld() async throws {
        let day = JournalDay.today
        for worn in [true, false] {
            let oldTail = WearResponseGate(), newTail = WearResponseGate()
            let todayReload = WearResponseGate(), askReload = WearResponseGate()
            let gates: [WearPaginationTransport.Response: WearResponseGate] = [
                .page(0, 100): oldTail, .page(1, 100): newTail, .today(1): todayReload, .history: askReload,
            ]
            addTeardownBlock { for gate in gates.values { await gate.release() } }
            let transport = WearPaginationTransport(size: 101, day: day, initiallyWorn: !worn, gates: gates)
            let app = wearApp(transport)
            let model = today(in: app)
            let ask = AskModel(api: app.api, wardrobe: app.wardrobe, onWearChange: app.wearDidChange, pendingWear: app.pendingWear)
            let published = XCTestExpectation(description: "initial outfit is actionable before its wardrobe completes")
            withObservationTracking { _ = model.today } onChange: { published.fulfill() }
            let initial = Task { await model.load() }
            guard await XCTWaiter.fulfillment(of: [oldTail.arrived, published], timeout: 10) == .completed else {
                XCTFail("Initial Today and the pending wardrobe must overlap")
                return
            }
            let visible = try XCTUnwrap(model.outfits.first)
            let outfit = visible.outfitId
            ask.outfitActions.syncOutfit(visible, recommendationDate: day)
            let source = worn ? model : ask.outfitActions
            let write = Task { await source.setWorn(worn, for: outfit, on: day) }
            guard await XCTWaiter.fulfillment(of: [newTail.arrived], timeout: 10) == .completed else {
                XCTFail("Expected a post-write wardrobe request")
                return
            }
            XCTAssertTrue(app.wardrobe.items.isEmpty)
            initial.cancel() // SwiftUI cancels the previous task when todayChange changes.
            let todayRead = Task { await model.load(for: app.todayChange) }
            let askRead = Task { await ask.load(for: app.stylingChange) }
            let readers = await XCTWaiter.fulfillment(of: [todayReload.arrived, askReload.arrived], timeout: 10)
            XCTAssertEqual(readers, .completed, "Both tabs should still refresh their own content")
            await todayReload.release()
            await askReload.release()
            await newTail.release()
            await write.value
            await todayRead.value
            await askRead.value
            // Even a transport that delivers the cancelled pre-write snapshot last cannot undo the write.
            await oldTail.release()
            await initial.value
            let offsets = await transport.offsets
            XCTAssertEqual(offsets, [0: [0, 100], 1: [0, 100]])
            XCTAssertEqual(app.wardrobe.items.count, 101)
            let item = try XCTUnwrap(app.wardrobe.item(TodayTransport.shirt))
            XCTAssertEqual(item.wearCount, worn ? 9 : 8)
            XCTAssertEqual(item.lastWorn, worn ? day : "2021-07-11")
            XCTAssertEqual(model.wear.isWorn(outfit, deviceDay: day), worn)
        }
    }

    @MainActor func testAccountSwitchDuringWearReceiptOrPostWriteTailCannotAffectNewAccount() async throws {
        let day = JournalDay.today
        for point in [WearPaginationTransport.Response.receipt, .page(1, 100)] {
            for worn in [true, false] {
                let blocked = WearResponseGate()
                addTeardownBlock { await blocked.release() }
                let transport = WearPaginationTransport(size: 101, day: day, initiallyWorn: !worn, gates: [point: blocked])
                let app = wearApp(transport)
                app.tokens.save(.init(accessToken: "account-A", refreshToken: nil))
                let old = today(in: app)
                await old.load()
                let outfit = try XCTUnwrap(old.outfits.first?.outfitId)
                let write = Task { await old.setWorn(worn, for: outfit, on: day) }
                guard await XCTWaiter.fulfillment(of: [blocked.arrived], timeout: 10) == .completed else {
                    XCTFail("Old account did not reach \(point) during setWorn(\(worn))")
                    return
                }
                app.signOut()
                app.tokens.save(.init(accessToken: "account-B", refreshToken: nil))
                let fresh = today(in: app)
                await fresh.load(for: app.todayChange)
                XCTAssertEqual(fresh.outfits.first?.outfitId, WearPaginationTransport.secondOutfit)
                XCTAssertEqual(app.wardrobe.items.map(\.itemId), [WearPaginationTransport.secondShirt])
                let key = app.todayChange.id
                await blocked.release()
                await write.value
                XCTAssertEqual(app.todayChange.id, key, "Old receipt must not trigger a reload in the new account")
                let newAccountPages = await transport.secondAccountOffsets
                XCTAssertEqual(newAccountPages, [0], "Only the new account's initial wardrobe should load")
                XCTAssertEqual(app.wardrobe.items.map(\.itemId), [WearPaginationTransport.secondShirt])
                XCTAssertEqual(app.wardrobe.items.first?.wearCount, 72)
                XCTAssertEqual(app.wardrobe.items.first?.lastWorn, "2021-07-11")
                XCTAssertFalse(fresh.wear.isWorn(WearPaginationTransport.secondOutfit, deviceDay: day))
            }
        }
    }
}

extension TodayReadinessTests {
    @MainActor func testAccountSwitchBeforeScheduledPostWriteReadDoesNotFetchWithNewCredentials() async throws {
        let day = JournalDay.today
        for worn in [true, false] {
            let transport = WearPaginationTransport(size: 1, day: day, initiallyWorn: !worn)
            let app = wearApp(transport)
            app.tokens.save(.init(accessToken: "account-A", refreshToken: nil))
            // Stay on MainActor across the notification and sign-out. The newly created
            // pagination task can first run only after B has become the current account.
            let old = TodayModel(api: app.api, wardrobe: app.wardrobe, onWearChange: { read in
                app.wearDidChange(read)
                app.signOut()
                app.tokens.save(.init(accessToken: "account-B", refreshToken: nil))
            }, pendingWear: app.pendingWear)
            await old.load()
            let outfit = try XCTUnwrap(old.outfits.first?.outfitId)
            await old.setWorn(worn, for: outfit, on: day)
            XCTAssertEqual(app.tokens.tokens?.accessToken, "account-B")
            let prematureReads = await transport.secondAccountOffsets
            XCTAssertTrue(prematureReads.isEmpty, "The completed write belongs to A")
            let fresh = today(in: app)
            await fresh.load(for: app.todayChange)
            let newAccountPages = await transport.secondAccountOffsets
            XCTAssertEqual(newAccountPages, [0])
            XCTAssertEqual(app.wardrobe.items.map(\.itemId), [WearPaginationTransport.secondShirt])
        }
    }
}

extension TodayReadinessTests {
    @MainActor func testCancellingWardrobeTabLoadCannotReplaceThePostWriteRead() async throws {
        let day = JournalDay.today
        for worn in [true, false] {
            let tail = WearResponseGate()
            addTeardownBlock { await tail.release() }
            let transport = WearPaginationTransport(size: 101, day: day, initiallyWorn: !worn, gates: [.page(1, 100): tail])
            let app = wearApp(transport)
            let model = today(in: app)
            await model.load()
            let outfit = try XCTUnwrap(model.outfits.first?.outfitId)
            let write = Task { await model.setWorn(worn, for: outfit, on: day) }
            guard await XCTWaiter.fulfillment(of: [tail.arrived], timeout: 10) == .completed else {
                XCTFail("Expected the last post-write page")
                return
            }
            let enteringTab = XCTestExpectation(description: "Wardrobe tab starts its ordinary load")
            let tab = Task { @MainActor in
                enteringTab.fulfill()
                await app.wardrobe.load()
            }
            // Both tasks run on MainActor. The test regains it after the tab has
            // entered load() and suspended, while the writer still waits for its tail.
            let entered = await XCTWaiter.fulfillment(of: [enteringTab], timeout: 10)
            XCTAssertEqual(entered, .completed)
            tab.cancel()
            await tail.release()
            await tab.value
            await write.value
            let reads = await transport.offsets[1]
            XCTAssertEqual(reads, [0, 100])
            XCTAssertEqual(app.wardrobe.phase, .loaded)
            let item = try XCTUnwrap(app.wardrobe.item(TodayTransport.shirt))
            XCTAssertEqual(item.wearCount, worn ? 9 : 8)
            XCTAssertEqual(item.lastWorn, worn ? day : "2021-07-11")
        }
    }

    @MainActor func testFailedPostWriteTailWithCachedItemsCanRetryWithoutWritingAgain() async throws {
        let day = JournalDay.today
        for worn in [true, false] {
            let transport = WearPaginationTransport(size: 101, day: day, initiallyWorn: !worn)
            let app = wearApp(transport)
            let model = today(in: app)
            await model.load()
            let outfit = try XCTUnwrap(model.outfits.first?.outfitId)
            let cached = try XCTUnwrap(app.wardrobe.item(TodayTransport.shirt))
            await transport.failNextPage(at: 100)
            await model.setWorn(worn, for: outfit, on: day)
            XCTAssertEqual(model.wear.isWorn(outfit, deviceDay: day), worn)
            if case let .failed(message) = app.wardrobe.phase {
                XCTAssertFalse(message.isEmpty)
            } else {
                XCTFail("The wardrobe must surface the failed refresh even with a complete old snapshot")
            }
            let kept = try XCTUnwrap(app.wardrobe.item(TodayTransport.shirt))
            XCTAssertEqual(kept.wearCount, cached.wearCount)
            XCTAssertEqual(kept.lastWorn, cached.lastWorn)
            await app.wardrobe.reload()
            XCTAssertEqual(app.wardrobe.phase, .loaded)
            let item = try XCTUnwrap(app.wardrobe.item(TodayTransport.shirt))
            XCTAssertEqual(item.wearCount, worn ? 9 : 8)
            XCTAssertEqual(item.lastWorn, worn ? day : "2021-07-11")
            let reads = await transport.offsets[1]
            let writes = await transport.methods
            XCTAssertEqual(reads, [0, 100, 0, 100])
            XCTAssertEqual(writes, [worn ? "POST" : "DELETE"])
        }
    }
}
