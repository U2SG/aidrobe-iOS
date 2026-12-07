import AidrobeKit
import SwiftUI

@main
struct AidrobeApp: App {
    @State private var model = AppModel()

    init() {
        Typography.shared.install()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                #if DEBUG
                .importDemo()
                #endif
                .environment(model)
                .tint(Color.accent)
        }
    }
}

/// App-wide session state. The navigation gate is the onboarding flag; any
/// expired or deactivated session also returns the user to Welcome.
@MainActor
@Observable
final class AppModel {
    let environment: AppEnvironment
    let tokens: TokenStore
    let api: APIClient
    let wardrobe: WardrobeStore

    private(set) var onboardingCompleted: Bool {
        didSet { UserDefaults.standard.set(onboardingCompleted, forKey: Self.onboardingKey) }
    }

    private(set) var sessionNotice: String?
    private(set) var accountDataGeneration: UUID = AccountLocalData.generation
    private(set) var stylingChange = UUID()
    private(set) var askNavigationChange = UUID()
    private(set) var todayChange = UUID()
    private(set) var favoritesChange = UUID()
    private(set) var pendingWear = OutfitWearStatus.PendingActions()
    var selectedTab: AppTab = .today
    /// Opt-in account setting: show purchase prices and cost per wear. Off until loaded.
    private(set) var tracksItemCosts = false
    private var preferencesGeneration: UUID?
    /// One album scan per signed-in account: its uploads keep going (and stay
    /// visible) when the page closes, and stop at sign-out.
    private var albumScanModel: AlbumScanModel?
    var outfitToDiscuss: Wire.OutfitResponse?
    var inspirationToDiscuss: Wire.InspirationResponse?
    var conversationToDiscuss: String?

    private final class WeakDurableController {
        weak var value: DurableAskController?
        init(_ value: DurableAskController) { self.value = value }
    }

    private var registeredDurableControllers: [ObjectIdentifier: WeakDurableController] = [:]
    private var accountTeardown: (id: UUID, task: Task<Void, Never>)?
    private let clearLocalAccountDataHandler: @MainActor () async -> Void

    func registerDurableAskController(_ controller: DurableAskController) {
        pruneDurableControllers()
        registeredDurableControllers[ObjectIdentifier(controller)] = WeakDurableController(controller)
    }

    func unregisterDurableAskController(_ controller: DurableAskController) {
        registeredDurableControllers.removeValue(forKey: ObjectIdentifier(controller))
        pruneDurableControllers()
    }

    private func pruneDurableControllers() {
        registeredDurableControllers = registeredDurableControllers.filter { $0.value.value != nil }
    }

    private func invalidateRegisteredDurableControllers() async {
        let active = registeredDurableControllers.values.compactMap(\.value)
        registeredDurableControllers.removeAll()
        for controller in active {
            await controller.invalidateForAccountChange()
        }
    }

    var durableAccountID: String? {
        ConversationBookmark.accountID(
            accessToken: tokens.tokens?.accessToken,
            developmentUserID: environment.allowsDevLogin ? environment.devUserID : nil
        )
    }

    var conversationBookmark: ConversationBookmark? {
        guard let accountID = durableAccountID else { return nil }
        return ConversationBookmark(accountID: accountID, server: environment.apiBaseURL)
    }

    func stylingDidChange(_ styling: Wire.StylingResponse) {
        conversationBookmark?.save(styling.conversationId)
        stylingChange = UUID()
        if styling.status == .adopted { todayChange = UUID() }
    }

    func favoritesDidChange() {
        favoritesChange = UUID()
        outfitActionsDidChange()
    }

    func outfitActionsDidChange() {
        todayChange = UUID()
        stylingChange = UUID()
    }

    func discussOutfit(_ outfit: Wire.OutfitResponse) {
        conversationToDiscuss = nil
        inspirationToDiscuss = nil
        outfitToDiscuss = outfit
        openAsk()
    }

    func discussInspiration(_ inspiration: Wire.InspirationResponse) {
        conversationToDiscuss = nil
        outfitToDiscuss = nil
        inspirationToDiscuss = inspiration
        openAsk()
    }

    func discussConversation(_ conversationID: String) {
        outfitToDiscuss = nil
        inspirationToDiscuss = nil
        conversationToDiscuss = conversationID
        openAsk()
    }

