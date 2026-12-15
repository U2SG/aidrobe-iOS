import AidrobeKit
import Foundation
import UIKit

struct AskGarment: Identifiable, Equatable {
    let id: String
    let name: String
    let imageURL: URL?
    let isInWardrobe: Bool
}


enum AskAnswerComponentKind: Equatable {
    case weather, narrative, styling, garments, trip
}

/// A typed, allowlisted native component. The model never supplies SwiftUI,
/// HTML, Markdown execution or arbitrary view names.
enum AskAnswerComponent: Identifiable {
    case weather(Wire.AskWeatherContext)
    case narrative(String)
    case styling(Wire.StylingResponse, needsOutfitUpdate: Bool)
    case garments([AskGarment])
    case trip(Wire.AskTripIntent)

    var kind: AskAnswerComponentKind {
        switch self {
        case .weather: .weather
        case .narrative: .narrative
        case .styling: .styling
        case .garments: .garments
        case .trip: .trip
        }
    }

    var id: String {
        switch self {
        case let .weather(value):
            "weather:\(value.date):\(value.locationName):\(String(describing: value.kind))"
        case .narrative:
            "narrative"
        case let .styling(value, _):
            "styling:\(value.conversationId):\(value.revision)"
        case .garments:
            "garments"
        case .trip:
            "trip"
        }
    }
}

/// Deterministic presentation plan from canonical business data. Only verified
/// server fields can add a component; empty/legacy fields simply omit it.
struct AskAnswerComposition {
    let components: [AskAnswerComponent]

    init(
        text: String,
        weatherContexts: [Wire.AskWeatherContext] = [],
        styling: Wire.StylingResponse? = nil,
        needsOutfitUpdate: Bool = false,
        garments: [AskGarment] = [],
        tripIntent: Wire.AskTripIntent? = nil
    ) {
        var seenWeather = Set<String>()
        let weather = weatherContexts.filter { value in
            let key = "\(value.date)|\(value.locationName)|\(value.kind)"
            return seenWeather.insert(key).inserted
        }

        var narrative = text
        let summaries = weather.compactMap { $0.summary }.filter { !$0.isEmpty }
        if !summaries.isEmpty {
            let prefix = summaries.joined(separator: "\n") + "\n\n"
            if narrative.hasPrefix(prefix) {
                narrative.removeFirst(prefix.count)
            }
        }

        var blocks: [AskAnswerComponent] = weather.map(AskAnswerComponent.weather)
        if !narrative.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocks.append(.narrative(narrative))
        }
        if let styling {
            blocks.append(.styling(styling, needsOutfitUpdate: needsOutfitUpdate))
        }
        var seenGarments = Set<String>()
        let uniqueGarments = garments.filter { seenGarments.insert($0.id).inserted }
        if !uniqueGarments.isEmpty {
            blocks.append(.garments(uniqueGarments))
        }
        if let tripIntent, tripIntent.isTrip {
            blocks.append(.trip(tripIntent))
        }
        components = blocks
    }
}


/// One owner for a Durable answer's native garment row. History is still
/// rendered per turn: references to the same garment in different answers
/// are not duplicates. Projection cards survive until the matching canonical
/// answer is hydrated, and then join that answer rather than a second shelf.
@MainActor
struct AskGarmentPresentation {
    enum Destination: Hashable {
        case answer(UUID)
        case pending
        case currentOutfit
    }

    let answerEntryID: UUID?
    let answerGarments: [AskGarment]
    let pendingGarments: [AskGarment]
    private let currentOutfitID: String?
    private let currentOutfitItemIDs: Set<String>

