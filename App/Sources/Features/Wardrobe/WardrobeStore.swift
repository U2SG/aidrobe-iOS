import AidrobeKit
import Foundation

/// The user's garments, shared by every screen so an edit in one place shows
/// everywhere. Recommendation payloads carry only item ids; names and pictures
/// come from here.
@MainActor
@Observable
final class WardrobeStore {
    enum Phase: Equatable {
        case idle, loading, loaded
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var items: [Wire.WardrobeItemResponse] = []

    var hasPendingProductImages: Bool {
        items.contains { $0.cutoutStatus == "queued" }
    }

    /// Pieces that suit the season now (untagged ones count), as the backend picks them.
    var inSeasonCount: Int {
        let season = Season.current()
        return items.count { Season.contains($0.seasonTags, season) }
    }

    private let api: APIClient
    private static let pageSize = 100
    private var loadID: UUID?
    @ObservationIgnored private var wearRead: (id: UUID, generation: UUID, task: Task<Void, Never>)?

    private var currentWearRead: Task<Void, Never>? {
        guard let wearRead, wearRead.generation == AccountLocalData.generation else { return nil }
        return wearRead.task
    }

    var isLoading: Bool { loadID != nil }

    init(api: APIClient) {
        self.api = api
    }

    func item(_ id: String) -> Wire.WardrobeItemResponse? {
        items.first { $0.itemId == id }
    }

    func imageURL(_ id: String) -> URL? {
        item(id).flatMap(Self.imageURL)
    }

    static func imageURL(_ item: Wire.WardrobeItemResponse) -> URL? {
        (item.coverImageUrl ?? item.originalImageUrl).flatMap(URL.init(string:))
    }

    static func originalURL(_ item: Wire.WardrobeItemResponse) -> URL? {
        (item.originalImageUrl ?? item.coverImageUrl).flatMap(URL.init(string:))
    }

    func load(for change: OutfitChange? = nil) async {
        if let refresh = currentWearRead ?? change?.wardrobeRefresh {
            await refresh.value
            return
        }
        await reload()
    }

    /// Explicit refreshes and imports need their own fresh snapshot. Let a
    /// confirmed wear finish publishing even if this caller disappears.
    func reload() async {
        let generation = AccountLocalData.generation
        let session = api.sessionGeneration
        while !Task.isCancelled, let wearRead, wearRead.generation == generation {
            await wearRead.task.value
        }
        guard !Task.isCancelled, generation == AccountLocalData.generation else { return }
        await readPages(requestID: beginLoad(), generation: generation, session: session)
    }

    func refreshAfterWear(forSession session: UUID) -> Task<Void, Never> {
        // Invalidate any pre-write snapshot before notifying Today or Ask. A view's
        // task may be replaced while this authoritative post-write read is running.
        let requestID = beginLoad()
        let generation = AccountLocalData.generation
        wearRead?.task.cancel()
        let refresh = Task { await readPages(requestID: requestID, generation: generation, session: session) }
        wearRead = (requestID, generation, refresh)
        return refresh
    }

    private func beginLoad() -> UUID {
        let id = UUID()
        loadID = id
        if items.isEmpty { phase = .loading }
        return id
    }

    private func readPages(requestID: UUID, generation: UUID, session: UUID) async {
        defer {
            if loadID == requestID { loadID = nil }
            if wearRead?.id == requestID { wearRead = nil }
        }
        guard requestID == loadID, generation == AccountLocalData.generation else { return }
        do {
            // Every screen treats a missing id as "no longer in the wardrobe", so
            // the store must hold all of it, not just the first page.
            var loaded: [Wire.WardrobeItemResponse] = []
            var seen: Set<String> = []
            var offset = 0
            while true {
                let page = try await api.send(Endpoints.wardrobeItems(limit: Self.pageSize, offset: offset), forSession: session)
                guard requestID == loadID, generation == AccountLocalData.generation else { return }
                loaded += page.items.filter { seen.insert($0.itemId).inserted }
                offset += page.items.count
                if page.items.isEmpty || offset >= page.total { break }
            }
            items = loaded
            phase = .loaded
        } catch {
            guard requestID == loadID, generation == AccountLocalData.generation else { return }
            if Task.isCancelled {
                if items.isEmpty { phase = .idle }
                return
            }
            if items.isEmpty || wearRead?.id == requestID {
                phase = .failed(userMessage(for: error))
            }
        }
    }

    func reset() {
        wearRead?.task.cancel()
        wearRead = nil
        loadID = nil
        items = []
        phase = .idle
    }

    func refreshPendingProductImages() async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(240))
        while hasPendingProductImages, clock.now < deadline {
            do {
                try await clock.sleep(for: .seconds(5))
                try Task.checkCancellation()
                await load()
            } catch {
                return
            }
        }
    }

    func update(_ id: String, _ changes: Wire.UpdateWardrobeItemRequest) async throws {
        replace(try await api.send(Endpoints.updateItem(id, changes)))
    }

    func recognize(_ id: String) async throws -> Wire.WardrobeRecognitionResponse {
        try await api.send(Endpoints.recognizeItem(id))
    }

    func originalPhotoURL(_ id: String) async throws -> URL? {
        Self.originalURL(try await api.send(Endpoints.wardrobeItem(id)))
    }

    func requestProductImage(_ id: String) async throws {
        let generation = AccountLocalData.generation
        let item = try await api.send(Endpoints.generateItemProductImage(id))
        if generation == AccountLocalData.generation { replace(item) }
    }

    func refreshProductImage(_ id: String) async {
        let generation = AccountLocalData.generation
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(240))
        while item(id)?.cutoutStatus == "queued", clock.now < deadline {
            do {
                try await clock.sleep(for: .seconds(4))
                let updated = try await api.send(Endpoints.wardrobeItem(id))
                guard !Task.isCancelled, generation == AccountLocalData.generation else { return }
                replace(updated)
            } catch {
                if Task.isCancelled { return }
            }
        }
    }

    func updateFit(_ id: String, _ status: Wire.FitStatus) async throws {
        replace(try await api.send(Endpoints.updateFit(id, status: status)))
    }

    func markWorn(_ id: String) async throws {
        replace(try await api.send(Endpoints.markItemWorn(id)))
    }

    func delete(_ id: String) async throws {
        _ = try await api.send(Endpoints.deleteItem(id))
        items.removeAll { $0.itemId == id }
    }

    private func replace(_ item: Wire.WardrobeItemResponse) {
        guard let index = items.firstIndex(where: { $0.itemId == item.itemId }) else { return }
        items[index] = item
    }
}