    private func openAsk() {
        askNavigationChange = UUID()
        stylingChange = UUID()
        selectedTab = .ask
    }

    /// Loads account-level display preferences once per signed-in account.
    func loadPreferencesIfNeeded() async {
        let generation = AccountLocalData.generation
        guard preferencesGeneration != generation,
              let settings = try? await api.send(Endpoints.settings()),
              generation == AccountLocalData.generation else { return }
        preferencesGeneration = generation
        tracksItemCosts = settings.trackItemCosts ?? false
    }

    /// Optimistic; reverts when the server refuses.
    func setTracksItemCosts(_ on: Bool) async {
        let previous = tracksItemCosts
        tracksItemCosts = on
        do {
            let settings = try await api.send(Endpoints.updateSettings(.init(trackItemCosts: on)))
            tracksItemCosts = settings.trackItemCosts ?? on
        } catch {
            tracksItemCosts = previous
        }
    }

    private static let onboardingKey = "aidrobe.onboarding.completed"

    init(
        environment: AppEnvironment = .current,
        tokens: TokenStore = TokenStore(store: KeychainStore()),
        transport: any HTTPTransport = URLSessionTransport(),
        clearLocalAccountData: @escaping @MainActor () async -> Void = { AccountLocalData.clear() }
    ) {
        self.environment = environment
        self.tokens = tokens
        self.clearLocalAccountDataHandler = clearLocalAccountData
        self.onboardingCompleted = UserDefaults.standard.bool(forKey: Self.onboardingKey)

        let relay = SessionRelay()
        self.api = APIClient(environment: environment, tokens: tokens, transport: transport) { event in
            let generation = tokens.generation
            Task { @MainActor in
                guard tokens.generation == generation, tokens.tokens == nil else { return }
                await relay.model?.handle(event)
            }
        }
        self.wardrobe = WardrobeStore(api: api)
        relay.model = self
    }

    func completeOnboarding() {
        sessionNotice = nil
        onboardingCompleted = true
    }

    func albumScan() -> AlbumScanModel {
        if let model = albumScanModel { return model }
        let model = AlbumScanModel(api: api)
        albumScanModel = model
        return model
    }

    /// Invalidates active Durable Ask sessions BEFORE clearing tokens and deleting local storage.
    /// Safe to invoke from manual sign-out, account deletion, or token expiry/deactivation.
    func signOut() async {
        await runSerializedTeardown {
            self.albumScanModel?.cancel()
            self.albumScanModel = nil
            await self.invalidateRegisteredDurableControllers()
            self.tokens.clear()
            self.wardrobe.reset()
            await self.clearLocalAccountDataHandler()
            self.accountDataGeneration = AccountLocalData.generation
            self.pendingWear = .init()
            self.outfitToDiscuss = nil
            self.inspirationToDiscuss = nil
            self.conversationToDiscuss = nil
            self.selectedTab = .today
            self.onboardingCompleted = false
        }
    }

    /// Invalidates active Durable Ask sessions BEFORE deleting local Durable/account caches,
    /// publishes the updated `accountDataGeneration` so persistent tabs (like Ask) recreate
    /// clean controllers/models, and reloads the wardrobe.
    func clearAccountData() async {
        await runSerializedTeardown {
            self.albumScanModel?.cancel()
            self.albumScanModel = nil
            await self.invalidateRegisteredDurableControllers()
            self.wardrobe.reset()
            await self.clearLocalAccountDataHandler()
            self.accountDataGeneration = AccountLocalData.generation
            self.pendingWear = .init()
            self.outfitToDiscuss = nil
            self.inspirationToDiscuss = nil
            self.conversationToDiscuss = nil
            await self.wardrobe.load()
        }
    }

    private func runSerializedTeardown(_ work: @escaping @MainActor () async -> Void) async {
        while let existing = accountTeardown {
            await existing.task.value
        }
        let token = UUID()
        let task = Task { @MainActor in
            await work()
        }
        accountTeardown = (token, task)
        await task.value
        if accountTeardown?.id == token {
            accountTeardown = nil
        }
    }

    func handle(_ event: SessionEvent) async {
        sessionNotice = switch event {
        case .expired: "登录已过期，请重新登录"
        case .deactivated: "账号已注销"
        }
        await signOut()
    }
}

/// Lets the API client's session callback reach the model created after it.
private final class SessionRelay: @unchecked Sendable {
    @MainActor weak var model: AppModel?
}