    init(
        entries: [AskModel.Entry],
        answerID: String?,
        projectedGarments: [AskGarment],
        currentOutfitID: String? = nil,
        currentOutfitItemIDs: Set<String> = []
    ) {
        self.currentOutfitID = currentOutfitID
        self.currentOutfitItemIDs = currentOutfitItemIDs
        let matchingEntry = entries.last { entry in
            guard let answerID, !answerID.isEmpty,
                  case let .answered(sessionID, text, _) = entry.state else { return false }
            return sessionID == answerID && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        answerEntryID = matchingEntry?.id
        if let matchingEntry, case let .answered(_, _, garments) = matchingEntry.state {
            // Prefer the existing canonical card (which may carry a historical
            // snapshot), but use the verified live projection to fill gaps.
            let merged = Self.unique(garments + projectedGarments)
            answerGarments = Self.excludingCurrentOutfit(
                merged, for: matchingEntry, outfitID: currentOutfitID, itemIDs: currentOutfitItemIDs
            )
            pendingGarments = []
        } else {
            answerGarments = []
            pendingGarments = Self.unique(projectedGarments)
        }
    }

    func garments(for entry: AskModel.Entry) -> [AskGarment] {
        if entry.id == answerEntryID { return answerGarments }
        guard case let .answered(_, _, garments) = entry.state else { return [] }
        return Self.excludingCurrentOutfit(
            Self.unique(garments), for: entry, outfitID: currentOutfitID, itemIDs: currentOutfitItemIDs
        )
    }

    func destination(for itemID: String?) -> Destination? {
        guard let itemID else { return nil }
        if let answerEntryID, answerGarments.contains(where: { $0.id == itemID }) {
            return .answer(answerEntryID)
        }
        if pendingGarments.contains(where: { $0.id == itemID }) { return .pending }
        if currentOutfitItemIDs.contains(itemID) { return .currentOutfit }
        return nil
    }

    private static func unique(_ garments: [AskGarment]) -> [AskGarment] {
        var seen = Set<String>()
        return garments.filter { seen.insert($0.id).inserted }
    }

    private static func excludingCurrentOutfit(
        _ garments: [AskGarment], for entry: AskModel.Entry,
        outfitID: String?, itemIDs: Set<String>
    ) -> [AskGarment] {
        guard let outfitID, entry.styling?.outfit.outfitId == outfitID else { return garments }
        return garments.filter { !itemIDs.contains($0.id) }
    }
}

@MainActor
@Observable
final class AskModel {
    static let inspirationPrompt = "参考这张图，用我的衣橱设计一套搭配。"

    struct Entry: Identifiable {
        enum State {
            case asking
            case answered(sessionID: String?, text: String, garments: [AskGarment])
            case unavailable
            case failed(String)
        }

        let id: UUID
        let createdAt: Date
        let question: String
        var state: State
        var feedback: FeedbackKind?
        var styling: Wire.StylingResponse?
        var weatherContexts: [Wire.AskWeatherContext]
        var tripIntent: Wire.AskTripIntent?
        var failureReason: String?
        var needsOutfitUpdate: Bool
        var requestID: String
        var conversationID: String?
        var expectedRevision: Int?
        var baseOutfitID: String?
        var inspirationID: String?
        var inspirationOnly: Bool
        var needsRebase = false

        // Recovery is a deliberate action on the original failed turn. Repeated
        // taps, including after a lost response, use the same packing key.
        func recoveryRequest(conversationID: String) -> Wire.CreatePackingListRequest? {
            guard failureReason != nil, case let .answered(sessionID?, _, _) = state,
                  let intent = tripIntent, intent.isTrip,
                  let days = intent.durationDays, (2...90).contains(days),
                  let destination = intent.destination, !destination.isEmpty,
                  let scene = intent.scene, intent.departureDate == nil, styling == nil else { return nil }
            var request = Wire.CreatePackingListRequest(destination: destination, days: days, scenes: [scene])
            request.conversationId = conversationID
            request.expectedRevision = 0
            request.requestId = sessionID
            request.singleOutfit = intent.singleOutfit
            return request
        }

        init(
            id: UUID = UUID(), createdAt: Date = .now, question: String, state: State, styling: Wire.StylingResponse? = nil,
            weatherContexts: [Wire.AskWeatherContext] = [], tripIntent: Wire.AskTripIntent? = nil,
            failureReason: String? = nil, needsOutfitUpdate: Bool = false,
            conversationID: String? = nil, expectedRevision: Int? = nil, baseOutfitID: String? = nil,
            inspirationID: String? = nil, inspirationOnly: Bool = false
        ) {
            self.id = id
            self.createdAt = createdAt
            self.question = question
            self.state = state
            self.styling = styling
            self.weatherContexts = weatherContexts
            self.tripIntent = tripIntent
            self.failureReason = failureReason
            self.needsOutfitUpdate = needsOutfitUpdate
            self.requestID = id.uuidString
            self.conversationID = conversationID
            self.expectedRevision = expectedRevision
            self.baseOutfitID = baseOutfitID
            self.inspirationID = inspirationID
            self.inspirationOnly = inspirationOnly
        }
    }

    private enum DesignAction {
        case adopt, toggleLock(String), removeExclusion(String)
    }

