import Observation

/// Wear is a fact about one outfit ID on one calendar day.
public struct OutfitWearStatus {
    public enum Surface { case today, tomorrowPreview, adoptedOutfit }

    public struct Action: Equatable {
        public let outfitID: String
        public let day: String
        fileprivate let deviceDay: String
    }

    /// Shared by Today and Ask for the lifetime of one signed-in account.
    @Observable public final class PendingActions {
        fileprivate var byOutfit: [String: Action] = [:]
        public init() {}
    }

    public private(set) var wornIDs: Set<String> = []
    private var eligibleIDs: Set<String> = []
    private let pending: PendingActions
    private var day: String?
    private var deviceDay: String?

    public init(pending: PendingActions = .init()) { self.pending = pending }

    public mutating func display(
        _ outfits: [Wire.OutfitResponse], on day: String?, surface: Surface = .adoptedOutfit,
        deviceDay: String, locallyWorn: Set<String>
    ) {
        self.day = day
        self.deviceDay = deviceDay
        wornIDs.removeAll()
        eligibleIDs.removeAll()
        guard let day else { return }
        for outfit in outfits {
            if let state = outfit.wearState {
                // Today can serve an older recommendation while reporting whether
                // this exact outfit was worn on the account's current action day.
                let todayFallback = surface == .today && state.wornDate > day
                guard state.wornDate == day || todayFallback else { continue }
                if state.isWorn { wornIDs.insert(outfit.outfitId) }
                guard !todayFallback else { continue }
            } else {
                // An older server supplied no account-local action day.
                guard day == deviceDay else { continue }
                if locallyWorn.contains(outfit.outfitId) { wornIDs.insert(outfit.outfitId) }
            }
            if surface != .tomorrowPreview { eligibleIDs.insert(outfit.outfitId) }
        }
    }

    public func offersWear(_ outfitID: String, deviceDay: String) -> Bool {
        self.deviceDay == deviceDay && eligibleIDs.contains(outfitID)
    }

    public func isWorn(_ outfitID: String, deviceDay: String) -> Bool {
        self.deviceDay == deviceDay && wornIDs.contains(outfitID)
    }

    public func canMark(_ outfitID: String, deviceDay: String) -> Bool {
        offersWear(outfitID, deviceDay: deviceDay) && !wornIDs.contains(outfitID) && pending.byOutfit[outfitID] == nil
    }

    public mutating func begin(_ outfitID: String, displayedDay: String?, deviceDay: String) -> Action? {
        guard let day, day == displayedDay, canMark(outfitID, deviceDay: deviceDay) else { return nil }
        let action = Action(outfitID: outfitID, day: day, deviceDay: deviceDay)
        pending.byOutfit[outfitID] = action
        return action
    }

    public func displays(_ action: Action, deviceDay: String) -> Bool {
        day == action.day && deviceDay == action.deviceDay && offersWear(action.outfitID, deviceDay: deviceDay)
    }

    /// Returns only a confirmed day for the legacy device ledger. A late reply
    /// may belong to a different day or outfit than the page currently shows.
    public mutating func finish(
        _ action: Action, receipt: Wire.WearOutfitResponse?, deviceDay: String
    ) -> String? {
        guard pending.byOutfit[action.outfitID] == action else { return nil }
        pending.byOutfit[action.outfitID] = nil
        guard let receipt, receipt.success else { return nil }
        let confirmed = receipt.wornDate ?? (action.deviceDay == deviceDay ? action.day : nil)
        if confirmed == action.day, displays(action, deviceDay: deviceDay) {
            wornIDs.insert(action.outfitID)
        }
        return confirmed
    }
}
