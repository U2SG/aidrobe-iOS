import Foundation
import Testing
@testable import AidrobeKit

private enum WearFixture {
    static let day = "2026-12-02"
    static let next = "2026-12-03"
    static let first = "10000000-0000-4000-8000-000000000001"
    static let second = "10000000-0000-4000-8000-000000000002"
    static let conversation = "20000000-0000-4000-8000-000000000001"

    static func outfit(_ id: String, worn: Bool?, date: String = day) -> String {
        let wear = worn.map { #","wear_state":{"is_worn":\#($0),"worn_date":"\#(date)"}"# } ?? ""
        return #"{"outfit_id":"\#(id)","type":"safe","title":"搭配","reason":"衣橱中可穿","items":[]\#(wear)}"#
    }

    static func decode(_ id: String, worn: Bool?, date: String = day) throws -> Wire.OutfitResponse {
        try JSONCoding.decoder.decode(Wire.OutfitResponse.self, from: Data(outfit(id, worn: worn, date: date).utf8))
    }
}

@Suite struct OutfitWearStatusTests {
    @Test func freshTodayAndAskUseDatedServerStateAndWearReadsTheReceipt() async throws {
        let day = WearFixture.day
        let first = WearFixture.first
        let second = WearFixture.second
        let conversation = WearFixture.conversation
        let outfits = [WearFixture.outfit(first, worn: true), WearFixture.outfit(second, worn: false)]
        let transport = StubTransport { request in
            switch request.url?.path {
            case "/v1/recommendations/today":
                #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
                return (200, #"{"code":0,"data":{"recommendation_date":"\#(day)","status":"ready","outfits":[\#(outfits.joined(separator: ","))]}}"#)
            case "/v1/ask/conversations/\(conversation)":
                #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
                return (200, """
                    {"conversation_id":"\(conversation)","title":"设计","styling":{"conversation_id":"\(conversation)",
                     "revision":2,"status":"adopted","outfit":\(outfits[0]),"constraints":{},"recommendation_date":"\(day)"}}
                    """)
            case "/v1/recommendations/outfits/\(second)/wear":
                if request.httpMethod == "DELETE" {
                    let url = try #require(request.url)
                    #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [
                        URLQueryItem(name: "worn_date", value: day)
                    ])
                    #expect(request.httpBody == nil)
                    return (200, #"{"code":0,"data":{"success":true,"removed":false,"worn_date":"\#(day)"}}"#)
                }
                #expect(request.httpMethod == "POST")
                let body = try #require(request.httpBody)
                let payload = try JSONCoding.decoder.decode(Wire.WearOutfitRequest.self, from: body)
                #expect(payload.wornDate == nil)
                return (200, #"{"code":0,"data":{"success":true,"recorded":false,"worn_date":"\#(day)"}}"#)
            default:
                return (404, "{}")
            }
        }
        let client = APIClient(
            environment: AppEnvironment(stage: .development, apiBaseURL: URL(string: "https://api.example.test")!, devUserID: "dev"),
            tokens: TokenStore(store: InMemorySecureStore()), transport: transport
        )
        let today = try await client.send(Endpoints.today())
        var state = OutfitWearStatus()
        // The device's local date may differ from the account's action date.
        state.display(today.outfits ?? [], on: today.recommendationDate, surface: .today,
                      deviceDay: WearFixture.next, locallyWorn: [second])
        #expect(state.wornIDs == [first])
        let alreadyWorn = state.begin(first, displayedDay: day, deviceDay: WearFixture.next)
        #expect(alreadyWorn == nil)
        let started = state.begin(second, displayedDay: day, deviceDay: WearFixture.next)
        let action = try #require(started)
        let duplicate = state.begin(second, displayedDay: day, deviceDay: WearFixture.next)
        #expect(duplicate == nil)
        let receipt = try await client.send(Endpoints.markWorn(outfitID: action.outfitID))
        #expect(receipt.recorded == false)
        let confirmed = state.finish(action, receipt: receipt, deviceDay: WearFixture.next)
        #expect(confirmed == day)
        #expect(state.wornIDs == [first, second])
        let undo = state.begin(second, displayedDay: day, deviceDay: WearFixture.next, worn: false)
        let undoAction = try #require(undo)
        let duplicateUndo = state.begin(second, displayedDay: day, deviceDay: WearFixture.next, worn: false)
        #expect(duplicateUndo == nil)
        let removal = try await client.send(Endpoints.undoWear(outfitID: undoAction.outfitID, wornDate: undoAction.day))
        #expect(!removal.removed)
        let undoneDay = state.finish(undoAction, success: removal.success, wornDate: removal.wornDate, deviceDay: WearFixture.next)
        #expect(undoneDay == day && state.wornIDs == [first])
        #expect(state.canMark(second, deviceDay: WearFixture.next))

        let result = try await client.send(Endpoints.askConversation(conversation))
        let styling = try #require(result.styling)
        var otherDevice = OutfitWearStatus()
        otherDevice.display([styling.outfit], on: styling.recommendationDate, deviceDay: day, locallyWorn: [])
        #expect(otherDevice.wornIDs == [first])
    }

    @Test func missingStateUsesTheLedgerOnlyForThatOutfitAndPreviewCannotMark() throws {
        let day = WearFixture.day
        let next = WearFixture.next
        let first = try WearFixture.decode(WearFixture.first, worn: nil)
        let second = try WearFixture.decode(WearFixture.second, worn: false)
        var state = OutfitWearStatus()
        state.display([first, second], on: day, deviceDay: day, locallyWorn: [first.outfitId, second.outfitId])
        #expect(state.wornIDs == [first.outfitId])
        state.display([second], on: next, surface: .tomorrowPreview, deviceDay: day, locallyWorn: [second.outfitId])
        #expect(state.wornIDs.isEmpty)
        let previewWrite = state.begin(second.outfitId, displayedDay: next, deviceDay: day)
        #expect(previewWrite == nil)
        let tomorrow = try WearFixture.decode(second.outfitId, worn: true, date: next)
        state.display([tomorrow], on: next, surface: .tomorrowPreview, deviceDay: day, locallyWorn: [])
        #expect(state.isWorn(second.outfitId, deviceDay: day))
        #expect(!state.offersWear(second.outfitId, deviceDay: day))
    }

    @Test func fallbackLookCanBeWornAndUndoneOnTheAccountActionDay() throws {
        let yesterday = WearFixture.day
        let today = WearFixture.next
        let first = try WearFixture.decode(WearFixture.first, worn: true, date: today)
        let second = try WearFixture.decode(WearFixture.second, worn: false, date: today)
        var state = OutfitWearStatus()
        state.display([first, second], on: yesterday, surface: .today, deviceDay: today, locallyWorn: [second.outfitId])
        #expect(state.wornIDs == [first.outfitId])
        #expect(state.canSetWorn(false, for: first.outfitId, displayedDay: yesterday, deviceDay: today))
        #expect(state.canMark(second.outfitId, deviceDay: today))
        let started = state.begin(second.outfitId, displayedDay: yesterday, deviceDay: today)
        let mark = try #require(started)
        #expect(mark.day == today)
        let confirmed = state.finish(mark, receipt: .init(success: true, wornDate: today), deviceDay: today)
        #expect(confirmed == today && state.isWorn(second.outfitId, deviceDay: today))
        let undo = state.begin(second.outfitId, displayedDay: yesterday, deviceDay: today, worn: false)
        let undoAction = try #require(undo)
        #expect(undoAction.day == today)
        let failedUndo = state.finish(undoAction, success: false, wornDate: nil, deviceDay: today)
        #expect(failedUndo == nil && state.isWorn(second.outfitId, deviceDay: today))
        let retry = state.begin(second.outfitId, displayedDay: yesterday, deviceDay: today, worn: false)
        let undoRetry = try #require(retry)
        let undone = state.finish(undoRetry, success: true, wornDate: today, deviceDay: today)
        #expect(undone == today && state.wornIDs == [first.outfitId])
        state.display([first], on: yesterday, surface: .adoptedOutfit, deviceDay: today, locallyWorn: [])
        #expect(state.wornIDs.isEmpty)
        let legacy = try WearFixture.decode(first.outfitId, worn: nil)
        state.display([legacy], on: yesterday, surface: .today, deviceDay: today, locallyWorn: [first.outfitId])
        #expect(state.wornIDs.isEmpty)
    }

    @Test func failureCanRetryAndLateSuccessDoesNotMarkTheReplacement() throws {
        let day = WearFixture.day
        let first = try WearFixture.decode(WearFixture.first, worn: false)
        let second = try WearFixture.decode(WearFixture.second, worn: false)
        var state = OutfitWearStatus()
        state.display([first], on: day, deviceDay: day, locallyWorn: [])
        let started = state.begin(first.outfitId, displayedDay: day, deviceDay: day)
        let failed = try #require(started)
        let failedDay = state.finish(failed, receipt: nil, deviceDay: day)
        #expect(failedDay == nil)
        let restarted = state.begin(first.outfitId, displayedDay: day, deviceDay: day)
        let retry = try #require(restarted)
        state.display([second], on: day, deviceDay: day, locallyWorn: [])
        let confirmed = state.finish(retry, receipt: .init(success: true, wornDate: day), deviceDay: day)
        #expect(confirmed == day)
        #expect(state.wornIDs.isEmpty)
        #expect(state.canMark(second.outfitId, deviceDay: day))
    }

    @Test func lateAcknowledgementUsesTheReceiptDayAndNeverGuessesAcrossMidnight() throws {
        let day = WearFixture.day
        let next = WearFixture.next
        let id = WearFixture.first
        let yesterday = try WearFixture.decode(id, worn: nil)
        let current = try WearFixture.decode(id, worn: false, date: next)
        for receiptDay in [day, next, nil] {
            var state = OutfitWearStatus()
            state.display([yesterday], on: day, deviceDay: day, locallyWorn: [])
            let started = state.begin(id, displayedDay: day, deviceDay: day)
            let action = try #require(started)
            state.display([current], on: next, deviceDay: next, locallyWorn: [])
            let concurrent = state.begin(id, displayedDay: next, deviceDay: next)
            #expect(concurrent == nil)
            let receipt = Wire.WearOutfitResponse(success: true, wornDate: receiptDay)
            let confirmed = state.finish(action, receipt: receipt, deviceDay: next)
            #expect(confirmed == receiptDay)
            let staleTap = state.begin(id, displayedDay: day, deviceDay: next)
            #expect(staleTap == nil)
            #expect(state.wornIDs.isEmpty)
            #expect(state.canMark(id, deviceDay: next))
        }
    }

    @Test func bothSurfacesShareOnlyTheirAccountsPendingWriteAndLegacyFailureCanRetry() throws {
        let day = WearFixture.day
        let id = WearFixture.first
        let outfit = try WearFixture.decode(id, worn: nil)
        let pending = OutfitWearStatus.PendingActions()
        var today = OutfitWearStatus(pending: pending)
        var ask = OutfitWearStatus(pending: pending)
        var otherAccount = OutfitWearStatus()
        today.display([outfit], on: day, surface: .today, deviceDay: day, locallyWorn: [])
        ask.display([outfit], on: day, deviceDay: day, locallyWorn: [])
        otherAccount.display([outfit], on: day, deviceDay: day, locallyWorn: [])
        let started = today.begin(id, displayedDay: day, deviceDay: day)
        let action = try #require(started)
        #expect(!ask.canMark(id, deviceDay: day))
        #expect(otherAccount.canMark(id, deviceDay: day))
        let refused = today.finish(action, receipt: .init(success: false), deviceDay: day)
        #expect(refused == nil)
        #expect(today.wornIDs.isEmpty)
        let restarted = ask.begin(id, displayedDay: day, deviceDay: day)
        let retry = try #require(restarted)
        let legacy = ask.finish(retry, receipt: .init(success: true), deviceDay: day)
        #expect(legacy == day)
        #expect(ask.wornIDs == [id])
        #expect(otherAccount.wornIDs.isEmpty)
    }
}
