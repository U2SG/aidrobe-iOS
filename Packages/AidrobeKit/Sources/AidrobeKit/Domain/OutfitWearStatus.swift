import Observation

/// Wear is a fact about one outfit ID on one calendar day.
public struct OutfitWearStatus {
    public enum Surface { case today, tomorrowPreview, adoptedOutfit }

    public struct Action: Equatable {
        public let outfitID: String
        public let day: String
        fileprivate let worn: Bool
        fileprivate let deviceDay: String
    }

    /// Shared by Today and Ask for the lifetime of one signed-in account.
    @Observable public final class PendingActions {
        fileprivate var byOutfit: [String: Action] = [:]
        public init() {}
    }

    public private(set) var wornIDs: Set<String> = []
    private var actionDays: [String: String] = [:]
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
        actionDays.removeAll()
        guard let day else { return }
        for outfit in outfits {
            if let state = outfit.wearState {
                // Today can serve an older recommendation while reporting whether
                // this exact outfit was worn on the account's current action day.
                let todayFallback = surface == .today && state.wornDate > day
                guard state.wornDate == day || todayFallback else { continue }
                if state.isWorn { wornIDs.insert(outfit.outfitId) }
            } else {
                // An older server supplied no account-local action day.
                guard day == deviceDay else { continue }
                if locallyWorn.contains(outfit.outfitId) { wornIDs.insert(outfit.outfitId) }
            }
            if surface != .tomorrowPreview { actionDays[outfit.outfitId] = outfit.wearState?.wornDate ?? day }
        }
    }

    public func offersWear(_ outfitID: String, deviceDay: String) -> Bool {
        self.deviceDay == deviceDay && actionDays[outfitID] != nil
    }

    public func isWorn(_ outfitID: String, deviceDay: String) -> Bool {
        self.deviceDay == deviceDay && wornIDs.contains(outfitID)
    }

    public func isSubmitting(_ outfitID: String) -> Bool { pending.byOutfit[outfitID] != nil }

    public func canSetWorn(_ worn: Bool, for outfitID: String, displayedDay: String?, deviceDay: String) -> Bool {
        day == displayedDay && offersWear(outfitID, deviceDay: deviceDay)
            && wornIDs.contains(outfitID) != worn && !isSubmitting(outfitID)
    }

    public func canMark(_ outfitID: String, deviceDay: String) -> Bool {
        canSetWorn(true, for: outfitID, displayedDay: day, deviceDay: deviceDay)
    }

    public mutating func begin(_ outfitID: String, displayedDay: String?, deviceDay: String, worn: Bool = true) -> Action? {
        guard let actionDay = actionDays[outfitID], canSetWorn(worn, for: outfitID, displayedDay: displayedDay, deviceDay: deviceDay)
        else { return nil }
        let action = Action(outfitID: outfitID, day: actionDay, worn: worn, deviceDay: deviceDay)
        pending.byOutfit[outfitID] = action
        return action
    }

    public func displays(_ action: Action, deviceDay: String) -> Bool {
        actionDays[action.outfitID] == action.day && deviceDay == action.deviceDay && self.deviceDay == deviceDay
    }

    /// Returns only a confirmed day for the legacy device ledger. A late reply
    /// may belong to a different day or outfit than the page currently shows.
    public mutating func finish(
        _ action: Action, receipt: Wire.WearOutfitResponse?, deviceDay: String
    ) -> String? {
        finish(action, success: receipt?.success == true, wornDate: receipt?.wornDate, deviceDay: deviceDay)
    }

    public mutating func finish(_ action: Action, success: Bool, wornDate: String?, deviceDay: String) -> String? {
        guard pending.byOutfit[action.outfitID] == action else { return nil }
        pending.byOutfit[action.outfitID] = nil
        guard success else { return nil }
        let confirmed = wornDate ?? (action.worn && action.deviceDay == deviceDay ? action.day : nil)
        if confirmed == action.day, displays(action, deviceDay: deviceDay) {
            if action.worn { wornIDs.insert(action.outfitID) } else { wornIDs.remove(action.outfitID) }
        }
        return confirmed
    }
}