    private(set) var entries: [Entry] = []
    private(set) var styling: Wire.StylingResponse?
    private(set) var designBrief: Wire.DesignBrief?
    private(set) var baseOutfit: Wire.OutfitResponse?
    private(set) var inspiration: Wire.InspirationResponse?
    private(set) var conversationID: String?
    private(set) var tripDays: Int?
    private(set) var packingListID: String?
    private(set) var purchaseDecisions: [Wire.WardrobeDecisionResponse] = []
    private(set) var isRestoring = false
    private(set) var isUpdatingDesign = false
    private(set) var restorationFailure: String?
    private(set) var actionFailure: String?
    private(set) var needsLatestVersion = false
    var notice: String?

    let outfitActions: TodayModel
    let packing: PackingModel
    let photoImports: AskPhotoImportModel
    private let api: APIClient
    private let wardrobe: WardrobeStore
    private let bookmark: ConversationBookmark?
    private let onRevision: (Wire.StylingResponse) -> Void
    private let accountGeneration = AccountLocalData.generation
    private var epoch = UUID()
    private var restoringID: String?
    private var actionRequestIDs: [String: String] = [:]
    private var retryAction: DesignAction?
    private var purchaseRevision = UUID()

    init(
        api: APIClient, wardrobe: WardrobeStore, bookmark: ConversationBookmark? = nil,
        onRevision: @escaping (Wire.StylingResponse) -> Void = { _ in },
        onFavoritesChange: @escaping () -> Void = {}, onWearChange: @escaping () -> Void = {},
        pendingWear: OutfitWearStatus.PendingActions = .init()
    ) {
        self.api = api
        self.wardrobe = wardrobe
        self.bookmark = bookmark
        self.onRevision = onRevision
        outfitActions = TodayModel(
            api: api, wardrobe: wardrobe, onRevision: onRevision, onFavoritesChange: onFavoritesChange,
            onWearChange: onWearChange, pendingWear: pendingWear
        )
        packing = PackingModel(api: api)
        photoImports = AskPhotoImportModel(api: api, wardrobe: wardrobe)
    }

    var isAsking: Bool {
        entries.contains { if case .asking = $0.state { true } else { false } }
    }

    var isBusy: Bool { isAsking || isRestoring || isUpdatingDesign || outfitActions.isRevising || packing.isCreating }
    /// A lost first answer can already have created a server conversation. Keep
    /// its stable retry separate from any explicitly started new conversation.
    var hasUnresolvedQuestion: Bool {
        entries.contains {
            switch $0.state {
            case .failed, .unavailable: true
            case .asking, .answered: false
            }
        }
    }
    var canAsk: Bool { !isBusy && !needsLatestVersion && !hasUnresolvedQuestion }
    var canRetryAction: Bool { retryAction != nil && !needsLatestVersion && !needsOutfitUpdate }
    var canRetryRestore: Bool { restoringID != nil || conversationID != nil }
    var designConstraints: Wire.StylingConstraints? { designBrief?.constraints ?? styling?.constraints }
    var usesInspiration: Bool { inspiration != nil || designConstraints?.inspirationId != nil }
    var hasConversation: Bool {
        !entries.isEmpty || styling != nil || designBrief != nil || baseOutfit != nil || usesInspiration
            || !photoImports.batches.isEmpty
    }
    var expectedRevision: Int? { designBrief?.revision ?? styling?.revision }
    var needsOutfitUpdate: Bool { designBrief?.needsOutfitUpdate ?? false }
    var lockedItemIDs: [String] { designConstraints?.lockedItemIds ?? [] }
    var excludedItemIDs: [String] { designConstraints?.excludedItemIds ?? [] }
    var packingList: Wire.PackingListResponse? { packingListID.flatMap(packing.list) }
    var shoppingSource: ShoppingDesignSource? {
        guard let conversationID, let expectedRevision, let designConstraints else { return nil }
        return ShoppingDesignSource(
            conversationID: conversationID, revision: expectedRevision, constraints: designConstraints
        )
    }
    var packingAnchorEntryID: UUID? {
        guard let list = packingList else { return nil }
        if let createdAt = list.createdAt {
            return entries.last { $0.createdAt <= createdAt }?.id
        }
        // Keep lists from servers without timestamps ahead of later turns.
        return entries.first?.id
    }

    func loadHistory(matching query: String?) async throws -> [Wire.AskHistoryItem] {
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        let history = try await api.send(Endpoints.askHistory(query: query))
        guard accountGeneration == AccountLocalData.generation else { throw CancellationError() }
        return history.filter { !($0.answer ?? "").isEmpty }
    }

