import AidrobeKit
import Foundation

/// Display copy for trips. Scene keys are the ones the backend's generator
/// knows (`SCENE_CATEGORIES`); anything else it treats as casual.
enum PackingCopy {
    static let scenes: [(key: String, title: String)] = [
        ("casual", "休闲"), ("business", "商务"), ("formal", "正式"),
        ("dinner", "聚餐"), ("sport", "运动"), ("beach", "海边"),
    ]

    static func scene(_ key: String) -> String {
        scenes.first { $0.key == key.lowercased() }?.title ?? "日常"
    }

    static func title(_ list: Wire.PackingListResponse) -> String {
        guard let destination = list.destination, !destination.isEmpty else { return "这趟出门" }
        return "去\(destination)"
    }

    /// "3 天 · 11月20日出发 · 休闲、商务"
    static func summary(_ list: Wire.PackingListResponse) -> String {
        var parts: [String] = []
        if let days = list.days { parts.append("\(days) 天") }
        if let day = Garment.day(list.departureDate) { parts.append("\(day)出发") }
        if let limit = list.maxItems {
            let count = list.pieces.count
            parts.append(count <= limit ? "最多带 \(limit) 件" : "上限 \(limit) 件，已超出 \(count - limit) 件")
        }
        var seen: Set<String> = []
        let occasions = list.scenes.filter { seen.insert($0).inserted }
        if !occasions.isEmpty { parts.append(occasions.map(scene).joined(separator: "、")) }
        return parts.joined(separator: " · ")
    }
}

/// The unlimited form cycles its selected occasions. With a luggage limit,
/// each day has an explicit occasion in the API's ordered scenes array.
struct PackingItinerary {
    var days: Int
    var scenes: Set<String> = ["casual"]
    var limitsItems = false
    var itemLimit = 6
    var dayOverrides: [Int: String] = [:]

    private var selectedScenes: [String] {
        PackingCopy.scenes.map(\.key).filter(scenes.contains)
    }

    func scene(on day: Int) -> String {
        if let chosen = dayOverrides[day] { return chosen }
        let selected = selectedScenes
        return selected.isEmpty ? "casual" : selected[(day - 1) % selected.count]
    }

    func request(destination: String, weather: String, departureDate: String?) -> Wire.CreatePackingListRequest {
        let place = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = weather.trimmingCharacters(in: .whitespacesAndNewlines)
        var request = Wire.CreatePackingListRequest(
            destination: place.isEmpty ? nil : place, days: days,
            scenes: limitsItems ? (1...days).map { scene(on: $0) } : selectedScenes,
            weatherHint: hint.isEmpty ? nil : hint, departureDate: departureDate
        )
        if limitsItems { request.maxItems = itemLimit }
        return request
    }
}

struct PackingDay: Identifiable {
    let id: Int
    let scene: String?
    let items: [Wire.PackingItem]
    let gaps: [Wire.PackingMissingItem]
    let reasoning: [String]
}

/// One garment to bring, however many days it is worn.
struct PackingPiece: Identifiable, Equatable {
    let itemID: String
    let days: [Int]
    let isPacked: Bool

    var id: String { itemID }
}

struct PackingDesignSource: Identifiable {
    let conversationID: String
    let revision: Int

    var id: String { conversationID }
}

extension Wire.PackingListResponse {
    /// Days without a complete outfit still belong on the itinerary when the
    /// planner explains the gap. Historical checklists can have no plan at all.
    var packingDays: [PackingDay] {
        let itemsByDay = Dictionary(grouping: items, by: \.day)
        let gapsByDay = Dictionary(grouping: plan?.missingItems ?? [], by: \.day)
        let outfits = maxItems == nil ? [] : (plan?.dailyOutfits ?? [])
        let outfitsByDay = Dictionary(grouping: outfits, by: \.day)
        let days = Set(itemsByDay.keys).union(gapsByDay.keys.compactMap { $0 }).union(outfitsByDay.keys)
        return days.sorted().map { day in
            let rows = itemsByDay[day] ?? []
            let dailyOutfits = outfitsByDay[day] ?? []
            let scheduledScene = scenes.isEmpty || day < 1 ? nil : scenes[(day - 1) % scenes.count]
            return PackingDay(
                id: day, scene: rows.first?.scene ?? dailyOutfits.first?.occasion ?? scheduledScene,
                items: rows, gaps: gapsByDay[day] ?? [], reasoning: dailyOutfits.flatMap(\.reasoning)
            )
        }
    }

    /// Unique garments in first-use order. The list stores one row per day a
    /// piece is worn; it counts as packed only when every row says so.
    var pieces: [PackingPiece] {
        var order: [String] = []
        var rows: [String: [Wire.PackingItem]] = [:]
        for item in items {
            if rows[item.itemId] == nil { order.append(item.itemId) }
            rows[item.itemId, default: []].append(item)
        }
        return order.map { id in
            let entries = rows[id] ?? []
            return PackingPiece(
                itemID: id,
                days: Array(Set(entries.map(\.day))).sorted(),
                isPacked: entries.allSatisfy { $0.packed == true }
            )
        }
    }
}

@MainActor
@Observable
final class PackingModel {
    enum Phase: Equatable {
        case loading, loaded
        /// Backend flag is off (503).
        case unavailable
        case failed(String)
    }

