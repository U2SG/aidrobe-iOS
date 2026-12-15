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

    static func dayScenes(_ scenes: [String], days: Int) -> [String] {
        let count = max(0, min(days, 90))
        let choices = scenes.isEmpty ? ["casual"] : scenes
        return (0..<count).map { choices[$0 % choices.count] }
    }

    static func resizedSchedule(_ scenes: [String], days: Int) -> [String] {
        let count = max(0, min(days, 90))
        return Array(scenes.prefix(count)) + Array(repeating: "casual", count: max(0, count - scenes.count))
    }

    /// The wire date is a calendar day in the user's locale, never a UTC instant.
    static func departure(_ day: String?, now: Date = .now) -> Date? {
        guard let day else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: day), formatter.string(from: date) == day,
              date >= Calendar.current.startOfDay(for: now) else { return nil }
        return date
    }

    static func dayTitle(_ day: Int, departure: String?) -> String {
        guard let departure else { return "第 \(day) 天" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let start = formatter.date(from: departure),
              let date = calendar.date(byAdding: .day, value: day - 1, to: start) else { return "第 \(day) 天" }
        let parts = calendar.dateComponents([.month, .day], from: date)
        return "第 \(day) 天 · \(parts.month ?? 0)月\(parts.day ?? 0)日"
    }

    static func title(_ list: Wire.PackingListResponse) -> String {
        guard let destination = list.destination, !destination.isEmpty else { return "这趟出门" }
        return "去\(destination)"
    }

    /// Only expose the planner's reasons when they still match the saved
    /// checklist. An edited list is authoritative even if an old plan survives
    /// a malformed response or a stale local snapshot.
    static func dayReasons(_ list: Wire.PackingListResponse, day: Int) -> [String] {
        let rows = list.items.filter { $0.day == day }
        guard !rows.isEmpty,
              let outfit = list.plan?.dailyOutfits?.first(where: { $0.day == day }),
              rows.allSatisfy({ $0.scene == outfit.occasion }),
              Set(rows.map(\.itemId)) == Set(outfit.itemIds) else { return [] }
        return outfit.reasoning
    }

    /// "3 天 · 11月20日出发 · 休闲、商务"
    static func summary(_ list: Wire.PackingListResponse) -> String {
        var parts: [String] = []
        if let days = list.days { parts.append("\(days) 天") }
        if let day = Garment.day(list.departureDate) { parts.append("\(day)出发") }
        let occasions = list.scenes.reduce(into: [String]()) { result, key in
            let label = scene(key)
            if !result.contains(label) { result.append(label) }
        }
        if !occasions.isEmpty { parts.append(occasions.joined(separator: "、")) }
        return parts.joined(separator: " · ")
    }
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

    static func ask(_ conversationID: String?, revision: Int?) -> Self? {
        guard let conversationID, !conversationID.isEmpty else { return nil }
        return Self(conversationID: conversationID, revision: revision ?? 0)
    }
}

extension Wire.PackingListResponse {
    var sharesOneOutfit: Bool {
        guard let days, (2...90).contains(days), !items.isEmpty else { return false }
        let grouped = Dictionary(grouping: items, by: \.day)
        guard grouped.count == days, let first = grouped[1], !first.isEmpty else { return false }
        let ids = Set(first.map(\.itemId))
        return (2...days).allSatisfy { day in
            guard let rows = grouped[day] else { return false }
            return Set(rows.map(\.itemId)) == ids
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
            return list.packingListId
        } catch is CancellationError {
            return nil
        } catch let error as APIError where request.conversationId != nil {
            guard isCurrent else { return nil }
            switch (error.status, error.reason) {
            case (422, "packing_scene_mismatch"):
                notice = "行程里没有与这套搭配匹配的场合。可以调整每日场合，或回到对话换一套。"
            case (422, "packing_date_scene_mismatch"):
                notice = "已保存搭配的日期与当天行程场合不一致。请调整该日场合，或回到对话修改搭配。"
            case (422, "packing_season_mismatch"):
                notice = "这套搭配不适合出发时的季节。可以调整出发日期，或回到对话换一套。"
            case (409, "packing_request_conflict"):
                notice = "这次提交已用于另一份清单。关闭后重新排这趟行程。"
            case (409, _):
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
                let saved = try await api.send(Endpoints.updatePackingList(listID, items: lists[current].items))
                guard isCurrent else { return }
                // The server is authoritative. A cleared plan must stay cleared
                // even if a concurrent edit changed the actual checklist.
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