    func load() async {
        guard !isBusy, accountGeneration == AccountLocalData.generation else { return }
        let expectedEpoch = epoch
        if wardrobe.items.isEmpty { await wardrobe.load() }
        guard isCurrent(expectedEpoch), !isBusy, !Task.isCancelled else { return }
        if baseOutfit != nil || inspiration != nil, conversationID == nil { return }
        if let saved = bookmark?.conversationID, saved != conversationID || entries.isEmpty {
            await restore(saved)
        } else if let conversationID {
            await refreshStyling(conversationID)
        }
    }

    @discardableResult
    func ask(_ raw: String) -> Bool {
        let question = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, canAsk else { return false }
        let inspirationID = conversationID == nil ? inspiration?.id : nil
        let entry = Entry(
            question: question, state: .asking, conversationID: conversationID,
            expectedRevision: expectedRevision,
            baseOutfitID: baseOutfit?.outfitId,
            inspirationID: inspirationID,
            inspirationOnly: inspirationID != nil && raw == Self.inspirationPrompt
        )
        entries.append(entry)
        Task { await send(entry.id) }
        return true
    }

    /// Photos sent with the message become wardrobe imports and the text their
    /// note, not a question. Before the first answer there is no server
    /// conversation, so those imports stay unlinked in this page only.
    @discardableResult
    func importPhotos(_ images: [UIImage], note: String) -> Bool {
        guard !images.isEmpty, !isRestoring, accountGeneration == AccountLocalData.generation else { return false }
        photoImports.send(images, note: note, conversationID: conversationID)
        return true
    }

    func hasWearFeedback(for styling: Wire.StylingResponse) -> Bool {
        outfitActions.hasWearFeedback(outfitID: styling.outfit.outfitId)
    }

    private func send(_ entryID: UUID) async {
        guard let entry = entries.first(where: { $0.id == entryID }) else { return }
        let expectedEpoch = epoch
        do {
            let answer = try await api.send(Endpoints.ask(
                entry.question, conversationID: entry.conversationID, requestID: entry.requestID,
                expectedRevision: entry.expectedRevision, baseOutfitID: entry.baseOutfitID,
                inspirationID: entry.inspirationID, inspirationOnly: entry.inspirationOnly
            ))
            guard isCurrent(expectedEpoch), let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
            entries[index].state = .answered(
                sessionID: answer.askSessionId, text: answer.answer,
                garments: garments(ids: answer.itemRefs, snapshots: answer.itemRefSnapshots ?? [])
            )
            entries[index].styling = answer.styling
            entries[index].weatherContexts = answer.weatherContexts ?? []
            entries[index].tripIntent = answer.tripIntent
            entries[index].failureReason = answer.failureReason
            entries[index].needsOutfitUpdate = answer.designBrief?.needsOutfitUpdate == true
            baseOutfit = nil
            conversationID = answer.conversationId ?? conversationID
            if let intent = answer.tripIntent, intent.isTrip { tripDays = intent.durationDays }
            if let result = answer.styling { acceptRevision(result) }
            acceptBrief(answer.designBrief)
            if let conversationID { bookmark?.save(conversationID) }
            // A direct reply such as “不买了” can update the linked server
            // choice. Refresh only the purchase records, preserving this turn.
            if let conversationID, !purchaseDecisions.isEmpty {
                await refreshPurchases(conversationID, epoch: expectedEpoch)
            }
        } catch {
            guard isCurrent(expectedEpoch), let index = entries.firstIndex(where: { $0.id == entryID }) else { return }
            if (error as? APIError)?.isFeatureDisabled == true {
                entries[index].state = .unavailable
            } else if (error as? APIError)?.status == 409 {
                entries[index].needsRebase = true
                entries[index].state = .failed("这套已有新修改。先看当前方案，再决定是否重试这句话。")
                if let conversationID { await refreshStyling(conversationID) }
            } else {
                entries[index].state = .failed(userMessage(for: error))
            }
        }
    }

    func retry(_ entry: Entry) async {
        guard !isBusy, !needsLatestVersion,
              let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        if entries[index].needsRebase {
            entries[index].requestID = UUID().uuidString
            entries[index].conversationID = conversationID
            entries[index].expectedRevision = expectedRevision
            entries[index].baseOutfitID = nil
            entries[index].inspirationID = conversationID == nil ? inspiration?.id : nil
            entries[index].inspirationOnly = entries[index].inspirationID != nil && entries[index].inspirationOnly
            entries[index].needsRebase = false
        }
        entries[index].state = .asking
        await send(entry.id)
    }

    func startOver() async {
        guard !isBusy else { return }
        resetConversation()
        await load()
    }