    private(set) var phase: Phase = .loading
    private(set) var lists: [Wire.PackingListResponse] = []
    private(set) var isCreating = false
    var notice: String?
    /// Lists with a save in flight, and lists edited since that save was sent.
    private var saving: Set<String> = []
    private var unsaved: Set<String> = []
    private(set) var listRevision = UUID()

    private let api: APIClient
    private let accountGeneration = AccountLocalData.generation
    private var isCurrent: Bool { accountGeneration == AccountLocalData.generation && !Task.isCancelled }

    init(api: APIClient) {
        self.api = api
    }

    func list(_ id: String) -> Wire.PackingListResponse? {
        lists.first { $0.packingListId == id }
    }

    func receive(_ list: Wire.PackingListResponse) {
        guard isCurrent, !saving.contains(list.packingListId) else { return }
        listRevision = UUID()
        if let index = lists.firstIndex(where: { $0.packingListId == list.packingListId }) {
            lists[index] = list
        } else {
            lists.insert(list, at: 0)
        }
        phase = .loaded
    }

    func load() async {
        guard isCurrent, saving.isEmpty, !isCreating else { return }
        let revision = listRevision
        if lists.isEmpty { phase = .loading }
        do {
            let loaded = try await api.send(Endpoints.packingLists())
            // A reload started before an edit may contain an older snapshot.
            guard isCurrent, revision == listRevision else { return }
            lists = loaded
            phase = .loaded
        } catch is CancellationError {
            return
        } catch let error as APIError where error.isFeatureDisabled {
            guard isCurrent, revision == listRevision else { return }
            phase = .unavailable
        } catch {
            guard isCurrent, revision == listRevision else { return }
            if lists.isEmpty { phase = .failed(userMessage(for: error)) }
        }
    }

    /// Returns the new list's id, or nil with `notice` set.
    func create(_ request: Wire.CreatePackingListRequest) async -> String? {
        guard isCurrent, !isCreating else { return nil }
        listRevision = UUID()
        isCreating = true
        defer { isCreating = false }
        do {
            let list = try await api.send(Endpoints.createPackingList(request))
            guard isCurrent else { return nil }
            receive(list)
            if let limit = request.maxItems {
                if list.maxItems != limit {
                    notice = "清单已保存，但未确认所选的 \(limit) 件上限。可关闭后查看。"
                    return nil
                }
                if list.pieces.count > limit {
                    notice = "生成的清单超过了 \(limit) 件上限。可关闭后查看清单。"
                    return nil
                }
            }
            return list.packingListId
        } catch is CancellationError {
            return nil
        } catch let error as APIError {
            guard isCurrent else { return nil }
            switch (error.status, error.reason) {
            case (503, "packing_planner_unavailable"):
                notice = "暂时无法按件数上限规划行李。可以稍后重试，或关闭件数限制。"
            case (422, "packing_scene_mismatch"):
                notice = "行程里没有适合这套搭配的场合。可以调整逐日安排，或回到对话换一套。"
            case (422, "packing_season_mismatch"):
                notice = "这套搭配不适合出发时的季节。可以调整出发日期，或回到对话换一套。"
            case (409, "packing_request_conflict"):
                notice = "这次提交已用于另一份清单。关闭后重新排这趟行程。"
            case (409, _) where request.conversationId != nil:
                notice = "这套搭配已有更新。返回对话读取最新版后，再排这趟行程。"
            default:
                notice = userMessage(for: error)
            }
            return nil
        } catch {
            guard isCurrent else { return nil }
            notice = userMessage(for: error)
            return nil
        }
    }

    /// Ticks a garment for every day it is worn. Shown at once; saved one
    /// request at a time per list, because each save replaces the whole item
    /// list — ticks made while one is in flight go out together in the next.
    func setPacked(_ packed: Bool, itemID: String, in listID: String) async {
        guard isCurrent, let index = lists.firstIndex(where: { $0.packingListId == listID }) else { return }
        listRevision = UUID()
        var confirmed = lists[index]
        for row in lists[index].items.indices where lists[index].items[row].itemId == itemID {
            lists[index].items[row].packed = packed
        }
        guard saving.insert(listID).inserted else {
            unsaved.insert(listID)
            return
        }
        defer {
            saving.remove(listID)
            listRevision = UUID()
        }
        repeat {
            guard isCurrent, let current = lists.firstIndex(where: { $0.packingListId == listID }) else { return }
            unsaved.remove(listID)
            do {
                var saved = try await api.send(Endpoints.updatePackingList(listID, items: lists[current].items))
                guard isCurrent else { return }
                // Legacy unlimited checklists sometimes omit an unchanged plan on PATCH.
                if saved.plan == nil, confirmed.maxItems == nil, saved.maxItems == nil {
                    saved.plan = confirmed.plan
                }
                confirmed = saved
                // Newer ticks are still only local; don't overwrite them with this response.
                if !unsaved.contains(listID), let latest = lists.firstIndex(where: { $0.packingListId == listID }) {
                    lists[latest] = saved
                }
            } catch is CancellationError {
                return
            } catch {
                guard isCurrent else { return }
                unsaved.remove(listID)
                if let latest = lists.firstIndex(where: { $0.packingListId == listID }) { lists[latest] = confirmed }
                notice = userMessage(for: error)
                return
            }
        } while unsaved.contains(listID)
    }

    /// `yyyy-MM-dd` in the user's calendar (a departure date is a calendar day, not an instant).
    static func calendarDay(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
