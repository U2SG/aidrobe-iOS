import AidrobeKit
import Foundation

/// One garment in a persisted outfit version.
struct BoardItem: Identifiable, Equatable {
    let slotID: String
    let itemID: String
    let role: String
    let name: String
    let imageURL: URL?
    var usesGeneratedCover: Bool = false

    var id: String { slotID }
}

extension ContextChip {
    var title: String {
        switch self {
        case .meeting: "今天有会"
        case .comfy: "想舒服一点"
        case .walk: "要走很多路"
        case .lowKey: "想低调一点"
        case .coldOffice: "办公室有点冷"
        case .stayIn: "不怎么出门"
        case .noSkirt: "不想穿裙子"
        }
    }
}

@MainActor
@Observable
final class TodayModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    private(set) var phase: Phase = .loading
    private(set) var today: Wire.TodayRecommendationResponse?
    private(set) var wear: OutfitWearStatus
    private(set) var feedbackByOutfit: [String: FeedbackKind] = [:]
    private var wearFeedbackOutfitIDs: Set<String> = []
    private(set) var favoriteOutfitIDs: Set<String> = []
    private(set) var changingFavorites: Set<String> = []
    private(set) var feedbackTags: [Wire.FeedbackTagResponse] = []
    private var appliedOverride: TodayOverrideSelection?
    var appliedChip: ContextChip? {
        if case let .chip(chip) = appliedOverride { return chip }
        return nil
    }
    var appliedText: String? {
        if case let .text(text) = appliedOverride { return text }
        return nil
    }
    private(set) var isRefreshing = false
    private(set) var isRevising = false
    private(set) var needsLatestVersion = false
    private(set) var revisedOutfitID: String?
    private(set) var generatedImages: [String: URL] = [:]
    private(set) var generatingOutfits: Set<String> = []
    private(set) var outfitImageIssues: [String: String] = [:]
    private(set) var outfitImageProgress: [String: String] = [:]
    var notice: String?

    func outfitImageProgressText(for outfitID: String) -> String {
        outfitImageProgress[outfitID] ?? "正在查询搭配图状态…"
    }

    private let api: APIClient
    private let wardrobe: WardrobeStore
    private let wornLedger = WornLedger()
    private let accountGeneration = AccountLocalData.generation
    private let onRevision: (Wire.StylingResponse) -> Void
    private let onFavoritesChange: () -> Void
    private let onWearChange: () -> Void
    private var loadID = UUID()
    private var mutationID = UUID()

    init(
        api: APIClient, wardrobe: WardrobeStore,
        onRevision: @escaping (Wire.StylingResponse) -> Void = { _ in },
        onFavoritesChange: @escaping () -> Void = {}, onWearChange: @escaping () -> Void = {},
        pendingWear: OutfitWearStatus.PendingActions = .init()
    ) {
        self.api = api
        self.wardrobe = wardrobe
        self.onRevision = onRevision
        self.onFavoritesChange = onFavoritesChange
        self.onWearChange = onWearChange
        self.wear = OutfitWearStatus(pending: pendingWear)
    }

    var outfits: [Wire.OutfitResponse] { today?.outfits ?? [] }
    var isReady: Bool { today?.status == "ready" && !outfits.isEmpty }
    var weather: Wire.WeatherContextResponse? {
        #if DEBUG
        if let staged = Self.stagedWeather { return staged }
        #endif
        return today?.context?.weather
    }

    #if DEBUG
    /// `-aidrobe.debug.weather "小雨,12,8.5,30,80,东北风"` — condition, °C, then optionally
    /// hour, wind km/h, humidity % and wind direction — stages a sky for screenshots
    /// when the backend has no weather provider.
    private static var staged: [Substring] {
        UserDefaults.standard.string(forKey: "aidrobe.debug.weather")?.split(separator: ",", omittingEmptySubsequences: false) ?? []
    }

    private static var stagedWeather: Wire.WeatherContextResponse? {
        let parts = staged
        guard parts.count >= 2, let temperature = Double(parts[1]) else { return nil }
        return Wire.WeatherContextResponse(
            temperatureC: temperature,
            feelsLikeC: temperature - 2,
            rainProbability: parts[0].contains("雨") ? 0.8 : 0.1,
            condition: String(parts[0]),
            humidity: parts.count > 4 ? Int(parts[4]) : nil,
            windDir: parts.count > 5 ? String(parts[5]) : nil,
            windSpeed: parts.count > 3 ? Double(parts[3]) : nil,
            locationName: "上海"
        )
    }
    #endif

    /// The light to lay over the page, when there is weather to show.
    var sky: WeatherVisual? {
        guard let weather else { return nil }
        #if DEBUG
        if Self.staged.count > 2, let hour = Double(Self.staged[2]) { return WeatherVisual(weather, hour: hour) }
        #endif
        return WeatherVisual(weather)
    }

    func load() async {
        guard !isRefreshing, !isRevising, accountGeneration == AccountLocalData.generation else { return }
        let requestID = UUID()
        loadID = requestID
        let mutation = mutationID
        if today == nil { phase = .loading }
        async let wardrobeDetails: Void = wardrobe.load()
        do {
            let today = try await api.send(Endpoints.today())
            guard !Task.isCancelled, loadID == requestID, mutationID == mutation,
                  accountGeneration == AccountLocalData.generation else { return }
            apply(today)
            phase = .loaded
        } catch {
            guard loadID == requestID, mutationID == mutation, accountGeneration == AccountLocalData.generation else { return }
            if Task.isCancelled { return }
            if today == nil { phase = .failed(userMessage(for: error)) }
            else if needsLatestVersion { notice = "没能读取最新搭配，请再试一次。已保存的版本仍然保留。" }
        }
        try? await loadFeedbackTags()
        await wardrobeDetails
    }

    /// Asks for a fresh set, optionally for a stated situation.
    func refresh(chip: ContextChip? = nil, text: String? = nil) async throws {
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        guard !isRefreshing, !isRevising else { return }
        let mutation = UUID()
        mutationID = mutation
        isRefreshing = true
        defer { isRefreshing = false }
        let result = try await api.send(Endpoints.refreshToday(chipID: chip?.id, text: text))
        guard mutationID == mutation, accountGeneration == AccountLocalData.generation else { return }
        apply(result, submittedChip: chip, submittedText: text)
    }

    static func refreshMessage(_ error: any Error) -> String {
        switch (error as? APIError)?.status {
        case 429: "今天重新搭配的次数用完了"
        case 422: "这次没能用上你的要求。可以换个说法，或选一个快捷选项。"
        default: userMessage(for: error)
        }
    }

    private func apply(
        _ today: Wire.TodayRecommendationResponse, submittedChip: ContextChip? = nil, submittedText: String? = nil
    ) {
        self.today = today
        appliedOverride = TodayOverrideSelection.applied(
            today.appliedContext, submittedChip: submittedChip, submittedText: submittedText
        )
        needsLatestVersion = false
        displayWear(today.outfits ?? [], date: today.recommendationDate,
                    surface: today.mode == "tomorrow" ? .tomorrowPreview : .today)
        favoriteOutfitIDs = Set(today.outfits?.filter { $0.isFavorited == true }.map(\.outfitId) ?? [])
    }

    /// Ask reuses the same outfit actions without manufacturing a Today response.
    func syncOutfit(_ outfit: Wire.OutfitResponse, recommendationDate: String? = nil) {
        syncFavorite(outfit)
        if today == nil { displayWear([outfit], date: recommendationDate) }
        needsLatestVersion = false
    }

    private func displayWear(_ outfits: [Wire.OutfitResponse], date: String?, surface: OutfitWearStatus.Surface = .adoptedOutfit) {
        wear.display(
            outfits, on: date, surface: surface, deviceDay: JournalDay.today,
            locallyWorn: date.map { wornLedger.outfits(on: $0) } ?? []
        )
    }

    func clearOutfitWear() {
        displayWear([], date: nil)
    }

    func syncFavorite(_ outfit: Wire.OutfitResponse) {
        if outfit.isFavorited == true { favoriteOutfitIDs.insert(outfit.outfitId) }
        else { favoriteOutfitIDs.remove(outfit.outfitId) }
    }

    func reloadAfterConflict() async -> Bool {
        await load()
        return !needsLatestVersion
    }

    // MARK: Board

    func isPreparingShare(for outfit: Wire.OutfitResponse) -> Bool {
        (wardrobe.isLoading || wardrobe.phase == .idle) && outfit.items.contains { wardrobe.item($0.itemId) == nil }
    }

    func boardItems(for outfit: Wire.OutfitResponse, useOriginalPhotoFallback: Bool = false) -> [BoardItem] {
        let order = ["outerwear", "top", "dress", "bottom", "shoes"]
        return outfit.items.map { slot -> BoardItem in
            let itemID = slot.itemId
            let item = wardrobe.item(itemID)
            let individualImage = item?.coverImageUrl.flatMap { cover in
                item?.cutoutStatus == "ready" || cover != item?.originalImageUrl ? URL(string: cover) : nil
            }
            let originalPhoto = useOriginalPhotoFallback ? item.flatMap(WardrobeStore.originalURL) : nil
            return BoardItem(
                slotID: slot.itemId,
                itemID: itemID,
                role: item?.category ?? slot.category ?? "accessory",
                name: item?.displayName ?? slot.title ?? "单品",
                imageURL: individualImage ?? originalPhoto,
                usesGeneratedCover: individualImage != nil && item?.cutoutStatus == "ready"
            )
        }
        // Dressing order, so the board and the list read top to toe.
        .sorted { (order.firstIndex(of: $0.role) ?? order.count) < (order.firstIndex(of: $1.role) ?? order.count) }
    }

    func loadGeneratedImage(for outfitID: String) async {
        guard generatingOutfits.insert(outfitID).inserted else { return }
        defer {
            generatingOutfits.remove(outfitID)
            outfitImageProgress.removeValue(forKey: outfitID)
        }
        do {
            let asset = try await api.send(Endpoints.generatedOutfitImage(outfitID))
            try await displayImage(asset, for: outfitID, reportFailure: false)
        } catch {
            // This lookup is optional. A first-time outfit has no generated asset.
        }
    }

    func generateImage(for outfit: Wire.OutfitResponse) async {
        let id = outfit.outfitId
        guard generatingOutfits.insert(id).inserted else { return }
        defer {
            generatingOutfits.remove(id)
            outfitImageProgress.removeValue(forKey: id)
        }
        outfitImageIssues[id] = nil
        outfitImageProgress[id] = "正在提交生成请求…"
        do {
            let asset = try await api.send(Endpoints.generateOutfitImage(id))
            try await displayImage(asset, for: id, reportFailure: true)
        } catch {
            if Task.isCancelled { return }
            if (error as? APIError)?.reason == "missing_garment_reference" {
                outfitImageIssues[id] = userMessage(for: error)
                return
            }
            if (error as? APIError)?.status == 429 {
                notice = "今天的整套图生成次数已用完"
                return
            }
            notice = (error as? APIError)?.isFeatureDisabled == true
                ? "当前服务还没有开启搭配生图"
                : userMessage(for: error)
        }
    }

    private func displayImage(
        _ firstAsset: Wire.OutfitVisualAssetResponse, for outfitID: String, reportFailure: Bool
    ) async throws {
        var asset = firstAsset
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(230))
        while clock.now < deadline {
            guard !Task.isCancelled, accountGeneration == AccountLocalData.generation else { throw CancellationError() }
            switch asset.generationStatus {
            case "completed":
                if let image = asset.imageUrl.flatMap(URL.init(string:)) {
                    generatedImages[outfitID] = image
                    outfitImageIssues[outfitID] = nil
                } else if reportFailure {
                    notice = "这套搭配图暂时打不开"
                }
                return
            case "rejected_by_quality_gate":
                outfitImageIssues[outfitID] = "整套图未能通过原照比对"
                return
            case "failed":
                outfitImageIssues[outfitID] = asset.errorCode == "image_provider_auth_failed"
                    ? "生图服务授权异常，暂时无法生成。你的搭配仍然保留，服务恢复后可以重试。"
                    : "整套图生成失败，原搭配仍然保留"
                return
            case "queued":
                outfitImageProgress[outfitID] = "正在排队，可先查看单品"
            case "quality_check":
                outfitImageProgress[outfitID] = "正在核对生成图与原照"
            case "processing":
                outfitImageProgress[outfitID] = "正在生成并核对整套图，可先继续聊天"
            default:
                outfitImageProgress[outfitID] = "正在查询搭配图状态…"
            }
            try await clock.sleep(for: .seconds(3))
            asset = try await api.send(Endpoints.outfitVisual(asset.assetId))
        }
        outfitImageIssues[outfitID] = "搭配图还在处理中，稍后打开即可查看"
        if reportFailure { notice = "搭配图还在生成，稍后可以再打开" }
    }

    func replacements(for slot: BoardItem, in outfit: Wire.OutfitResponse) async throws -> [Wire.ReplacementCandidateResponse] {
        try await api.send(Endpoints.replacements(outfitID: outfit.outfitId, itemID: slot.slotID)).replacements
            .filter { $0.itemId != slot.itemID }
    }

    /// The server creates a complete new outfit version, including its Today
    /// association. No local replacement can get ahead of that saved result.
    func swap(
        _ slot: BoardItem, to itemID: String, in outfit: Wire.OutfitResponse, requestID: String,
        swapReason: Wire.ReviseOutfitRequest.SwapReasonPayload?
    ) async throws -> Wire.StylingResponse {
        guard !isRevising, !isRefreshing, !needsLatestVersion else { throw CancellationError() }
        let mutation = UUID()
        mutationID = mutation
        isRevising = true
        defer { isRevising = false }
        let revised: Wire.StylingResponse
        do {
            revised = try await api.send(Endpoints.reviseOutfit(
                outfitID: outfit.outfitId, itemID: slot.itemID, replacementItemID: itemID,
                requestID: requestID, swapReason: swapReason
            ))
        } catch {
            if accountGeneration == AccountLocalData.generation, (error as? APIError)?.status == 409 {
                needsLatestVersion = true
            }
            throw error
        }
        guard mutationID == mutation, accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        if revised.status == .adopted, var current = today {
            // A same-day piece swap keeps the original daily's applied context.
            current.outfits = [revised.outfit]
            current.recommendationId = revised.recommendationId
            current.revision = revised.recommendationRevision
            if let day = revised.recommendationDate { current.recommendationDate = day }
            apply(current, submittedChip: appliedChip, submittedText: appliedText)
        }
        syncOutfit(revised.outfit, recommendationDate: revised.recommendationDate)
        revisedOutfitID = revised.outfit.outfitId
        onRevision(revised)
        return revised
    }

    // MARK: Actions

    func canSetWorn(_ worn: Bool, for outfitID: String, on displayedDay: String?) -> Bool {
        !isRefreshing && !isRevising && !needsLatestVersion && accountGeneration == AccountLocalData.generation
            && wear.canSetWorn(worn, for: outfitID, displayedDay: displayedDay, deviceDay: JournalDay.today)
    }

    func setWorn(_ worn: Bool, for outfitID: String, on displayedDay: String?) async {
        guard canSetWorn(worn, for: outfitID, on: displayedDay),
              let action = wear.begin(outfitID, displayedDay: displayedDay, deviceDay: JournalDay.today, worn: worn)
        else { return }
        do {
            let success: Bool
            let wornDate: String?
            if worn {
                let receipt = try await api.send(Endpoints.markWorn(outfitID: action.outfitID))
                (success, wornDate) = (receipt.success, receipt.wornDate)
            } else {
                let receipt = try await api.send(Endpoints.undoWear(outfitID: action.outfitID, wornDate: action.day))
                (success, wornDate) = (receipt.success, receipt.wornDate)
            }
            guard accountGeneration == AccountLocalData.generation else { return }
            let day = wear.finish(action, success: success, wornDate: wornDate, deviceDay: JournalDay.today)
            guard success else {
                if wear.displays(action, deviceDay: JournalDay.today) { notice = "没能更新穿着记录，请再试一次" }
                return
            }
            if let day { wornLedger.setWorn(worn, for: action.outfitID, on: day) }
            loadID = UUID()
            onWearChange()
            await wardrobe.load()
        } catch {
            guard accountGeneration == AccountLocalData.generation else { return }
            _ = wear.finish(action, receipt: nil, deviceDay: JournalDay.today)
            guard !Task.isCancelled, wear.displays(action, deviceDay: JournalDay.today) else { return }
            notice = userMessage(for: error)
        }
    }

    @discardableResult
    func toggleFavorite(_ outfit: Wire.OutfitResponse) async -> Bool {
        guard changingFavorites.insert(outfit.outfitId).inserted else { return false }
        defer { changingFavorites.remove(outfit.outfitId) }
        let favorite = !favoriteOutfitIDs.contains(outfit.outfitId)
        do {
            _ = try await api.send(Endpoints.setFavorite(favorite, outfitID: outfit.outfitId))
            guard accountGeneration == AccountLocalData.generation else { return false }
            if favorite { favoriteOutfitIDs.insert(outfit.outfitId) } else { favoriteOutfitIDs.remove(outfit.outfitId) }
            onFavoritesChange()
            return true
        } catch {
            notice = userMessage(for: error)
            return false
        }
    }

    func sendFeedback(_ kind: FeedbackKind, tags: [String], for outfit: Wire.OutfitResponse) async -> Bool {
        do {
            _ = try await api.send(Endpoints.feedback(outfitID: outfit.outfitId, type: kind, reasonTags: tags))
            guard accountGeneration == AccountLocalData.generation else { return false }
            feedbackByOutfit[outfit.outfitId] = kind
            notice = "记下了，下次搭配会参考"
            return true
        } catch {
            notice = userMessage(for: error)
            return false
        }
    }

    func loadFeedbackTags() async throws {
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        guard feedbackTags.isEmpty else { return }
        let loaded = try await api.send(Endpoints.feedbackTags())
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        feedbackTags = loaded.tags
    }

    func hasWearFeedback(outfitID: String) -> Bool {
        wearFeedbackOutfitIDs.contains(outfitID)
    }

    @discardableResult
    func loadWearFeedback(outfitID: String) async throws -> Wire.WearFeedbackRecord? {
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        let snapshot = try await api.send(Endpoints.wearFeedback(outfitID: outfitID))
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        if snapshot.feedback != nil { wearFeedbackOutfitIDs.insert(outfitID) }
        return snapshot.feedback
    }

    func saveWearFeedback(outfitID: String, feedback: Wire.WearFeedbackRecord) async throws {
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        let snapshot = try await api.send(Endpoints.saveWearFeedback(outfitID: outfitID, feedback: feedback))
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        if snapshot.feedback != nil { wearFeedbackOutfitIDs.insert(outfitID) }
        notice = "已记下这版的穿着感受"
    }
}

/// Compatibility for responses from servers that omit the dated outfit wear state.
@MainActor
private struct WornLedger {
    private static let key = AccountLocalData.wornTodayKey

    func outfits(on day: String) -> Set<String> {
        let stored = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [String]]
        return Set(stored?[day] ?? [])
    }

    func setWorn(_ worn: Bool, for outfitID: String, on day: String) {
        var stored = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
        // Keep the newest action day even when an older request finishes later.
        if let latest = stored.keys.max(), latest > day { return }
        var ids = Set(stored[day] ?? [])
        if worn { ids.insert(outfitID) } else { ids.remove(outfitID) }
        stored = [day: Array(ids)]
        UserDefaults.standard.set(stored, forKey: Self.key)
    }
}