    /// Opening a saved outfit is local context only; the user's first question
    /// creates a design session. No empty prompt or LLM bootstrap is sent.
    func beginDesign(from outfit: Wire.OutfitResponse) {
        if styling?.outfit.outfitId == outfit.outfitId { return }
        resetConversation()
        baseOutfit = outfit
    }

    func beginDesign(from inspiration: Wire.InspirationResponse) {
        resetConversation()
        self.inspiration = inspiration
    }

    func packingRecovery(for entry: Entry) -> Wire.CreatePackingListRequest? {
        guard entry.id == entries.last?.id, let conversationID,
              packingListID == nil, (expectedRevision ?? 0) == 0,
              !needsLatestVersion, !hasUnresolvedQuestion else { return nil }
        return entry.recoveryRequest(conversationID: conversationID)
    }

    func recoverPacking(_ entry: Entry) async {
        guard !isBusy, accountGeneration == AccountLocalData.generation,
              let request = packingRecovery(for: entry) else { return }
        let expectedEpoch = epoch
        let id = await packing.create(request)
        guard isCurrent(expectedEpoch), conversationID == request.conversationId,
              entries.last?.id == entry.id, !Task.isCancelled else { return }
        if let id {
            didCreatePackingList(id)
        } else {
            notice = packing.notice ?? "清单暂时没生成，可以按原要求再试一次。"
        }
    }

    func didCreatePackingList(_ id: String) {
        guard accountGeneration == AccountLocalData.generation, let conversationID,
              packing.list(id)?.conversationId == conversationID else { return }
        packingListID = id
    }

    func refreshSavedDesign() async {
        guard !isBusy, let conversationID else { return }
        await refreshStyling(conversationID)
    }

    /// Capture the owning conversation, epoch and account before opening a
    /// shopping sheet. A late result cannot attach itself to a new dialogue.
    func purchaseReceiver() -> (Wire.WardrobeDecisionResponse) -> Void {
        let expectedEpoch = epoch
        let expectedConversation = conversationID
        return { [weak self] decision in
            guard let self, self.isCurrent(expectedEpoch), let expectedConversation,
                  self.conversationID == expectedConversation,
                  decision.designContext?.conversationId == expectedConversation else { return }
            if let existing = self.purchaseDecisions.first(where: { $0.id == decision.id }),
               (existing.choiceUpdatedAt ?? .distantPast) > (decision.choiceUpdatedAt ?? .distantPast) { return }
            self.purchaseRevision = UUID()
            self.purchaseDecisions.removeAll { $0.id == decision.id }
            self.purchaseDecisions.append(decision)
            self.purchaseDecisions.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        }
    }

    /// Returns whether the active conversation already displays the canonical answer for `sessionID`.
    func hasAnswered(sessionID: String?) -> Bool {
        guard let sessionID, !sessionID.isEmpty else { return false }
        return entries.contains { entry in
            if case let .answered(id, text, _) = entry.state {
                return id == sessionID && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }
    }

    /// Synchronizes a confirmed server conversation into the active Ask timeline without
    /// flashing a full-screen restoration spinner or wiping already-visible entries on transient failure.
    @discardableResult
    func syncConfirmedConversation(
        _ id: String, answerID: String? = nil, prefetched: Wire.AskConversationResponse? = nil,
        preferredEntryID: UUID? = nil
    ) async -> Bool {
        guard accountGeneration == AccountLocalData.generation else { return false }
        if conversationID == id, hasAnswered(sessionID: answerID) {
            return true
        }
        let expectedEpoch = epoch
        let packingRevision = packing.listRevision
        purchaseRevision = UUID()
        let purchasesVersion = purchaseRevision
        let previousConversationID = conversationID
        do {
            // Reuse the already authenticated response used to resolve this
            // exact answer, rather than requesting a second copy that may lag.
            let result: Wire.AskConversationResponse
            if let prefetched { result = prefetched }
            else { result = try await api.send(Endpoints.askConversation(id)) }
            guard isCurrent(expectedEpoch), !Task.isCancelled, result.conversationId == id else { return false }
            guard (result.messages ?? []).contains(where: {
                $0.role == "assistant" && (answerID == nil || $0.askSessionId == answerID)
                    && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) else { return false }
            applyRestoredConversation(
                result,
                previousConversationID: previousConversationID,
                packingRevision: packingRevision,
                purchasesVersion: purchasesVersion,
                preferredAnswerID: answerID,
                preferredEntryID: preferredEntryID
            )
            return true
        } catch {
            return false
        }
    }

    func reopenConversation(_ id: String) async {
        resetConversation()
        await restore(id)
    }

    private func syncPurchases(_ decisions: [Wire.WardrobeDecisionResponse], conversationID: String) {
        purchaseDecisions = decisions.filter { $0.designContext?.conversationId == conversationID }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    private func refreshPurchases(_ id: String, epoch expectedEpoch: UUID) async {
        purchaseRevision = UUID()
        let revision = purchaseRevision
        do {
            let result = try await api.send(Endpoints.askConversation(id))
            guard isCurrent(expectedEpoch), !Task.isCancelled, conversationID == id,
                  revision == purchaseRevision else { return }
            syncPurchases(result.purchaseDecisions ?? [], conversationID: id)
        } catch {
            guard isCurrent(expectedEpoch), !Task.isCancelled else { return }
            notice = "回答已记下，购买记录暂时没刷新。重新打开这段对话时会再读取。"
        }
    }

    private func syncPackingList(_ list: Wire.PackingListResponse?) {
        packingListID = list?.packingListId
        if let list { packing.receive(list) }
    }

    private func resetConversation() {
        epoch = UUID()
        entries = []
        styling = nil
        outfitActions.clearOutfitWear()
        designBrief = nil
        baseOutfit = nil
        inspiration = nil
        conversationID = nil
        tripDays = nil
        packingListID = nil
        purchaseDecisions = []
        purchaseRevision = UUID()
        photoImports.reset()
        restoringID = nil
        restorationFailure = nil
        actionFailure = nil
        needsLatestVersion = false
        isRestoring = false
        isUpdatingDesign = false
        actionRequestIDs = [:]
        retryAction = nil
        bookmark?.save(nil)
    }

    func reopen(_ item: Wire.AskHistoryItem) async {
        guard !isBusy else { return }
        if let id = item.conversationId {
            await restore(id)
        } else {
            resetConversation()
            entries = [Entry(
                createdAt: item.createdAt,
                question: item.question,
                state: .answered(
                    sessionID: item.askSessionId, text: item.answer ?? "",
                    garments: garments(ids: item.itemRefs ?? [], snapshots: item.itemRefSnapshots ?? [])
                ), styling: item.styling, weatherContexts: item.weatherContexts ?? [], tripIntent: item.tripIntent,
                failureReason: item.failureReason
            )]
        }
    }

    func retryRestore() async {
        guard !isBusy else { return }
        if let id = restoringID { await restore(id) }
        else if let conversationID { await refreshStyling(conversationID) }
    }

    func restoreCurrent() async -> Bool {
        guard !isBusy, let conversationID else { return false }
        await restore(conversationID)
        return restorationFailure == nil && !needsLatestVersion
    }

    private func restore(_ id: String) async {
        let expectedEpoch = UUID()
        let packingRevision = packing.listRevision
        purchaseRevision = UUID()
        let purchasesVersion = purchaseRevision
        let previousConversationID = conversationID
        epoch = expectedEpoch
        isRestoring = true
        restoringID = id
        restorationFailure = nil
        defer { if epoch == expectedEpoch { isRestoring = false } }
        do {
            let result = try await api.send(Endpoints.askConversation(id))
            guard isCurrent(expectedEpoch), !Task.isCancelled else { return }
            applyRestoredConversation(
                result,
                previousConversationID: previousConversationID,
                packingRevision: packingRevision,
                purchasesVersion: purchasesVersion
            )
        } catch {
            guard isCurrent(expectedEpoch) else { return }
            if Task.isCancelled { return }
            needsLatestVersion = true
            restorationFailure = userMessage(for: error)
            if [403, 404].contains((error as? APIError)?.status ?? 0) {
                bookmark?.save(nil)
                restoringID = nil
                restorationFailure = "这段对话暂时无法继续，可以重新说说你的想法。"
            }
        }
    }

    private func applyRestoredConversation(
        _ result: Wire.AskConversationResponse,
        previousConversationID: String?,
        packingRevision: UUID,
        purchasesVersion: UUID,
        preferredAnswerID: String? = nil,
        preferredEntryID: UUID? = nil
    ) {
        // Retain identity for already-rendered turns on every hydration.
        let previousIDs: [String: UUID] = previousConversationID == result.conversationId
            ? entries.reduce(into: [:]) { ids, entry in
                if case let .answered(sessionID?, _, _) = entry.state { ids[sessionID] = entry.id }
            } : [:]
        var restored: [Entry] = []
        var question: String?
        for message in result.messages ?? [] {
            if message.role == "user" { question = message.content }
            else if message.role == "assistant" {
                let ids = message.itemRefs ?? message.styling?.outfit.items.map(\.itemId) ?? []
                restored.append(Entry(
                    id: (message.askSessionId != nil && message.askSessionId == preferredAnswerID
                         ? preferredEntryID : nil)
                        ?? message.askSessionId.flatMap { previousIDs[$0] }
                        ?? UUID(uuidString: message.id) ?? UUID(),
                    createdAt: message.createdAt,
                    question: question ?? "调整后的搭配",
                    state: .answered(
                        sessionID: message.askSessionId, text: message.content,
                        garments: garments(ids: ids, snapshots: message.itemRefSnapshots ?? [])
                    ), styling: message.styling, weatherContexts: message.weatherContexts ?? [],
                    tripIntent: message.tripIntent, failureReason: message.failureReason,
                    needsOutfitUpdate: message.designBrief?.needsOutfitUpdate == true
                ))
                question = nil
            }
        }
        entries = restored
        photoImports.restore(
            result.importTasks ?? [], at: restored.last?.createdAt ?? .now,
            keepingLocal: previousConversationID == result.conversationId
        )
        conversationID = result.conversationId
        baseOutfit = nil
        let sourceID = result.designBrief?.constraints.inspirationId ?? result.styling?.constraints.inspirationId
        if inspiration?.id != sourceID { inspiration = nil }
        styling = result.styling
        designBrief = result.designBrief
        tripDays = result.messages?.reversed().first { $0.tripIntent?.isTrip == true }?.tripIntent?.durationDays
        if packingRevision == packing.listRevision || packingList?.conversationId != result.conversationId {
            syncPackingList(result.packingList)
        }
        if purchasesVersion == purchaseRevision || previousConversationID != result.conversationId {
            syncPurchases(result.purchaseDecisions ?? [], conversationID: result.conversationId)
        }
        if let result = result.styling {
            outfitActions.syncOutfit(result.outfit, recommendationDate: result.recommendationDate)
        } else {
            outfitActions.clearOutfitWear()
        }
        bookmark?.save(result.conversationId)
        restorationFailure = nil
        actionFailure = nil
        needsLatestVersion = false
        restoringID = nil
        actionRequestIDs = [:]
        retryAction = nil
    }

    /// Refreshes the authoritative version without discarding a failed question
    /// which the user may want to retry against that new version.
    private func refreshStyling(_ id: String) async {
        let expectedEpoch = epoch
        let previousPackingListID = packingListID
        let packingRevision = packing.listRevision
        purchaseRevision = UUID()
        let purchasesVersion = purchaseRevision
        do {
            let result = try await api.send(Endpoints.askConversation(id))
            guard isCurrent(expectedEpoch), conversationID == id, !Task.isCancelled else { return }
            if let result = result.styling { acceptRevision(result) }
            else if (result.designBrief?.revision ?? 0) >= (expectedRevision ?? 0) {
                styling = nil
                outfitActions.clearOutfitWear()
            }
            acceptBrief(result.designBrief)
            if previousPackingListID == packingListID, packingRevision == packing.listRevision {
                syncPackingList(result.packingList)
            }
            if purchasesVersion == purchaseRevision {
                syncPurchases(result.purchaseDecisions ?? [], conversationID: id)
            }
            needsLatestVersion = false
            restorationFailure = nil
        } catch {
            guard isCurrent(expectedEpoch) else { return }
            if Task.isCancelled { return }
            needsLatestVersion = true
            restorationFailure = "没能读取这套的最新修改。请重试，已经保存的方案仍然保留。"
        }
    }

    func acceptRevision(_ result: Wire.StylingResponse) {
        guard accountGeneration == AccountLocalData.generation else { return }
        if styling?.outfit.outfitId == result.outfit.outfitId {
            // Favorite state can change while a newer brief still awaits its outfit.
            outfitActions.syncFavorite(result.outfit)
        }
        if conversationID == result.conversationId, let expectedRevision, expectedRevision > result.revision { return }
        let isNewRevision = styling?.conversationId != result.conversationId || styling?.revision != result.revision
        styling = result
        designBrief = .init(revision: result.revision, constraints: result.constraints, needsOutfitUpdate: false)
        conversationID = result.conversationId
        outfitActions.syncOutfit(result.outfit, recommendationDate: result.recommendationDate)
        bookmark?.save(result.conversationId)
        actionFailure = nil
        needsLatestVersion = false
        if isNewRevision {
            actionRequestIDs = [:]
            retryAction = nil
        }
    }

    private func acceptBrief(_ result: Wire.DesignBrief?) {
        guard let result, result.revision >= (designBrief?.revision ?? 0) else { return }
        if result.revision != designBrief?.revision {
            actionRequestIDs = [:]
            retryAction = nil
        }
        designBrief = result
    }

    func adopt() async { await perform(.adopt) }
    func toggleLock(_ itemID: String) async { await perform(.toggleLock(itemID)) }
    func removeExclusion(_ itemID: String) async { await perform(.removeExclusion(itemID)) }

    func retryDesignAction() async {
        if let retryAction { await perform(retryAction) }
    }

    private func perform(_ action: DesignAction) async {
        guard !isBusy, !needsLatestVersion, !needsOutfitUpdate, let current = styling else { return }
        let expectedEpoch = epoch
        let revision = expectedRevision ?? current.revision
        let key = "\(current.conversationId)|\(revision)|\(String(describing: action))"
        let requestID = actionRequestIDs[key] ?? UUID().uuidString
        actionRequestIDs[key] = requestID
        retryAction = action
        isUpdatingDesign = true
        actionFailure = nil
        defer { if epoch == expectedEpoch { isUpdatingDesign = false } }
        do {
            let endpoint: Endpoint<Wire.StylingResponse>
            switch action {
            case .adopt:
                endpoint = try Endpoints.adoptStyling(
                    conversationID: current.conversationId, revision: revision,
                    requestID: requestID, date: designConstraints?.targetDate
                )
            case let .toggleLock(itemID):
                var ids = Set(lockedItemIDs)
                if !ids.insert(itemID).inserted { ids.remove(itemID) }
                endpoint = try Endpoints.reviseStylingConstraints(
                    conversationID: current.conversationId, revision: revision,
                    lockedItemIDs: ids.sorted(), requestID: requestID
                )
            case let .removeExclusion(itemID):
                endpoint = try Endpoints.reviseStylingConstraints(
                    conversationID: current.conversationId, revision: revision,
                    excludedItemIDs: excludedItemIDs.filter { $0 != itemID },
                    requestID: requestID
                )
            }
            let result = try await api.send(endpoint)
            guard isCurrent(expectedEpoch) else { return }
            acceptRevision(result)
            onRevision(result)
            if case .adopt = action {
                if let day = result.recommendationDate, day != JournalDay.today {
                    notice = "已安排在\(Garment.day(day) ?? day)，回来还能接着调整"
                } else { notice = "已放到今日，回来还能接着调整" }
            }
        } catch {
            guard isCurrent(expectedEpoch) else { return }
            if (error as? APIError)?.status == 409 {
                retryAction = nil
                await refreshStyling(current.conversationId)
                actionFailure = "这套已有新修改，请根据最新方案重新选择。"
            } else { actionFailure = userMessage(for: error) }
        }
    }

    func canGiveFeedback(_ entry: Entry) -> Bool {
        if case let .answered(sessionID, _, _) = entry.state { return sessionID != nil }
        return false
    }

    func sendFeedback(_ kind: FeedbackKind, for entry: Entry) async {
        guard case let .answered(sessionID?, _, _) = entry.state, entry.feedback == nil else { return }
        let expectedEpoch = epoch
        do {
            _ = try await api.send(Endpoints.askFeedback(sessionID: sessionID, type: kind))
            guard isCurrent(expectedEpoch), let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
            entries[index].feedback = kind
        } catch { if isCurrent(expectedEpoch) { notice = userMessage(for: error) } }
    }

    func itemName(_ id: String) -> String {
        wardrobe.item(id)?.displayName ?? styling?.outfit.items.first(where: { $0.itemId == id })?.title ?? "这件单品"
    }

    private func isCurrent(_ expectedEpoch: UUID) -> Bool {
        epoch == expectedEpoch && accountGeneration == AccountLocalData.generation
    }

    func garments(ids: [String], snapshots: [Wire.AskItemRefSnapshot]) -> [AskGarment] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.compactMap { id in
            if let item = wardrobe.item(id) {
                return AskGarment(id: id, name: item.displayName, imageURL: WardrobeStore.imageURL(item), isInWardrobe: true)
            }
            guard let snapshot = snapshots.first(where: { $0.itemId == id }) else { return nil }
            return AskGarment(
                id: id, name: snapshot.name, imageURL: snapshot.thumbnailUrl.flatMap(URL.init(string:)), isInWardrobe: false
            )
        }
    }
}
