import AidrobeKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Ask the wardrobe a question. Each question leads into the answer and the
/// garments it names. `tools` is a slot under the suggestions for neighbouring
/// entries (purchase check, packing).
struct AskView<Tools: View>: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model: AskModel?
    @State private var durable: DurableAskController?
    @State private var loadedAccountGeneration: UUID?
    @State private var dismissedInterruptRunID: String?
    @State private var draft = ""
    @State private var tripSheet: AskTripSheetPresentation?
    @State private var createdTrip: String?
    @State private var openedTrip: String?
    @State private var shopping: AskShoppingPresentation?
    @State private var purchaseToReveal: (conversationID: String, decisionID: String)?
    @State private var showsHistory = false
    @State private var showsMaterialHistory = false
    @State private var showsCurrentOutfit = true
    @State private var scrollPosition = ScrollPosition(idType: AskScrollTarget.self)
    /// Turns whose question has scrolled up to the pinned bar.
    @State private var passedTurns: Set<UUID> = []
    @State private var isAtBottom = false
    @State private var followsSubmittedTurn = false
    @State private var showPendingRetry = false
    /// The question last picked on the rail. It stays current until the page is
    /// dragged by hand, because a jump near the end cannot always bring it to the top.
    @State private var pickedTurn: UUID?
    @State private var topInset: CGFloat = 0
    @State private var pickerItems: [PhotosPickerItem] = []
    /// Photos attached to the next message; sending imports them.
    @State private var attachments: [AskAttachment] = []
    @State private var documentMaterials: [AskComposerDocument] = []
    @State private var referenceImages: [AskComposerReferenceImage] = []
    @State private var referencePickerItem: PhotosPickerItem?
    @State private var showsReferencePhotoPicker = false
    @State private var referencePickerGeneration: UUID?
    @State private var showsDocumentPicker = false
    @State private var documentPickerGeneration: UUID?
    @State private var documentReadToken: UUID?
    @State private var materialError: String?
    @State private var retainReferenceMaterials = false
    @State private var removeMaterialSource: String?
    @FocusState private var isTyping: Bool
    private let tools: Tools

    init(@ViewBuilder tools: () -> Tools) {
        self.tools = tools()
    }

    private let suggestions = ["今天降温了，怎么穿", "周五面试穿什么", "哪些衣服很久没穿了", "周末出门两天带什么"]

    var body: some View {
        applyDurableBindings(to: baseContent)
    }

    private var baseContent: some View {
        // ZStack, not Group: the task that creates the model must attach to something.
        ZStack {
            if let model { page(model) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.background)
        .toolbar(.hidden, for: .navigationBar)
        .photosPicker(isPresented: $showsReferencePhotoPicker, selection: $referencePickerItem, matching: .images)
        .onChange(of: referencePickerItem) { _, item in
            guard let item, let generation = referencePickerGeneration,
                  generation == app.accountDataGeneration, documentReadToken == nil else { return }
            referencePickerGeneration = nil
            referencePickerItem = nil
            let token = UUID()
            documentReadToken = token
            Task { await attachReferenceImage(item, token: token, generation: generation) }
        }
        .fileImporter(
            isPresented: $showsDocumentPicker,
            allowedContentTypes: allowedDocumentTypes,
            allowsMultipleSelection: true
        ) { result in
            // The picker can return after sign-out or a conversation change.
            // Admit its result only for the composer/account that opened it.
            guard let generation = documentPickerGeneration,
                  generation == app.accountDataGeneration else { return }
            documentPickerGeneration = nil
            switch result {
            case let .success(urls):
                let token = UUID()
                documentReadToken = token
                Task { await attachDocuments(urls, token: token, generation: generation) }
            case .failure: materialError = "无法读取文件，请重新选择。"
            }
        }
        .navigationDestination(for: String.self) { ItemDetailView(itemID: $0) }
        .navigationDestination(for: Wire.StylingResponse.self) { styling in
            if let model { HistoricalStylingCard(model: model, styling: styling) }
        }
        .navigationDestination(for: AskPackingRoute.self) { route in
            if let model {
                PackingListDetailView(listID: route.listID, model: model.packing)
                    .toolbar(.visible, for: .navigationBar)
            }
        }
        .navigationDestination(item: $openedTrip) { id in
            if let model {
                PackingListDetailView(listID: id, model: model.packing)
                    .toolbar(.visible, for: .navigationBar)
            }
        }
        .sheet(isPresented: $showsHistory) {
            if let model {
                AskHistorySheet(model: model) { item in
                    if item.conversationId == nil || item.conversationId != model.conversationID {
                        clearComposer()
                    }
                    Task {
                        await model.reopen(item)
                        if let durable, durable.isDurableAskActive {
                            if let convID = item.conversationId ?? model.conversationID {
                                await durable.attachConversation(id: convID)
                            } else {
                                await durable.detach()
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showsMaterialHistory) {
            if let durable {
                AskMaterialHistorySheet(controller: durable)
            }
        }
        .sheet(item: $tripSheet, onDismiss: {
            guard let id = createdTrip else { return }
            createdTrip = nil
            guard let model, let list = model.packing.list(id),
                  list.conversationId == nil || list.conversationId == model.conversationID else { return }
            if model.packingListID == id {
                scrollPosition.scrollTo(id: AskScrollTarget.packingList(id), anchor: .center)
            }
            openedTrip = id
        }) { presentation in
            if let model {
                NewTripSheet(model: model.packing, source: presentation.source, intent: presentation.intent) { id in
                    guard self.model === model, loadedAccountGeneration == app.accountDataGeneration else { return }
                    model.didCreatePackingList(id)
                    createdTrip = id
                }
            }
        }
        .sheet(item: $shopping, onDismiss: {
            let target = purchaseToReveal
            purchaseToReveal = nil
            if let target, model?.conversationID == target.conversationID,
               model?.purchaseDecisions.contains(where: { $0.id == target.decisionID }) == true {
                scrollPosition.scrollTo(id: AskScrollTarget.purchase(target.decisionID), anchor: .center)
            }
            Task { await model?.refreshSavedDesign() }
        }) { presentation in
            NavigationStack {
                ShouldIBuyView(
                    source: presentation.source, decisionID: presentation.decisionID,
                    onDecision: presentation.onDecision,
                    onContinue: { conversationID in
                        shopping = nil
                        if model?.conversationID != conversationID { app.discussConversation(conversationID) }
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { shopping = nil }
                    }
                }
            }
        }
    }

    private var presentedInterruptBinding: Binding<ProjectedRun?> {
        Binding(
            get: {
                guard let run = durable?.activeInterruptedRun,
                      run.runId != dismissedInterruptRunID else { return nil }
                return run
            },
            set: { newValue in
                if newValue == nil, let current = durable?.activeInterruptedRun {
                    dismissedInterruptRunID = current.runId
                }
            }
        )
    }

    private func applyDurableBindings<Content: View>(to content: Content) -> some View {
        content
            .sheet(item: presentedInterruptBinding) { interruptedRun in
                if let durable {
                    DurableInterruptSheet(interruptedRun: interruptedRun, controller: durable)
                }
            }
            .task(id: AskLoadKey(stylingChange: app.stylingChange, accountDataGeneration: app.accountDataGeneration)) {
                await initializeAndLoad()
            }
            .onChange(of: app.accountDataGeneration) { _, _ in
                resetForAccountDataChange()
            }
            .onAppear { durable?.isViewVisible = true }
            .onDisappear { durable?.isViewVisible = false }
            .onChange(of: scenePhase) { _, phase in
                guard let durable else { return }
                switch phase {
                case .background:
                    Task { await durable.enterBackground() }
                case .active:
                    Task { await durable.enterForeground() }
                default:
                    break
                }
            }
            .onChange(of: model?.conversationID) { _, newID in
                guard let durable, durable.isDurableAskActive, let newID,
                      !(durable.hasUnsettledSubmission && durable.activeThreadID == nil) else { return }
                Task { await durable.attachConversation(id: newID) }
            }
            .onChange(of: referenceMaterialCount) { _, count in
                if count == 0 { retainReferenceMaterials = false }
            }
            .onChange(of: durable?.activeThreadID) { _, _ in
                showsMaterialHistory = false
            }
            .onChange(of: durable?.materialScope?.sourceRunID) { _, source in
                if removeMaterialSource != source { removeMaterialSource = nil }
            }
            .onChange(of: durable?.activeInterruptedRun?.runId) { _, runID in
                if runID != dismissedInterruptRunID {
                    dismissedInterruptRunID = nil
                }
            }
            .task { await app.loadPreferencesIfNeeded() }
    }

    private func resetForAccountDataChange() {
        if let existing = durable {
            app.unregisterDurableAskController(existing)
            Task { await existing.invalidateForAccountChange() }
        }
        durable = nil
        model = nil
        loadedAccountGeneration = nil
        createdTrip = nil
        openedTrip = nil
        tripSheet = nil
        dismissedInterruptRunID = nil
        draft = ""
        attachments = []
        documentMaterials = []
        retainReferenceMaterials = false
        removeMaterialSource = nil
        showsMaterialHistory = false
        referenceImages = []
        referencePickerItem = nil
        referencePickerGeneration = nil
        showsReferencePhotoPicker = false
        documentPickerGeneration = nil
        documentReadToken = nil
        materialError = nil
        showsDocumentPicker = false
        passedTurns = []
        pickedTurn = nil
        followsSubmittedTurn = false
        showPendingRetry = false
    }

    private func initializeAndLoad() async {
        let currentGeneration = app.accountDataGeneration
        if loadedAccountGeneration != currentGeneration || durable?.isInvalidated == true {
            resetForAccountDataChange()
        }
        if model == nil {
            let created = AskModel(
                api: app.api, wardrobe: app.wardrobe, bookmark: app.conversationBookmark,
                onRevision: app.stylingDidChange, onFavoritesChange: app.favoritesDidChange,
                onWearChange: app.outfitActionsDidChange, pendingWear: app.pendingWear
            )
            model = created
            loadedAccountGeneration = currentGeneration
            if let accountID = app.durableAccountID {
                let controller = DurableAskController(
                    api: app.api,
                    wardrobe: app.wardrobe,
                    accountID: accountID
                )
                controller.resolveGarments = { [weak created] ids in
                    created?.garments(ids: ids, snapshots: []) ?? []
                }
                controller.visibleStylingItemIDs = { [weak created] in
                    Set(created?.styling?.outfit.items.map(\.itemId) ?? [])
                }
                controller.onConfirmedConversation = { [weak created, weak controller] conversationID, answerID, response in
                    let preferred = controller?.submittedTurnAwaitingProjection == false
                        ? controller?.submittedTurn?.entryID : nil
                    _ = await created?.syncConfirmedConversation(
                        conversationID, answerID: answerID, prefetched: response, preferredEntryID: preferred
                    )
                }
                app.registerDurableAskController(controller)
                durable = controller
            }
        }
        if let durable {
            durable.isViewVisible = true
            await durable.probeCapabilities()
        }
        guard !Task.isCancelled, app.accountDataGeneration == currentGeneration else { return }
        if let conversationID = app.conversationToDiscuss {
            await model?.reopenConversation(conversationID)
            guard !Task.isCancelled else { return }
            if app.conversationToDiscuss == conversationID { app.conversationToDiscuss = nil }
            if let durable, durable.isDurableAskActive {
                await durable.attachConversation(id: conversationID)
            }
            // Keep a failed explicit handoff visible. Loading the previous
            // bookmark here could make another conversation look successful.
            return
        } else if let inspiration = app.inspirationToDiscuss {
            model?.beginDesign(from: inspiration)
            app.inspirationToDiscuss = nil
            draft = AskModel.inspirationPrompt
            isTyping = true
        } else if let outfit = app.outfitToDiscuss {
            model?.beginDesign(from: outfit)
            app.outfitToDiscuss = nil
        }
        if let durable,
           model?.baseOutfit == nil, model?.usesInspiration != true,
           await durable.restoreActiveSubmission() {
            await model?.load()
            return
        }
        await model?.load()
        if let durable, durable.isDurableAskActive, let id = model?.conversationID {
            await durable.attachConversation(id: id)
        }
    }

    private func page(_ model: AskModel) -> some View {
        @Bindable var model = model
        @Bindable var actions = model.outfitActions
        let presentation = AskGarmentPresentation(
            entries: model.entries,
            answerID: durable?.confirmedAnswerID ?? durable?.resolvedAnswer?.answerID,
            projectedGarments: durable?.recommendedGarments ?? [],
            currentOutfitID: model.styling?.outfit.outfitId,
            currentOutfitItemIDs: Set(model.styling?.outfit.items.map(\.itemId) ?? [])
        )
        let provisional = durable?.provisionalEntry(
            canonicalEntryID: presentation.answerEntryID, garments: presentation.pendingGarments
        )
        let executionDetails = durable.flatMap { controller in
            AskExecutionDetails(
                runs: controller.runs,
                requestedRunID: controller.submittedTurn?.runID ?? controller.historyProcessRunID,
                awaitingRequestedRun: controller.hasUnsettledSubmission && controller.submittedRun == nil,
                isLiveSubmission: controller.submittedTurn != nil
            )
        }
        let executionEntryID = provisional?.id ?? (
            durable?.submittedTurnAwaitingProjection == true ? nil : presentation.answerEntryID
        )
        let destination = presentation.destination(for: durable?.focusedGarmentID)
        let questionCrossingY = topInset + 24
        let focusRequest = durable.flatMap { controller in
            destination.map {
                let target = if $0 == .pending, let provisional {
                    AskScrollTarget.answerGarments(provisional.id)
                } else {
                    $0.scrollTarget
                }
                return AskFocusScrollRequest(nonce: controller.focusRequestNonce, target: target)
            }
        }
        let streamScrollKey = AskStreamScrollKey(
            runID: durable?.submittedTurn?.runID,
            messageID: durable?.currentTurnProjectedMessages.last?.id,
            contentLength: durable?.currentTurnProjectedMessages.last?.content.count ?? 0,
            followsSubmittedTurn: followsSubmittedTurn && focusRequest == nil
                && (presentation.answerEntryID == nil || durable?.submittedTurnAwaitingProjection == true)
        )
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.section) {
                    header(model)
                    if model.usesInspiration { inspirationReference(model) }
                    if let base = model.baseOutfit, model.entries.isEmpty {
                        VStack(alignment: .leading, spacing: Spacing.control) {
                            SectionHeading(title: "从这一套接着聊")
                            Text(base.title).font(.display(22, relativeTo: .title2))
                            OutfitBoard(items: model.outfitActions.boardItems(for: base, useOriginalPhotoFallback: true))
                            Text("想保留哪件，或者哪里想调整？")
                                .font(.subheadline).foregroundStyle(Color.secondaryLabel)
                        }
                    }
                    if model.isRestoring { ProgressView("正在取回这段对话…") }
                    if let failure = model.restorationFailure {
                        VStack(alignment: .leading, spacing: Spacing.tight) {
                            Text(failure).font(.subheadline).foregroundStyle(Color.secondaryLabel)
                            if model.canRetryRestore {
                                Button("重新读取") { Task { await model.retryRestore() } }
                                    .buttonStyle(.glass)
                                    .disabled(model.isBusy)
                            }
                        }
                    }
                    if model.styling != nil || model.designBrief != nil {
                        currentDesign(model, focusedGarmentID: destination == .currentOutfit ? durable?.focusedGarmentID : nil)
                            .id(AskScrollTarget.currentOutfit)
                    }
                    ForEach(timeline(for: model, provisional: provisional)) { item in
                        switch item {
                        case let .turn(entry):
                            AskEntryView(
                                entry: entry, model: model,
                                garments: provisional?.id == entry.id
                                    ? (durable?.submittedTurnAwaitingProjection == true ? [] : presentation.pendingGarments)
                                    : presentation.garments(for: entry),
                                isDurableAnswer: presentation.answerEntryID == entry.id || provisional?.id == entry.id,
                                executionDetails: executionEntryID == entry.id ? executionDetails : nil,
                                focusedGarmentID: destination == .answer(entry.id)
                                    || (provisional?.id == entry.id && destination == .pending) ? durable?.focusedGarmentID : nil,
                                isProvisional: provisional?.id == entry.id,
                                isResolving: provisional?.id == entry.id && durable?.isResolvingAnswer == true,
                                resolutionError: provisional?.id == entry.id && durable?.submittedTurnAwaitingProjection == false
                                    ? durable?.answerResolutionError : nil,
                                onRetryResolution: { durable?.retryResolveConfirmedAnswer() },
                                allowRecovery: durable?.hasUnsettledSubmission != true && durable?.isSending != true,
                                onEditQuestion: {
                                    guard draft.isEmpty, attachments.isEmpty else {
                                        model.notice = "输入框里还有草稿，先保留你写的内容。"
                                        return
                                    }
                                    draft = entry.question
                                    isTyping = true
                                },
                                onStructuredComponentsPresented: { canonical in
                                    durable?.recordStructuredComponentsPresented(entryID: entry.id, canonical: canonical)
                                },
                                onTrip: { intent in
                                    isTyping = false
                                    let source = PackingDesignSource.ask(
                                        entry.styling?.conversationId ?? entry.conversationID ?? model.conversationID,
                                        revision: entry.styling?.revision ?? entry.expectedRevision ?? model.expectedRevision
                                    )
                                    tripSheet = AskTripSheetPresentation(source: source, intent: intent)
                                }
                            )
                                .id(item.id)
                                .onGeometryChange(for: Bool.self) {
                                    $0.frame(in: .scrollView).minY < questionCrossingY
                                } action: { passed in
                                    if passed { passedTurns.insert(entry.id) } else { passedTurns.remove(entry.id) }
                                }
                        case let .packingList(list):
                            savedPackingList(list)
                                .id(item.id)
                        case let .purchase(decision):
                            savedPurchase(decision, model: model)
                                .id(item.id)
                        case let .importReview(batch):
                            AskPhotoImportCard(model: model.photoImports, batchID: batch.id, showsPrice: app.tracksItemCosts)
                                .id(item.id)
                        }
                    }
                    if let durable {
                        if durable.submittedTurn == nil {
                            durablePendingAnswerArea(durable, presentation: presentation)
                        }
                        durableStatusArea(
                            durable, executionDetails: executionEntryID == nil ? executionDetails : nil
                        )
                        .id(AskScrollTarget.assistantFeedback)
                    }
                    if model.shoppingSource != nil {
                        Button("看看要不要买", systemImage: "bag") {
                            isTyping = false
                            openShopping(model)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                        .disabled(model.isBusy || model.needsLatestVersion || model.hasUnresolvedQuestion)
                        .accessibilityIdentifier("ask.shopping")
                    }
                    if !model.hasConversation && !model.isRestoring
                        && (durable?.visibleProjectedMessages.isEmpty ?? true)
                        && durable?.resolvedAnswer == nil && durable?.submittedTurn == nil {
                        opening(model)
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.tight)
                .padding(.bottom, Spacing.section)
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                // `containerSize` excludes the insets; the top one is part of the offset origin.
                geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height
                    >= geometry.contentSize.height - 1
            } action: { _, atBottom in
                isAtBottom = atBottom
            }
            // A question becomes current once its top is within 24 pt of the pinned bar.
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.top } action: { _, inset in
                topInset = inset
            }
            .safeAreaBar(edge: .top) { conversationControls(model) }
            .overlay(alignment: .trailing) { progressRail(model) }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { _, phase in
                if phase == .interacting {
                    pickedTurn = nil
                    followsSubmittedTurn = false
                }
            }
            .onChange(of: model.entries.last?.id, initial: true) { _, id in
                pickedTurn = nil
                if let id, focusRequest == nil, id != durable?.submittedTurn?.entryID {
                    if durable?.submittedTurn == nil || followsSubmittedTurn {
                        scrollPosition.scrollTo(id: AskScrollTarget.turn(id), anchor: .top)
                    }
                }
            }
            .onChange(of: model.packingListID) { _, id in
                if let id, followsSubmittedTurn, focusRequest == nil {
                    scrollPosition.scrollTo(id: AskScrollTarget.packingList(id), anchor: .center)
                }
            }
            .onChange(of: durable?.submittedTurn?.runID) { _, id in
                if id != nil, followsSubmittedTurn, focusRequest == nil {
                    proxy.scrollTo(durable?.submittedTurn?.entryID.map(AskScrollTarget.turn) ?? .pendingAnswer, anchor: .bottom)
                }
            }
            .onChange(of: durable?.resolvedAnswer?.answerID) { _, id in
                if id != nil, followsSubmittedTurn, focusRequest == nil {
                    proxy.scrollTo(durable?.submittedTurn?.entryID.map(AskScrollTarget.turn) ?? .pendingAnswer, anchor: .bottom)
                }
            }
            .task(id: durable?.snapshot?.hasPendingRunIntent == true && durable?.isSending != true) {
                showPendingRetry = false
                guard durable?.snapshot?.hasPendingRunIntent == true, durable?.isSending != true else { return }
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, durable?.snapshot?.hasPendingRunIntent == true else { return }
                showPendingRetry = true
            }
            .onChange(of: model.photoImports.batches.last?.id) { _, id in
                if let id { scrollPosition.scrollTo(id: AskScrollTarget.importReview(id), anchor: .top) }
            }
            .onChange(of: isTyping) { _, typing in
                if typing { showsCurrentOutfit = false }
            }
            .safeAreaBar(edge: .bottom) { inputBar(model) }
            .scrollEdgeEffectStyle(.hard, for: .bottom)
            .toast($model.notice)
            .toast($actions.notice)
            // Resolve the destination again when the provisional row becomes the
            // canonical turn. A nested row is a ScrollViewReader target, rather
            // than a horizontal tile ID in the vertical ScrollPosition.
            // Coalesce token-by-token layout changes into a calm trailing-edge
            // scroll. The task is cancelled immediately when the user touches
            // the timeline, so their scroll position always wins.
            .task(id: streamScrollKey) {
                guard streamScrollKey.followsSubmittedTurn,
                      let runID = streamScrollKey.runID,
                      streamScrollKey.contentLength > 0 else { return }
                try? await Task.sleep(for: .milliseconds(110))
                guard !Task.isCancelled, followsSubmittedTurn,
                      durable?.submittedTurn?.runID == runID else { return }
                let transaction = Transaction(animation: nil)
                withTransaction(transaction) {
                    proxy.scrollTo(durable?.submittedTurn?.entryID.map(AskScrollTarget.turn) ?? .pendingAnswer, anchor: .bottom)
                }
            }
            .task(id: focusRequest) {
                guard let focusRequest else { return }
                if focusRequest.target == .currentOutfit { showsCurrentOutfit = true }
                await Task.yield()
                guard !Task.isCancelled,
                      durable?.focusRequestNonce == focusRequest.nonce,
                      durable?.focusedGarmentID != nil else { return }
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    proxy.scrollTo(focusRequest.target, anchor: .center)
                }
            }
        }
    }

    private func currentDesign(_ model: AskModel, focusedGarmentID: String?) -> some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            if model.needsOutfitUpdate || model.styling == nil {
                VStack(alignment: .leading, spacing: Spacing.control) {
                    SectionHeading(title: model.needsOutfitUpdate ? "待应用的新条件" : "条件已记下")
                    DesignConditions(model: model)
                    Button(model.styling == nil ? "按这些要求搭一套" : "按这些要求重搭", systemImage: "arrow.triangle.2.circlepath") {
                        send("请按刚才记下的最新条件，生成一套可以采用的新搭配。", model)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .disabled(!model.canAsk)
                    .accessibilityIdentifier("ask.applyConditions")
                }
            }
            if let styling = model.styling {
                DisclosureGroup(isExpanded: $showsCurrentOutfit) {
                    StylingCard(
                        model: model,
                        styling: styling,
                        focusedGarmentID: focusedGarmentID,
                        onPacking: {
                            isTyping = false
                            tripSheet = AskTripSheetPresentation(
                                source: PackingDesignSource(
                                    conversationID: styling.conversationId,
                                    revision: model.expectedRevision ?? styling.revision
                                ),
                                intent: model.entries.last(where: { $0.tripIntent?.isTrip == true })?.tripIntent
                            )
                        }
                    )
                    .id(styling.outfit.outfitId)
                    .padding(.top, Spacing.row)
                } label: {
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        Text(model.needsOutfitUpdate ? "上一套搭配" : "当前这一套").kicker()
                        HStack(alignment: .firstTextBaseline) {
                            Text(styling.outfit.title)
                                .font(.display(24, relativeTo: .title2))
                                .foregroundStyle(Color.label)
                            Spacer(minLength: Spacing.tight)
                            Text("第\(styling.revision)版")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Color.tertiaryLabel)
                        }
                    }
                }
                .accessibilityIdentifier("ask.currentOutfit")
            }
        }
    }

    private func timeline(for model: AskModel, provisional: AskModel.Entry? = nil) -> [AskTimelineItem] {
        var items = model.entries.filter { $0.id != provisional?.id }.map(AskTimelineItem.turn)
        if let provisional { items.append(.turn(provisional)) }
        if let list = model.packingList { items.append(.packingList(list)) }
        items.append(contentsOf: model.purchaseDecisions.map(AskTimelineItem.purchase))
        items.append(contentsOf: model.photoImports.batches.map(AskTimelineItem.importReview))
        let fallbackDate = model.entries.first?.createdAt ?? .distantPast
        return items.sorted {
            let left = $0.createdAt ?? fallbackDate
            let right = $1.createdAt ?? fallbackDate
            return left == right ? $0.sortKey < $1.sortKey : left < right
        }
    }

    private func openShopping(_ model: AskModel, decisionID: String? = nil) {
        purchaseToReveal = nil
        let receive = model.purchaseReceiver()
        shopping = AskShoppingPresentation(
            source: model.shoppingSource, decisionID: decisionID, onDecision: { decision in
                receive(decision)
                guard let conversationID = decision.designContext?.conversationId,
                      model.conversationID == conversationID,
                      model.purchaseDecisions.contains(where: { $0.id == decision.id }) else { return }
                purchaseToReveal = (conversationID, decision.id)
            }
        )
    }

    private func savedPurchase(_ decision: Wire.WardrobeDecisionResponse, model: AskModel) -> some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            SectionHeading(title: "看过的候选")
            Button {
                openShopping(model, decisionID: decision.id)
            } label: {
                HStack(alignment: .top, spacing: Spacing.row) {
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        Text(decision.decisionText)
                            .font(.body).foregroundStyle(Color.label)
                        if let goal = decision.designContext?.constraints.goal, !goal.isEmpty {
                            Text("当时想要：\(goal)")
                                .font(.subheadline).foregroundStyle(Color.secondaryLabel)
                        }
                        if let raw = decision.choice?.rawValue, let call = AskedPurchase.Call(rawValue: raw) {
                            Text(call.title).font(.subheadline).foregroundStyle(Color.accent)
                        }
                        Text(decision.createdAt.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN"))))
                            .font(.caption).foregroundStyle(Color.tertiaryLabel)
                    }
                    Spacer(minLength: Spacing.tight)
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Color.tertiaryLabel)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy)
            .accessibilityIdentifier("ask.purchaseDecision.\(decision.id)")
            .accessibilityHint("回看当时的条件和判断，或修改购买选择")
            Divider().overlay(Color.separator)
        }
    }

    private func header(_ model: AskModel) -> some View {
        let title = if model.usesInspiration && model.entries.isEmpty { "从灵感开始设计" }
        else if model.hasConversation || durable?.submittedTurn != nil { "接着问" }
        else { "想问衣橱什么？" }
        return VStack(alignment: .leading, spacing: 6) {
            Text("问问").kicker()
            HStack(alignment: .bottom) {
                Text(title)
                    .font(model.hasConversation || durable?.submittedTurn != nil
                          ? .display(24, relativeTo: .title2)
                          : .display(34, weight: .black, relativeTo: .largeTitle))
                    .foregroundStyle(Color.label)
                Spacer(minLength: 0)
            }
            if !model.hasConversation && durable?.submittedTurn == nil {
                Text("只用你衣橱里真有的衣服来回答。")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondaryLabel)
            }
        }
    }

    private func showsNewConversation(_ model: AskModel) -> Bool {
        model.hasConversation || model.restorationFailure != nil
            || !(durable?.visibleProjectedMessages.isEmpty ?? true)
            || durable?.resolvedAnswer != nil
            || durable?.domainCommit != nil || durable?.submittedTurn != nil
    }

    private func clearComposer() {
        draft = ""
        attachments = []
        documentMaterials = []
        retainReferenceMaterials = false
        removeMaterialSource = nil
        showsMaterialHistory = false
        referenceImages = []
        referencePickerItem = nil
        referencePickerGeneration = nil
        showsReferencePhotoPicker = false
        documentPickerGeneration = nil
        documentReadToken = nil
        materialError = nil
        showsDocumentPicker = false
        pickerItems = []
        isTyping = false
        followsSubmittedTurn = false
    }

    /// Keep conversation controls in reach even at the end of a long chat.
    private func conversationControls(_ model: AskModel) -> some View {
        HStack(spacing: Spacing.tight) {
            if model.hasConversation {
                NavigationLink(value: AskToolRoute.packing) {
                    Image(systemName: "suitcase").frame(width: 28, height: 28)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("全部行李清单")
                .accessibilityIdentifier("ask.packingHistory")
            }
            Button {
                isTyping = false
                showsHistory = true
            } label: {
                Label("之前问过", systemImage: "clock")
                    .font(.subheadline)
                    .frame(minHeight: 28)
            }
            .buttonStyle(.glass)
            .accessibilityIdentifier("ask.history")

            if showsNewConversation(model) {
                Button {
                    clearComposer()
                    Task {
                        await durable?.detach()
                        await model.startOver()
                    }
                } label: {
                    Image(systemName: "square.and.pencil")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .disabled(model.isBusy)
                .accessibilityLabel("新对话")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, Spacing.screen)
        .padding(.bottom, Spacing.tight)
    }

    @ViewBuilder private func progressRail(_ model: AskModel) -> some View {
        let marks = model.entries.map { AskProgressRail.Mark(id: $0.id, question: $0.question) }
        if marks.count > 1 {
            // The question nearest the top: the last one past the line, or
            // the last question once the page cannot scroll any further.
            let current = if let pickedTurn, marks.contains(where: { $0.id == pickedTurn }) { pickedTurn }
                else if isAtBottom { marks.last?.id }
                else { marks.last { passedTurns.contains($0.id) }?.id ?? marks.first?.id }
            AskProgressRail(marks: marks, current: current) { id in
                isTyping = false
                pickedTurn = id
                scrollPosition.scrollTo(id: AskScrollTarget.turn(id), anchor: .top)
            }
            .padding(.trailing, 2)
        }
    }

    private func inspirationReference(_ model: AskModel) -> some View {
        HStack(spacing: Spacing.control) {
            if let imageURL = model.inspiration?.imageUrl.flatMap(URL.init(string:)) {
                AsyncImage(url: imageURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.elevatedBackground
                }
                .frame(width: 52, height: 52)
                .clipShape(.rect(cornerRadius: Radius.tile))
                .accessibilityHidden(true)
            }
            Label("参考这张灵感图", systemImage: "photo")
                .font(.subheadline)
                .foregroundStyle(Color.secondaryLabel)
        }
    }

    private func savedPackingList(_ list: Wire.PackingListResponse) -> some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            SectionHeading(title: "已保存的打包清单")
            NavigationLink(value: AskPackingRoute(listID: list.packingListId)) {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    HStack {
                        TripRow(list: list)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                    PackingDayPreview(list: list)
                    Text("查看完整清单").font(.subheadline.weight(.medium)).foregroundStyle(Color.accent)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ask.packingList")
            .accessibilityHint("查看打包清单")
        }
    }

    /// Before the first question: things to ask and neighbouring tools.
    @ViewBuilder private func opening(_ model: AskModel) -> some View {
        VStack(alignment: .leading, spacing: Spacing.control) {
            SectionHeading(title: "可以这样问")
            FlowLayout {
                ForEach(suggestions, id: \.self) { suggestion in
                    Chip(title: suggestion, isSelected: false) { send(suggestion, model) }
                }
            }
        }
        if Tools.self != EmptyView.self { toolsSection }
    }

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeading(title: "也可以")
            tools
        }
    }

    private func inputBar(_ model: AskModel) -> some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            if model.styling != nil || model.designBrief != nil {
                Button {
                    isTyping = false
                    showsCurrentOutfit = true
                    scrollPosition.scrollTo(id: AskScrollTarget.currentOutfit, anchor: .top)
                } label: {
                    HStack(spacing: Spacing.tight) {
                        Label(
                            model.needsOutfitUpdate ? "新要求待应用" : (model.styling == nil ? "这次的要求" : "当前这一套"),
                            systemImage: "hanger"
                        )
                        Spacer(minLength: Spacing.tight)
                        Image(systemName: "chevron.up")
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("ask.showCurrentOutfit")
            }
            if model.hasUnresolvedQuestion {
                Text("上一句还没确认结果。请重试那一句，或开启新对话后再聊。")
                    .font(.footnote)
                    .foregroundStyle(Color.secondaryLabel)
            }
            if !attachments.isEmpty { attachmentStrip }
            if let durable, durable.capabilities?.supportsAskMaterialScope == true,
               model.baseOutfit == nil, !model.usesInspiration, attachments.isEmpty {
                retainedReferenceControls(durable)
            }
            ForEach(Array(referenceImages.enumerated()), id: \.element.id) { index, referenceImage in
                HStack(spacing: Spacing.tight) {
                    if let preview = UIImage(data: referenceImage.material.jpeg) {
                        Image(uiImage: preview).resizable().scaledToFill()
                            .frame(width: 48, height: 48).clipShape(.rect(cornerRadius: 10))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("素材\(documentMaterials.count + index + 1) · 参考图片")
                            .font(.subheadline.weight(.medium))
                        Text("用于本次穿搭分析，不导入衣橱").font(.caption).foregroundStyle(Color.secondaryLabel)
                    }
                    Spacer(minLength: 0)
                    Button { referenceImages.removeAll { $0.id == referenceImage.id } } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                        .buttonStyle(.plain)
                        .disabled(documentReadToken != nil)
                        .accessibilityLabel("移除参考图片")
                }
                .accessibilityIdentifier("ask.referenceImage")
            }
            if !documentMaterials.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: Spacing.tight) {
                        ForEach(Array(documentMaterials.enumerated()), id: \.element.id) { index, document in
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("素材\(index + 1) · \(document.name)").lineLimit(1)
                                    if let source = document.material.pdfTextSource {
                                        Text("\(source.ocrPages.isEmpty ? "文字层" : "文字 / OCR") · \(source.coveredPageCount)/\(source.totalPages) 页")
                                            .foregroundStyle(Color.secondaryLabel)
                                    } else if document.material.docxTextSource {
                                        Text("Word 正文").foregroundStyle(Color.secondaryLabel)
                                    }
                                }
                                Button {
                                    documentMaterials.removeAll { $0.id == document.id }
                                } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain)
                                .disabled(documentReadToken != nil)
                                .accessibilityLabel("移除参考文档")
                            }
                            .font(.caption)
                            .padding(Spacing.tight)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                Text(retainReferenceMaterials ? "文档将保留在本对话，不会自动记为偏好。" :
                     "文档仅供本次回答参考，不会自动记为偏好。")
                    .font(.caption).foregroundStyle(Color.secondaryLabel)
                if documentMaterials.contains(where: { $0.material.pdfTextSource != nil }) {
                    Text("PDF 仅参考已提取文字，OCR 可能有误；不包含图片和排版分析。")
                        .font(.caption).foregroundStyle(Color.secondaryLabel)
                }
                if documentMaterials.contains(where: { $0.material.docxTextSource }) {
                    Text("Word 仅参考正文文字，不包含页眉页脚、图片及批注。")
                        .font(.caption).foregroundStyle(Color.secondaryLabel)
                }
            }
            if documentReadToken != nil {
                HStack(spacing: Spacing.tight) {
                    ProgressView().controlSize(.small)
                    Text("正在准备参考素材…").font(.caption)
                }
                .foregroundStyle(Color.secondaryLabel)
                .accessibilityIdentifier("ask.readingDocuments")
            }
            if let materialError {
                Text(materialError).font(.footnote).foregroundStyle(Color.danger)
            }
            GlassEffectContainer(spacing: Spacing.tight) {
                HStack(alignment: .bottom, spacing: Spacing.tight) {
                    PhotosPicker(
                        selection: $pickerItems, maxSelectionCount: max(1, Self.maxAttachments - attachments.count),
                        matching: .images
                    ) {
                        Image(systemName: "photo.badge.plus")
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .disabled(attachments.count >= Self.maxAttachments || model.isRestoring
                              || !documentMaterials.isEmpty || !referenceImages.isEmpty || documentReadToken != nil)
                    .accessibilityLabel("从照片添加衣物")
                    .accessibilityIdentifier("ask.attachPhotos")
                    if durable?.capabilities?.supportsAskTextMaterials == true,
                       model.baseOutfit == nil, !model.usesInspiration,
                       model.designBrief == nil || durable?.capabilities?.supportsAskMaterialScope == true {
                        if durable?.capabilities?.supportsAskImageMaterials == true {
                            Menu {
                                Button {
                                    referencePickerGeneration = app.accountDataGeneration
                                    showsReferencePhotoPicker = true
                                } label: { Label("参考图片", systemImage: "photo") }
                                    .disabled(referenceImages.count >= referenceImageLimit || referenceMaterialCount >= AskTextMaterial.maxCount)
                                Button {
                                    documentPickerGeneration = app.accountDataGeneration
                                    showsDocumentPicker = true
                                } label: { Label("参考文档", systemImage: "doc") }
                                    .disabled(referenceMaterialCount >= AskTextMaterial.maxCount)
                            } label: {
                                Image(systemName: "paperclip").frame(width: 22, height: 22)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .disabled(!attachments.isEmpty || model.isRestoring
                                      || documentReadToken != nil || durable?.canSubmitQuestion != true)
                            .accessibilityLabel("添加参考素材")
                            .accessibilityIdentifier("ask.attachMaterials")
                        } else {
                            Button {
                                documentPickerGeneration = app.accountDataGeneration
                                showsDocumentPicker = true
                            } label: {
                                Image(systemName: "doc.badge.plus").frame(width: 22, height: 22)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .disabled(!attachments.isEmpty || referenceMaterialCount >= AskTextMaterial.maxCount
                                      || model.isRestoring || documentReadToken != nil || durable?.canSubmitQuestion != true)
                            .accessibilityLabel("添加参考文档")
                            .accessibilityIdentifier("ask.attachDocuments")
                        }
                    }
                    TextField(
                        referenceMaterialCount > 0 ? "你想让我参考这些素材做什么？" :
                            (attachments.isEmpty ? "说说想法，或调整这一套" : "补充说明，比如只要外套、多少钱买的"),
                        text: $draft, axis: .vertical
                    )
                        .accessibilityIdentifier("ask.message")
                        .lineLimit(1...4)
                        .focused($isTyping)
                        .submitLabel(.send)
                        .onSubmit { send(draft, model) }
                        .padding(.horizontal, Spacing.row)
                        .padding(.vertical, 13)
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
                    Button {
                        send(draft, model)
                    } label: {
                        Group {
                            if model.isBusy {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.up").fontWeight(.semibold)
                            }
                        }
                        .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .disabled(!canSend(model))
                    .accessibilityLabel("发送")
                    .accessibilityIdentifier("ask.send")
                }
            }
        }
        .padding(.horizontal, Spacing.screen)
        .padding(.bottom, Spacing.tight)
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            pickerItems = []
            Task { await attach(items) }
        }
    }

    private static var maxAttachments: Int { 9 }

    private var attachmentStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.tight) {
                ForEach(attachments) { attachment in
                    Image(uiImage: attachment.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 52, height: 52)
                        .clipShape(.rect(cornerRadius: Radius.tile))
                        .overlay(alignment: .topTrailing) {
                            Button {
                                attachments.removeAll { $0.id == attachment.id }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .controlSize(.mini)
                            .offset(x: 6, y: -6)
                            .accessibilityLabel("移除这张照片")
                        }
                        .padding(.top, 6)
                        .padding(.trailing, 6)
                }
            }
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("ask.attachments")
    }

    private func attach(_ items: [PhotosPickerItem]) async {
        let generation = app.accountDataGeneration
        for item in items {
            guard attachments.count < Self.maxAttachments, referenceMaterialCount == 0, documentReadToken == nil,
                  loadedAccountGeneration == generation, app.accountDataGeneration == generation else { break }
            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                guard referenceMaterialCount == 0, documentReadToken == nil, loadedAccountGeneration == generation,
                      app.accountDataGeneration == generation else { return }
                attachments.append(AskAttachment(image: image))
            }
        }
    }

    @ViewBuilder
    private func retainedReferenceControls(_ controller: DurableAskController) -> some View {
        if controller.isLoadingMaterialScope {
            HStack(spacing: Spacing.tight) {
                ProgressView().controlSize(.small)
                Text("正在核对本对话参考资料…").font(.caption)
            }
            .foregroundStyle(Color.secondaryLabel)
        } else if let error = controller.materialScopeError {
            HStack {
                Text(error).font(.caption).foregroundStyle(Color.secondaryLabel)
                Spacer(minLength: 0)
                Button("刷新") { Task { await controller.retryMaterialScope() } }.font(.caption)
            }
        } else {
            if let retained = controller.materialScope, let source = retained.sourceRunID {
                HStack(alignment: .center, spacing: Spacing.tight) {
                    Image(systemName: "link")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(retained.available ? "本对话参考资料" : "原参考资料已不可用")
                            .font(.subheadline.weight(.medium))
                        if referenceMaterialCount > 0 {
                            Text(retainReferenceMaterials ? "本次发送后替换原保留资料" : "本次仅用新素材，原保留资料仍保留")
                                .font(.caption).foregroundStyle(Color.secondaryLabel)
                        } else if removeMaterialSource == source {
                            Text("下次发送后移除引用，不删除历史")
                                .font(.caption).foregroundStyle(Color.secondaryLabel)
                        } else if retained.available {
                            Text("已保留 \(retained.count) 份，后续继续使用，不重复上传")
                                .font(.caption).foregroundStyle(Color.secondaryLabel)
                            if let images = retained.imageCount, images > 0 {
                                Text("含 \(images) 张已分析图片").font(.caption).foregroundStyle(Color.secondaryLabel)
                            }
                        } else {
                            Text("请移除引用或用新资料替换").font(.caption).foregroundStyle(Color.secondaryLabel)
                        }
                    }
                    Spacer(minLength: 0)
                    if referenceMaterialCount == 0 && controller.capabilities?.supportsAskMaterialLifecycle != true {
                        Button(removeMaterialSource == source ? "取消移除" : "下次移除") {
                            removeMaterialSource = removeMaterialSource == source ? nil : source
                        }
                        .font(.caption.weight(.medium))
                        .disabled(!controller.canSubmitQuestion)
                        .accessibilityIdentifier("ask.removeRetainedMaterials")
                    }
                }
                .accessibilityIdentifier("ask.retainedMaterials")
            }
            if controller.capabilities?.supportsAskMaterialLifecycle == true,
               controller.activeThreadID != nil,
               controller.activeConversationID != nil || controller.materialScope?.sourceRunID != nil {
                Button {
                    showsMaterialHistory = true
                } label: {
                    Label("管理参考资料", systemImage: "folder")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityIdentifier("ask.manageReferenceMaterials")
            }
            if referenceMaterialCount > 0 {
                Toggle(isOn: $retainReferenceMaterials) {
                    Text(controller.materialScope?.sourceRunID == nil
                         ? "在本对话中继续参考" : "替换本对话保留资料")
                        .font(.subheadline)
                }
                .tint(Color.accentColor)
                .disabled(!controller.canSubmitQuestion)
                .accessibilityIdentifier("ask.retainMaterials")
                Text("仅保留在当前对话，不会自动记为长期偏好。")
                    .font(.caption).foregroundStyle(Color.secondaryLabel)
            }
        }
    }

    private func requestedMaterialScope(_ controller: DurableAskController) throws -> AskMaterialScopeCommand? {
        guard controller.capabilities?.supportsAskMaterialScope == true else { return nil }
        let previous = controller.materialScope?.sourceRunID
        if referenceMaterialCount > 0 {
            return retainReferenceMaterials
                ? try AskMaterialScopeCommand(mode: .retain, expectedSource: previous) : nil
        }
        guard let previous else { return nil }
        if removeMaterialSource == previous {
            return try AskMaterialScopeCommand(mode: .clear, expectedSource: previous)
        }
        guard controller.materialScope?.available == true else {
            throw DurableError.invalidRequest("Retained reference unavailable")
        }
        return try AskMaterialScopeCommand(mode: .reuse, expectedSource: previous)
    }

    private var referenceMaterialCount: Int {
        documentMaterials.count + referenceImages.count
    }

    private var referenceImageLimit: Int {
        durable?.capabilities?.supportsAskMultiImageMaterials == true ? AskImageMaterial.maxCount : 1
    }

    private func attachReferenceImage(_ item: PhotosPickerItem, token: UUID, generation: UUID) async {
        guard documentReadToken == token else { return }
        defer { if documentReadToken == token { documentReadToken = nil } }
        guard attachments.isEmpty, loadedAccountGeneration == generation,
              app.accountDataGeneration == generation, referenceImages.count < referenceImageLimit,
              referenceMaterialCount < AskTextMaterial.maxCount,
              durable?.capabilities?.supportsAskImageMaterials == true else { return }
        materialError = nil
        do {
            guard let original = try await item.loadTransferable(type: Data.self) else {
                throw DurableError.invalidRequest("Unreadable photo")
            }
            guard documentReadToken == token, app.accountDataGeneration == generation else { return }
            let limit = min(
                AskImageMaterial.maxBytes,
                AskImageMaterial.maxCombinedBytes - referenceImages.reduce(0) { $0 + $1.material.jpeg.count }
            )
            let material = try await Task.detached(priority: .userInitiated) {
                try AskImageMaterial.prepare(from: original, byteLimit: limit)
            }.value
            guard documentReadToken == token, app.accountDataGeneration == generation,
                  loadedAccountGeneration == generation, attachments.isEmpty,
                  referenceImages.count < referenceImageLimit else { return }
            try AskImageMaterial.validate(referenceImages.map(\.material) + [material])
            referenceImages.append(AskComposerReferenceImage(material: material))
        } catch {
            guard documentReadToken == token, app.accountDataGeneration == generation else { return }
            materialError = "无法准备参考图片，请选择清晰、不同的照片，或减少图片大小。"
        }
    }

    private var allowedDocumentTypes: [UTType] {
        var types: [UTType] = [.plainText, .commaSeparatedText, UTType(filenameExtension: "md") ?? .plainText]
        if durable?.capabilities?.supportsAskPDFText == true { types.append(.pdf) }
        if durable?.capabilities?.supportsAskDOCXText == true,
           let word = UTType(filenameExtension: "docx") { types.append(word) }
        return types
    }

    private func attachDocuments(_ urls: [URL], token: UUID, generation: UUID) async {
        guard documentReadToken == token else { return }
        defer { if documentReadToken == token { documentReadToken = nil } }
        guard attachments.isEmpty, loadedAccountGeneration == generation,
              app.accountDataGeneration == generation, model?.isRestoring == false,
              durable?.capabilities?.supportsAskTextMaterials == true else { return }
        guard referenceMaterialCount + urls.count <= AskTextMaterial.maxCount else {
            materialError = "最多选择 3 份参考素材。"
            return
        }
        let original = documentMaterials
        let allowPDF = durable?.capabilities?.supportsAskPDFText == true
        let allowPDFOCR = durable?.capabilities?.supportsAskPDFOCR == true
        let allowDOCX = durable?.capabilities?.supportsAskDOCXText == true
        materialError = nil
        do {
            let next = try await Task.detached(priority: .userInitiated) {
                var next = original
                for url in urls {
                    try Task.checkCancellation()
                    next.append(AskComposerDocument(
                        name: url.lastPathComponent,
                        material: try AskDocumentReader.read(
                            url, allowPDF: allowPDF, allowPDFOCR: allowPDFOCR, allowDOCX: allowDOCX
                        )
                    ))
                }
                try AskTextMaterial.validate(next.map(\.material))
                return next
            }.value
            guard documentReadToken == token, app.accountDataGeneration == generation,
                  loadedAccountGeneration == generation, attachments.isEmpty else { return }
            documentMaterials = next
        } catch {
            guard documentReadToken == token, app.accountDataGeneration == generation else { return }
            switch error as? AskDocumentReadError {
            case .noPDFText: materialError = "未读取到可用的 PDF 文字，请换一份清晰文档。"
            case .encryptedPDF: materialError = "暂不支持加密 PDF。"
            case .tooManyPages: materialError = "PDF 最多 20 页，请选择需要参考的页面。"
            case .tooManyScanPages: materialError = "每份 PDF 最多识别 4 个无文字层的页面，请先拆分。"
            case .tooLarge: materialError = "PDF 或 DOCX 原件最多 10 MB；文本文件最多 16 KB。"
            case .unreadablePDF: materialError = "无法读取这个 PDF。"
            case .unreadableDOCX: materialError = "无法读取这个 Word 文档，请确认是未加密的 DOCX。"
            case .unsafeDOCX: materialError = "Word 文件结构超出安全读取范围，请另存为普通 DOCX。"
            case .noDOCXText: materialError = "Word 正文中没有可读取文字。"
            case .tooMuchText: materialError = "文档文字超出本次参考限制，请缩小范围。"
            default: materialError = "请选择可读取的文档；合计 16 KB / 6000 字符，最多 3 份。"
            }
        }
    }

    private func canSend(_ model: AskModel) -> Bool {
        guard documentReadToken == nil else { return false }
        if referenceMaterialCount > 0 {
            return durable?.capabilities?.supportsAskTextMaterials == true
                && (referenceImages.isEmpty || durable?.capabilities?.supportsAskImageMaterials == true)
                && referenceImages.count <= referenceImageLimit
                && durable?.canSubmitQuestion == true
                && (model.designBrief == nil || durable?.capabilities?.supportsAskMaterialScope == true)
                && model.baseOutfit == nil && !model.usesInspiration && model.canAsk
                && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !attachments.isEmpty { return !model.isRestoring }
        if durable?.hasUnsettledSubmission == true { return false }
        if durable?.isDurableAskActive == true, durable?.canSubmitQuestion == false { return false }
        if let durable, durable.capabilities?.supportsAskMaterialScope == true,
           model.baseOutfit == nil, !model.usesInspiration,
           let source = durable.materialScope?.sourceRunID,
           durable.materialScope?.available != true, removeMaterialSource != source {
            return false
        }
        return model.canAsk && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send(_ question: String, _ model: AskModel) {
        guard documentReadToken == nil else { return }
        guard attachments.isEmpty || referenceMaterialCount == 0 else {
            materialError = "请分别发送衣物导入照片与参考素材。"
            return
        }
        if !attachments.isEmpty {
            guard model.importPhotos(attachments.map(\.image), note: question) else { return }
            attachments = []
            draft = ""
            isTyping = false
            return
        }
        guard durable?.hasUnsettledSubmission != true else { return }
        if referenceMaterialCount > 0 {
            guard let durable, durable.capabilities?.supportsAskTextMaterials == true,
                  referenceImages.isEmpty || durable.capabilities?.supportsAskImageMaterials == true,
                  referenceImages.count <= referenceImageLimit,
                  (model.designBrief == nil || durable.capabilities?.supportsAskMaterialScope == true),
                  model.baseOutfit == nil, !model.usesInspiration else {
                materialError = "当前设计入口暂不支持参考素材。"
                return
            }
        }
        if let durable, durable.isDurableAskActive,
           model.baseOutfit == nil, !model.usesInspiration {
            let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 2000, durable.canSubmitQuestion, model.canAsk else { return }
            let scopeCommand: AskMaterialScopeCommand?
            do {
                scopeCommand = try requestedMaterialScope(durable)
            } catch {
                materialError = "保留资料已失效，请先移除引用或添加新资料。"
                return
            }
            let submissionGeneration = app.accountDataGeneration
            let priorRunID = durable.submittedTurn?.runID
            let submittedDocuments = documentMaterials
            let submittedMaterials = submittedDocuments.map(\.material)
            let submittedImages = referenceImages
            if submittedDocuments.isEmpty && submittedImages.isEmpty && scopeCommand == nil && draft == question {
                draft = ""
            }
            isTyping = false
            followsSubmittedTurn = true
            let initialConversationPrecondition: DomainPrecondition?
            if let conversationID = model.conversationID {
                initialConversationPrecondition = try? DomainPrecondition(
                    aggregateId: conversationID,
                    expectedRevision: Int64(model.expectedRevision ?? 0)
                )
            } else {
                initialConversationPrecondition = nil
            }
            Task {
                let accepted = await durable.sendQuestion(
                    trimmed, initialConversationPrecondition: initialConversationPrecondition,
                    textMaterials: submittedMaterials, referenceImages: submittedImages.map(\.material),
                    materialScope: scopeCommand
                )
                // A persisted ambiguous admission can be retried with its
                // exact body. Don't leave those same documents in the composer
                // where a later successful retry could accidentally be sent again.
                let persistedPending = durable.submittedTurn?.runID != priorRunID
                    && durable.submittedTurn?.question == trimmed
                    && durable.snapshot?.hasPendingRunIntent == true
                if (accepted || persistedPending)
                    && (!submittedDocuments.isEmpty || !submittedImages.isEmpty || scopeCommand != nil),
                   app.accountDataGeneration == submissionGeneration, self.durable === durable {
                    let ids = Set(submittedDocuments.map(\.id))
                    documentMaterials.removeAll { ids.contains($0.id) }
                    let imageIDs = Set(submittedImages.map(\.id))
                    referenceImages.removeAll { imageIDs.contains($0.id) }
                    if draft == question { draft = "" }
                    if !submittedDocuments.isEmpty || !submittedImages.isEmpty {
                        retainReferenceMaterials = false
                        removeMaterialSource = nil
                    }
                    materialError = nil
                }
            }
            return
        }
        guard model.ask(question) else { return }
        if draft == question { draft = "" }
        isTyping = false
    }

    @ViewBuilder
    private func durableStatusArea(
        _ durable: DurableAskController, executionDetails: AskExecutionDetails?
    ) -> some View {
        let feedback = AskAssistantFeedback(
            runs: durable.runs,
            requestedRunID: durable.submittedTurn?.runID,
            awaitingRequestedRun: durable.hasUnsettledSubmission && durable.submittedRun == nil,
            commitStatus: durable.domainCommit?.status,
            commitBelongsToPreviousTurn: durable.submittedTurnAwaitingProjection,
            interruptedRunIDs: durable.snapshot?.interruptedRunIds ?? [],
            cancellingRunIDs: durable.cancellingRunIDs,
            hasPendingConfirmation: durable.activeInterruptedRun != nil
        )

        VStack(alignment: .leading, spacing: Spacing.tight) {
            if feedback.phase != .saved || (model?.entries.last?.failureReason == nil && model?.packingList == nil) {
                AskAssistantFeedbackRow(feedback: feedback, onCancel: { runID in
                    Task { await durable.cancelRun(runID) }
                })
            }
            if let details = executionDetails {
                AskExecutionDetailsView(details: details)
                    .id(details.runID)
            }
            DurableConnectionBanner(
                state: durable.connectionState,
                hasPendingIntent: showPendingRetry && durable.snapshot?.hasPendingRunIntent == true,
                onRetryPending: { Task { await durable.retryPendingSubmission() } }
            )
            if let error = durable.actionError, !error.isEmpty {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Color.danger)
                if durable.submittedTurn != nil && durable.activeThreadID == nil {
                    Button("恢复连接") { Task { await durable.enterForeground() } }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accent)
                        .accessibilityIdentifier("ask.durable.restoreConnection")
                }
            }
            if let interrupted = durable.activeInterruptedRun, interrupted.runId == dismissedInterruptRunID {
                Button("继续确认", systemImage: "exclamationmark.bubble") {
                    dismissedInterruptRunID = nil
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ask.durable.reopenInterrupt")
            }
        }
    }

    /// The submitted question stays visible immediately, then the authoritative
    /// canonical turn takes over. Previous-turn content is never copied into a
    /// new pending answer while the server is working.
    @ViewBuilder
    private func durablePendingAnswerArea(
        _ durable: DurableAskController, presentation: AskGarmentPresentation
    ) -> some View {
        let awaitingNew = durable.submittedTurnAwaitingProjection
        let canonicalVisible = presentation.answerEntryID != nil && !awaitingNew
        let resolved = durable.resolvedAnswer.flatMap { answer in
            !awaitingNew && (durable.confirmedAnswerID == nil || answer.answerID == durable.confirmedAnswerID) ? answer : nil
        }
        let question = durable.submittedTurn?.question ?? resolved?.question
        let messages = durable.currentTurnProjectedMessages.filter { message in
            message.role != "user" || question == nil
        }
        let pendingGarments = awaitingNew ? [] : presentation.pendingGarments

        if !canonicalVisible,
           question != nil || resolved != nil || durable.isResolvingAnswer || durable.answerResolutionError != nil
                || !messages.isEmpty || !pendingGarments.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.row) {
                Divider().overlay(Color.separator)
                if let question, !question.isEmpty {
                    Text(question)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.label)
                        .accessibilityIdentifier("ask.pendingQuestion")
                }
                if let resolved {
                    let composition = AskAnswerComposition(
                        text: resolved.text,
                        weatherContexts: resolved.weatherContexts,
                        styling: resolved.styling,
                        garments: pendingGarments,
                        tripIntent: resolved.tripIntent
                    )
                    AskAnswerComponentsView(
                        composition: composition,
                        focusedGarmentID: durable.focusedGarmentID,
                        isDurableAnswer: true,
                        garmentRowTarget: .pendingGarments,
                        onTrip: { intent in
                            let source = PackingDesignSource.ask(
                                resolved.styling?.conversationId ?? resolved.conversationID,
                                revision: resolved.styling?.revision
                            )
                            tripSheet = AskTripSheetPresentation(source: source, intent: intent)
                        }
                    )
                } else {
                    ForEach(messages) { msg in
                        Text(msg.content)
                            .font(msg.role == "user" ? .body.weight(.semibold) : .body)
                            .foregroundStyle(msg.role == "user" ? Color.label : Color.secondaryLabel)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("ask.durable.liveMessage.\(msg.id)")
                    }
                    if !pendingGarments.isEmpty {
                        AskGarmentRow(
                            garments: pendingGarments,
                            focusedGarmentID: durable.focusedGarmentID,
                            isDurableAnswer: true
                        )
                        .id(AskScrollTarget.pendingGarments)
                    }
                    if !awaitingNew && durable.isResolvingAnswer && messages.isEmpty {
                        Text("正在取回回答…")
                            .font(.footnote)
                            .foregroundStyle(Color.secondaryLabel)
                            .accessibilityIdentifier("ask.durable.resolvingAnswer")
                    } else if !awaitingNew, let resolutionError = durable.answerResolutionError {
                        VStack(alignment: .leading, spacing: Spacing.tight) {
                            Text(resolutionError)
                                .font(.footnote)
                                .foregroundStyle(Color.secondaryLabel)
                            Button("重新读取回答") { durable.retryResolveConfirmedAnswer() }
                                .buttonStyle(.plain)
                                .foregroundStyle(Color.accent)
                                .accessibilityIdentifier("ask.durable.retryResolveAnswer")
                        }
                    }
                }
            }
            .id(AskScrollTarget.pendingAnswer)
        }
    }

}

extension AskView where Tools == EmptyView {
    init() {
        self.init { EmptyView() }
    }
}

private struct AskHistorySheet: View {
    private struct SearchRequest: Equatable {
        var query = ""
        var attempt = 0

        var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private enum Phase {
        case loading
        case loaded([Wire.AskHistoryItem])
        case failed(String)
    }

    let model: AskModel
    let onSelect: (Wire.AskHistoryItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var request = SearchRequest()
    @State private var phase = Phase.loading

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    switch phase {
                    case .loading:
                        ProgressView(request.term.isEmpty ? "正在读取记录…" : "正在搜索…")
                    case let .loaded(items):
                        if items.isEmpty {
                            Text(request.term.isEmpty ? "还没有之前的问答" : "没有找到相关问答")
                                .foregroundStyle(Color.secondaryLabel)
                        } else {
                            SectionHeading(title: request.term.isEmpty ? "最近记录" : "匹配记录")
                            ForEach(items, id: \.askSessionId) { item in
                                historyRow(item)
                                Divider().overlay(Color.separator)
                            }
                        }
                    case let .failed(message):
                        Text(message).foregroundStyle(Color.secondaryLabel)
                        Button("重新读取") { request.attempt += 1 }
                            .padding(.top, Spacing.tight)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.screen)
                .padding(.vertical, Spacing.row)
            }
            .background(Color.background)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("之前问过")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: $request.query, placement: .navigationBarDrawer(displayMode: .always),
                prompt: "搜索提问和回答"
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task(id: request) { [request] in await load(request) }
    }

    private func historyRow(_ item: Wire.AskHistoryItem) -> some View {
        Button {
            dismiss()
            onSelect(item)
        } label: {
            HStack(alignment: .top, spacing: Spacing.row) {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    if let id = item.conversationId, id == model.conversationID {
                        Text("当前对话").font(.caption).foregroundStyle(Color.secondaryLabel)
                    }
                    Text(item.question).foregroundStyle(Color.label).lineLimit(2)
                    if !request.term.isEmpty, let answer = item.answer, !answer.isEmpty {
                        Text(answer).font(.subheadline).foregroundStyle(Color.secondaryLabel).lineLimit(2)
                    }
                }
                Spacer(minLength: Spacing.tight)
                Text(item.createdAt.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN"))))
                    .font(.subheadline)
                    .foregroundStyle(Color.tertiaryLabel)
            }
            .frame(minHeight: 44, alignment: .leading)
            .padding(.vertical, Spacing.tight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
    }

    private func load(_ request: SearchRequest) async {
        guard !Task.isCancelled, request == self.request else { return }
        phase = .loading
        do {
            let term = request.term
            if !term.isEmpty { try await Task.sleep(for: .milliseconds(350)) }
            let items = try await model.loadHistory(matching: term.isEmpty ? nil : term)
            guard !Task.isCancelled, request == self.request else { return }
            phase = .loaded(items)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, request == self.request else { return }
            phase = .failed(userMessage(for: error))
        }
    }
}

private struct AskLoadKey: Equatable {
    let stylingChange: UUID
    let accountDataGeneration: UUID
}

private struct AskPackingRoute: Hashable {
    let listID: String
}

/// The history is source metadata only. Removing a source revokes future
/// access, not historical generated answers or archived physical bytes.
private struct AskMaterialHistorySheet: View {
    let controller: DurableAskController
    @Environment(\.dismiss) private var dismiss
    @State private var sourceToRevoke: String?
    @State private var showsConfirmation = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let scope = controller.materialScope, let input = scope.inputRunID {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(scope.available ? "本对话保留资料" : "当前引用已失效")
                                    .font(.subheadline.weight(.medium))
                                if scope.available {
                                    Text(materialLabel(count: scope.count, images: scope.imageCount ?? 0))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            revokeButton("撤销当前引用", input)
                        }
                    } else if controller.isLoadingMaterialScope || controller.isRevokingMaterial {
                        ProgressView()
                    } else if let error = controller.materialScopeError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("刷新引用") { Task { await controller.refreshMaterialScope() } }
                    } else {
                        Text("没有保留中的参考资料").foregroundStyle(.secondary)
                    }
                    Text("替换资料时，可在下一次添加新素材后选择保留。撤销无需发送消息，不会调用 AI。")
                        .font(.caption).foregroundStyle(.secondary)
                } header: {
                    Text("当前引用")
                }
                Section {
                    if let error = controller.materialHistoryError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("刷新") { Task { await controller.refreshMaterialHistory() } }
                    }
                    if controller.isLoadingMaterialHistory && controller.materialHistory.isEmpty {
                        ProgressView()
                    } else if controller.materialHistory.isEmpty && controller.materialHistoryError == nil {
                        Text("暂无历史资料").foregroundStyle(.secondary)
                    }
                    ForEach(controller.materialHistory) { source in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(materialLabel(count: source.count, images: source.imageCount))
                                    .font(.subheadline.weight(.medium))
                                if let date = source.date {
                                    Text(date.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Text(stateLabel(source.state)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if source.state != .revoked {
                                revokeButton("撤销", source.id)
                            }
                        }
                    }
                    if controller.materialHistoryNext != nil {
                        Button {
                            Task { await controller.refreshMaterialHistory(append: true) }
                        } label: {
                            if controller.isLoadingMaterialHistory { ProgressView() }
                            else { Text("加载更多") }
                        }
                        .disabled(controller.isLoadingMaterialHistory || controller.isRevokingMaterial)
                    }
                } header: {
                    Text("历史素材")
                } footer: {
                    Text("这里只显示素材来源、时间和数量。撤销后不再用于后续回答或恢复；已生成的历史回答仍保留，不等同于物理删除文件。")
                }
            }
            .navigationTitle("参考资料")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .refreshable {
                await controller.refreshMaterialScope()
                await controller.refreshMaterialHistory()
            }
            .task {
                await controller.refreshMaterialScope()
                await controller.refreshMaterialHistory()
            }
            .confirmationDialog("撤销此来源？", isPresented: $showsConfirmation,
                                titleVisibility: .visible, presenting: sourceToRevoke) { source in
                Button("撤销引用", role: .destructive) {
                    Task { await controller.revokeMaterial(inputRunID: source) }
                }
            } message: { _ in
                Text("该来源将不能再参与后续设计或中断恢复。历史回答不会删除。")
            }
        }
    }

    private func revokeButton(_ title: String, _ source: String) -> some View {
        Button(title, role: .destructive) {
            sourceToRevoke = source
            showsConfirmation = true
        }
        .font(.caption.weight(.medium))
        .buttonStyle(.borderless)
        .disabled(!controller.canManageMaterialReferences)
    }

    private func materialLabel(count: Int, images: Int) -> String {
        if images == 0 { return "\(count) 份文档" }
        if images == count { return "\(images) 张图片" }
        return "\(images) 张图片 · \(count - images) 份文档"
    }

    private func stateLabel(_ state: AskMaterialHistoryEntry.State) -> String {
        switch state {
        case .retained: return "当前引用"
        case .historical: return "历史素材"
        case .revoked: return "已撤销引用"
        case .reset: return "记忆清除后失效"
        }
    }
}

private struct AskComposerReferenceImage: Identifiable, Sendable {
    let id = UUID()
    let material: AskImageMaterial
}

private struct AskComposerDocument: Identifiable, Sendable {
    let id = UUID()
    let name: String
    let material: AskTextMaterial
}

private struct AskAttachment: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct AskTripSheetPresentation: Identifiable {
    let id = UUID()
    let source: PackingDesignSource?
    let intent: Wire.AskTripIntent?
}

private struct AskShoppingPresentation: Identifiable {
    let id = UUID()
    let source: ShoppingDesignSource?
    let decisionID: String?
    let onDecision: (Wire.WardrobeDecisionResponse) -> Void
}

private enum AskScrollTarget: Hashable, Sendable {
    case currentOutfit
    case turn(UUID)
    case packingList(String)
    case purchase(String)
    case importReview(UUID)
    case answerGarments(UUID)
    case pendingGarments
    case pendingAnswer
    case assistantFeedback
}

private struct AskFocusScrollRequest: Equatable {
    let nonce: UUID
    let target: AskScrollTarget
}

/// A stable, cheap key for debouncing streamed answer growth. Content itself
/// is deliberately not retained in view identity; only the last delta length
/// matters for deciding when to follow the live answer.
struct AskStreamScrollKey: Equatable {
    let runID: String?
    let messageID: String?
    let contentLength: Int
    let followsSubmittedTurn: Bool
}

struct AskGarmentFocusKey: Equatable {
    let itemID: String?
    let garmentIDs: [String]
}

private extension AskGarmentPresentation.Destination {
    var scrollTarget: AskScrollTarget {
        switch self {
        case let .answer(id): .answerGarments(id)
        case .pending: .pendingGarments
        case .currentOutfit: .currentOutfit
        }
    }
}

private enum AskTimelineItem: Identifiable {
    case turn(AskModel.Entry)
    case packingList(Wire.PackingListResponse)
    case purchase(Wire.WardrobeDecisionResponse)
    case importReview(AskPhotoImportModel.Batch)

    var id: AskScrollTarget {
        switch self {
        case let .turn(entry): .turn(entry.id)
        case let .packingList(list): .packingList(list.packingListId)
        case let .purchase(decision): .purchase(decision.id)
        case let .importReview(batch): .importReview(batch.id)
        }
    }

    var createdAt: Date? {
        switch self {
        case let .turn(entry): entry.createdAt
        case let .packingList(list): list.createdAt
        case let .purchase(decision): decision.createdAt
        case let .importReview(batch): batch.createdAt
        }
    }

    /// Stable tie-breakers retain the same order after reopening a conversation.
    var sortKey: String {
        switch self {
        case let .turn(entry): "0-\(entry.id)"
        case let .packingList(list): "1-\(list.packingListId)"
        case let .purchase(decision): "2-\(decision.id)"
        case let .importReview(batch): "3-\(batch.id)"
        }
    }
}

private struct StylingSwapTarget: Identifiable {
    let outfit: Wire.OutfitResponse
    let item: BoardItem
    var id: String { outfit.outfitId + item.itemID }
}

/// A saved outfit is the working result. The conversation can keep changing
/// while image work finishes against its own immutable outfit identifier.
private struct StylingCard: View {
    let model: AskModel
    let styling: Wire.StylingResponse
    var focusedGarmentID: String? = nil
    let onPacking: () -> Void
    @State private var swapTarget: StylingSwapTarget?
    @State private var showPieces = false
    @State private var showsWearFeedback = false

    private var outfit: Wire.OutfitResponse { styling.outfit }
    private var actions: TodayModel { model.outfitActions }
    private var adoptionTitle: String {
        if styling.status == .adopted {
            if let day = styling.recommendationDate, day != JournalDay.today {
                return "已安排在\(Garment.day(day) ?? day)"
            }
            return "已放到今日"
        }
        if let day = model.designConstraints?.targetDate, day > JournalDay.today {
            return "安排在\(Garment.day(day) ?? day)"
        }
        return "就这套，放到今日"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            if model.needsOutfitUpdate {
                Text("新要求还没有应用，下面仍是上一套。")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondaryLabel)
            }
            if !showPieces, let image = actions.generatedImages[outfit.outfitId] {
                GarmentImage(url: image, forceOriginal: true, fit: true, photoAspectRatio: 2.0 / 3.0)
                    .accessibilityHidden(false)
                    .accessibilityLabel("当前搭配的整套效果图")
            } else {
                OutfitBoard(items: actions.boardItems(for: outfit, useOriginalPhotoFallback: true)) { item in
                    openReplacement(item)
                }
            }
            imageAction
            if model.isUpdatingDesign { ProgressView("正在保存修改…") }
            if let failure = model.actionFailure {
                Text(failure).font(.subheadline).foregroundStyle(Color.secondaryLabel)
                if model.canRetryAction {
                    Button("重试刚才的操作") { Task { await model.retryDesignAction() } }
                        .buttonStyle(.glass)
                        .disabled(model.isBusy || model.needsLatestVersion)
                }
            }
            HStack(spacing: Spacing.control) {
                Button {
                    Task { await model.adopt() }
                } label: {
                    Text(adoptionTitle)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(model.isBusy || model.needsLatestVersion || model.needsOutfitUpdate || styling.status == .adopted)
                .accessibilityIdentifier("ask.adoptOutfit")
                Menu {
                    Button("出行打包", systemImage: "suitcase", action: onPacking)
                        .disabled(model.needsLatestVersion || model.needsOutfitUpdate)
                    Button(
                        model.hasWearFeedback(for: styling) ? "修改穿着感受" : "记录穿着感受",
                        systemImage: "square.and.pencil"
                    ) { showsWearFeedback = true }
                    .accessibilityIdentifier("ask.wearFeedback")
                    if actions.generatedImages[outfit.outfitId] != nil {
                        Button("获取最新整套图", systemImage: "arrow.clockwise") {
                            Task { await actions.generateImage(for: outfit) }
                        }
                        .disabled(actions.generatingOutfits.contains(outfit.outfitId))
                    }
                    Divider()
                    Button(
                        actions.favoriteOutfitIDs.contains(outfit.outfitId) ? "取消收藏" : "收藏这套",
                        systemImage: "heart"
                    ) { Task { await actions.toggleFavorite(outfit) } }
                    .disabled(actions.changingFavorites.contains(outfit.outfitId))
                    if styling.status == .adopted, actions.wear.offersWear(outfit.outfitId, deviceDay: JournalDay.today) {
                        let worn = actions.wear.isWorn(outfit.outfitId, deviceDay: JournalDay.today)
                        Button(
                            worn ? "撤销今天的穿着记录" : "今天穿了这套",
                            systemImage: worn ? "arrow.uturn.backward" : "checkmark"
                        ) { Task { await actions.setWorn(!worn, for: outfit.outfitId, on: styling.recommendationDate) } }
                        .disabled(!actions.canSetWorn(!worn, for: outfit.outfitId, on: styling.recommendationDate))
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 18, height: 18)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .disabled(model.isBusy)
                .accessibilityLabel("这套搭配的操作")
                .accessibilityIdentifier("ask.outfitActions")
            }
            pieces
            DisclosureGroup("搭配依据与要求") {
                VStack(alignment: .leading, spacing: Spacing.control) {
                    Text(outfit.reason)
                        .font(.body)
                        .foregroundStyle(Color.secondaryLabel)
                    if !model.needsOutfitUpdate { DesignConditions(model: model) }
                }
                .padding(.top, Spacing.tight)
            }
            .font(.subheadline)
        }
        .task(id: outfit.outfitId) { await actions.loadGeneratedImage(for: outfit.outfitId) }
        .sheet(item: $swapTarget) { target in
            SwapSheet(
                outfit: target.outfit, slot: target.item, model: actions,
                onRevision: model.acceptRevision, onConflict: { await model.restoreCurrent() }
            )
        }
        .sheet(isPresented: $showsWearFeedback) {
            DesignFeedbackSheet(styling: styling, model: model)
        }
    }

    @ViewBuilder private var imageAction: some View {
        let id = outfit.outfitId
        if actions.generatedImages[id] != nil {
            Picker("搭配展示", selection: $showPieces) {
                Text("整套图").tag(false)
                Text("看单品").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("ask.imageMode")
        }
        if actions.generatingOutfits.contains(id) {
            ProgressView(actions.outfitImageProgressText(for: id)).font(.footnote)
        } else if let issue = actions.outfitImageIssues[id] {
            Text(issue).font(.footnote).foregroundStyle(Color.secondaryLabel)
        }
        if actions.generatedImages[id] == nil, !actions.generatingOutfits.contains(id) {
            Button(actions.outfitImageIssues[id] == nil ? "看一下整套效果" : "重新生成整套图", systemImage: "sparkles") {
                Task { await actions.generateImage(for: outfit) }
            }
            .buttonStyle(.glass)
            .disabled(model.isBusy)
        }
    }

    private var pieces: some View {
        VStack(spacing: 0) {
            ForEach(actions.boardItems(for: outfit)) { item in
                let locked = model.lockedItemIDs.contains(item.itemID)
                let isFocused = focusedGarmentID == item.itemID
                HStack(spacing: Spacing.control) {
                    Text(Garment.category(item.role))
                        .font(.caption)
                        .foregroundStyle(isFocused ? Color.accent : Color.tertiaryLabel)
                        .frame(width: 48, alignment: .leading)
                    Text(item.name)
                        .font(isFocused ? .subheadline.weight(.semibold) : .subheadline)
                        .foregroundStyle(isFocused ? Color.accent : Color.label)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Menu {
                        Button("换一件", systemImage: "arrow.triangle.2.circlepath") { openReplacement(item) }
                            .disabled(locked)
                        Button(locked ? "取消保留" : "保留这件", systemImage: locked ? "lock.open" : "lock") {
                            Task { await model.toggleLock(item.itemID) }
                        }
                    } label: {
                        Label(locked ? "已保留" : "调整", systemImage: locked ? "lock" : "ellipsis")
                            .font(.subheadline)
                            .frame(minHeight: 44)
                    }
                    .disabled(model.isBusy || model.needsLatestVersion || model.needsOutfitUpdate)
                    .accessibilityLabel("调整\(item.name)")
                }
                Divider().overlay(Color.separator)
            }
        }
    }

    private func openReplacement(_ item: BoardItem) {
        guard !model.isBusy, !model.needsLatestVersion, !model.needsOutfitUpdate else { return }
        if model.lockedItemIDs.contains(item.itemID) {
            model.notice = "这件已经保留。取消保留后，可以再换一件。"
        } else { swapTarget = StylingSwapTarget(outfit: outfit, item: item) }
    }
}

private struct HistoricalStylingCard: View {
    let model: AskModel
    let styling: Wire.StylingResponse

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.row) {
                Text(styling.outfit.title)
                    .font(.display(24, relativeTo: .title2))
                    .foregroundStyle(Color.label)
                WearFeedbackButton(model: model, styling: styling)
                OutfitBoard(items: model.outfitActions.boardItems(
                    for: styling.outfit, useOriginalPhotoFallback: true
                ))
                Text(styling.outfit.reason)
                    .foregroundStyle(Color.secondaryLabel)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .background(Color.background)
        .navigationTitle("第\(styling.revision)版搭配")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}

private struct WearFeedbackButton: View {
    let model: AskModel
    let styling: Wire.StylingResponse
    @State private var isOpen = false

    var body: some View {
        Button(
            model.hasWearFeedback(for: styling) ? "修改穿着感受" : "记录穿着感受",
            systemImage: "square.and.pencil"
        ) {
            isOpen = true
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .accessibilityIdentifier("ask.wearFeedback")
        .sheet(isPresented: $isOpen) {
            DesignFeedbackSheet(styling: styling, model: model)
        }
    }
}

private struct DesignConditions: View {
    let model: AskModel

    var body: some View {
        if let constraints = model.designConstraints {
            VStack(alignment: .leading, spacing: Spacing.tight) {
                if let day = constraints.targetDate, let date = Garment.day(day) {
                    if day < JournalDay.today {
                        Text("这份计划的日期已过，采用时会放到今日。")
                    } else { Text("准备在\(date)穿") }
                }
                if let goal = constraints.goal, !goal.isEmpty {
                    Text("这次想要：\(goal)")
                }
                if let style = constraints.targetStyle, !style.isEmpty, style != constraints.goal {
                    Text("想尝试：\(StylingText.styles(style))")
                }
                if constraints.exploration == true {
                    Text("这是本次尝试，不会自动改掉长期偏好。")
                }
                ForEach(Array((constraints.notes ?? []).enumerated()), id: \.offset) { _, note in
                    Text(note)
                }
                if !model.lockedItemIDs.isEmpty {
                    Text("保留：\(model.lockedItemIDs.map(model.itemName).joined(separator: "、"))")
                }
                if !model.excludedItemIDs.isEmpty {
                    Text("这次不用")
                        .foregroundStyle(Color.tertiaryLabel)
                    FlowLayout {
                        ForEach(model.excludedItemIDs, id: \.self) { id in
                            Button {
                                Task { await model.removeExclusion(id) }
                            } label: {
                                Label(model.itemName(id), systemImage: "xmark")
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.isBusy || model.needsLatestVersion || model.needsOutfitUpdate)
                            .accessibilityLabel("取消本次排除：\(model.itemName(id))")
                        }
                    }
                }
            }
            .font(.subheadline)
            .foregroundStyle(Color.secondaryLabel)
        }
    }
}


/// The same native garment component is used by pending and canonical turns.
/// Horizontal reveal is local to this row; vertical positioning is handled
/// by the owning Ask page. Historical occurrences have no active focus.
private struct AskGarmentRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let garments: [AskGarment]
    let focusedGarmentID: String?
    let isDurableAnswer: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: Spacing.control) {
                    ForEach(garments) { garment in
                        garmentTile(garment).id(garment.id)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .contentMargins(.horizontal, Spacing.screen, for: .scrollContent)
            .padding(.horizontal, -Spacing.screen)
            // Focus may arrive before wardrobe hydration. Re-key on both the
            // requested ID and the resolved row contents so late-arriving cards
            // are still revealed instead of silently missing the scroll.
            .task(id: AskGarmentFocusKey(itemID: focusedGarmentID, garmentIDs: garments.map(\.id))) {
                guard let itemID = focusedGarmentID,
                      garments.contains(where: { $0.id == itemID }) else { return }
                await Task.yield()
                guard !Task.isCancelled, focusedGarmentID == itemID else { return }
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    proxy.scrollTo(itemID, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func garmentTile(_ garment: AskGarment) -> some View {
        let isFocused = focusedGarmentID == garment.id
        let identifier = isDurableAnswer ? "ask.durable.garment.\(garment.id)" : "ask.garment.\(garment.id)"
        let tile = VStack(alignment: .leading, spacing: 6) {
            GarmentImage(url: garment.imageURL)
                .frame(width: 104, height: 130)
                .background(Color.elevatedBackground, in: .rect(cornerRadius: Radius.tile))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.tile)
                        .strokeBorder(isFocused ? Color.accent : Color.separator, lineWidth: isFocused ? 2 : 1)
                )
            Text(garment.name)
                .font(.caption)
                .foregroundStyle(isFocused ? Color.accent : Color.secondaryLabel)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(width: 104, alignment: .leading)
        }
        if garment.isInWardrobe {
            NavigationLink(value: garment.id) { tile }
                .buttonStyle(.plain)
                .accessibilityLabel(garment.name)
                .accessibilityIdentifier(identifier)
                .accessibilityValue(isFocused ? Text("已聚焦") : Text(""))
        } else {
            tile
                .accessibilityElement(children: .combine)
                .accessibilityLabel(garment.name)
                .accessibilityIdentifier(identifier)
                .accessibilityValue(isFocused ? Text("已聚焦") : Text(""))
        }
    }
}

private struct AskAnswerComponentsView: View {
    let composition: AskAnswerComposition
    let focusedGarmentID: String?
    let isDurableAnswer: Bool
    let garmentRowTarget: AskScrollTarget?
    var narrativeIdentifier = "ask.answer"
    let onTrip: (Wire.AskTripIntent) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            ForEach(composition.components) { component in
                switch component {
                case let .weather(weather):
                    AskWeatherComponent(weather: weather)
                case let .narrative(text):
                    Text(text)
                        .font(.body)
                        .foregroundStyle(Color.secondaryLabel)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .accessibilityIdentifier(narrativeIdentifier)
                case let .styling(styling, needsOutfitUpdate):
                    NavigationLink(value: styling) {
                        AskStylingComponent(styling: styling, needsOutfitUpdate: needsOutfitUpdate)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("ask.stylingRevision.\(styling.revision)")
                case let .garments(garments):
                    if let garmentRowTarget {
                        AskGarmentRow(
                            garments: garments, focusedGarmentID: focusedGarmentID, isDurableAnswer: isDurableAnswer
                        )
                        .id(garmentRowTarget)
                    } else {
                        AskGarmentRow(
                            garments: garments, focusedGarmentID: focusedGarmentID, isDurableAnswer: isDurableAnswer
                        )
                    }
                case let .trip(intent):
                    AskTripComponent(intent: intent) {
                        onTrip(intent)
                    }
                }
            }
        }
    }
}

private struct AskWeatherComponent: View {
    let weather: Wire.AskWeatherContext

    private var dateLabel: String {
        // OpenAPI format: date is a calendar value, not a timestamp.
        let parts = weather.date.split(separator: "-")
        guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) else {
            return weather.date
        }
        return "\(month)月\(day)日"
    }

    var body: some View {
        HStack(alignment: .center, spacing: Spacing.control) {
            Image(systemName: "cloud")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(Color.secondaryLabel)
                .frame(width: 40, height: 44)
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(weather.locationName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.label)
                Text("\(dateLabel) · 天气参考")
                    .font(.caption)
                    .foregroundStyle(Color.tertiaryLabel)
                Text(weather.condition)
                    .font(.subheadline)
                    .foregroundStyle(Color.secondaryLabel)
            }
            Spacer(minLength: Spacing.tight)
            VStack(alignment: .trailing, spacing: Spacing.tight) {
                Text("\(Int(weather.temperatureC.rounded()))°")
                    .font(.display(28, relativeTo: .title2))
                    .foregroundStyle(Color.label)
                    .monospacedDigit()
                Text("降雨概率 \(Int((weather.rainProbability * 100).rounded()))%")
                    .font(.caption)
                    .foregroundStyle(Color.secondaryLabel)
                    .monospacedDigit()
                if let feelsLike = weather.feelsLikeC {
                    Text("体感 \(Int(feelsLike.rounded()))°")
                        .font(.caption)
                        .foregroundStyle(Color.tertiaryLabel)
                        .monospacedDigit()
                }
            }
        }
        .padding(Spacing.row)
        .background(Color.fill, in: .rect(cornerRadius: Radius.tile))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ask.component.weather")
    }
}

private struct AskStylingComponent: View {
    let styling: Wire.StylingResponse
    let needsOutfitUpdate: Bool

    var body: some View {
        HStack(spacing: Spacing.control) {
            Image(systemName: "tshirt")
                .font(.title3)
                .foregroundStyle(Color.secondaryLabel)
                .frame(width: 36, height: 40)
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text(needsOutfitUpdate ? "上一套搭配" : "搭配方案")
                    .font(.caption)
                    .foregroundStyle(Color.tertiaryLabel)
                Text(styling.outfit.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.label)
                    .lineLimit(1)
                Text("第\(styling.revision)版 · \(styling.outfit.items.count) 件单品")
                    .font(.caption)
                    .foregroundStyle(Color.secondaryLabel)
            }
            Spacer(minLength: Spacing.tight)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.tertiaryLabel)
        }
        .padding(Spacing.row)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.fill, in: .rect(cornerRadius: Radius.tile))
        .accessibilityElement(children: .combine)
    }
}

private struct AskTripComponent: View {
    let intent: Wire.AskTripIntent
    let onCreate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.control) {
            HStack(spacing: Spacing.tight) {
                Image(systemName: "suitcase.rolling")
                    .foregroundStyle(Color.secondaryLabel)
                Text("行程打包")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.label)
                Spacer()
                if let days = intent.durationDays {
                    Text("\(days) 天")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondaryLabel)
                }
            }
            let facts = [intent.destination, Garment.day(intent.departureDate).map { "\($0)出发" }]
                .compactMap { $0 }.joined(separator: " · ")
            Text(facts.isEmpty ? "可以补充行程，按天安排衣物。" : facts)
                .font(.subheadline)
                .foregroundStyle(Color.secondaryLabel)
            Button("核对行程", systemImage: "calendar") {
                onCreate()
            }
            .buttonStyle(.glass)
            .accessibilityIdentifier("ask.trip.createPackingList")
        }
        .padding(Spacing.row)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.fill, in: .rect(cornerRadius: Radius.tile))
        .accessibilityIdentifier("ask.component.trip")
    }
}

private struct AskStructuredPresentationKey: Equatable {
    let componentKinds: [AskAnswerComponentKind]
    let canonical: Bool
}

/// One question and what came back.
private struct AskEntryView: View {
    let entry: AskModel.Entry
    let model: AskModel
    let garments: [AskGarment]
    var isDurableAnswer = false
    var executionDetails: AskExecutionDetails? = nil
    var focusedGarmentID: String? = nil
    var isProvisional = false
    var isResolving = false
    var resolutionError: String? = nil
    var onRetryResolution: () -> Void = {}
    var allowRecovery = true
    var onEditQuestion: () -> Void = {}
    var onStructuredComponentsPresented: (Bool) -> Void = { _ in }
    var onTrip: (Wire.AskTripIntent) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            Divider().overlay(Color.separator)
            Text(entry.question)
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.label)
                .accessibilityIdentifier("ask.question.\(entry.id)")
            if let executionDetails {
                AskExecutionDetailsView(details: executionDetails)
                    .id(executionDetails.runID)
            }
            switch entry.state {
            case .asking:
                HStack(spacing: Spacing.tight) {
                    ProgressView()
                    Text("正在翻你的衣橱…")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondaryLabel)
                }
            case let .answered(_, text, _):
                if entry.needsOutfitUpdate {
                    Text("本次已记下新条件，还没有生成新搭配。")
                        .font(.footnote)
                        .foregroundStyle(Color.secondaryLabel)
                }
                let recovery = model.packingRecovery(for: entry)
                let hasList = model.packingAnchorEntryID == entry.id
                let composition = AskAnswerComposition(
                    text: answerCopy(text, recovery: recovery, hasList: hasList),
                    weatherContexts: entry.weatherContexts,
                    styling: entry.styling,
                    needsOutfitUpdate: entry.needsOutfitUpdate,
                    garments: garments,
                    tripIntent: hasList || recovery != nil ? nil : entry.tripIntent
                )
                AskAnswerComponentsView(
                    composition: composition,
                    focusedGarmentID: focusedGarmentID,
                    isDurableAnswer: isDurableAnswer,
                    garmentRowTarget: .answerGarments(entry.id),
                    narrativeIdentifier: isProvisional ? "ask.durable.liveMessage.\(entry.id)" : "ask.answer",
                    onTrip: onTrip
                )
                .onChange(of: AskStructuredPresentationKey(
                    componentKinds: composition.components.map(\.kind).filter { $0 != .narrative },
                    canonical: !isProvisional
                ), initial: true) { _, presentation in
                    // View presentation, not remote image download or pixels-on-screen.
                    if !presentation.componentKinds.isEmpty {
                        onStructuredComponentsPresented(presentation.canonical)
                    }
                }
                if isProvisional {
                    if isResolving && text.isEmpty {
                        Text("正在取回回答…")
                            .font(.footnote)
                            .foregroundStyle(Color.secondaryLabel)
                            .accessibilityIdentifier("ask.durable.resolvingAnswer")
                    }
                    if let resolutionError {
                        Text(resolutionError).font(.footnote).foregroundStyle(Color.secondaryLabel)
                        Button("重新读取回答", action: onRetryResolution)
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accent)
                            .accessibilityIdentifier("ask.durable.retryResolveAnswer")
                    }
                } else if entry.failureReason != nil && !hasList && entry.id == model.entries.last?.id {
                    HStack(spacing: Spacing.control) {
                        if recovery != nil {
                            Button {
                                Task { await model.recoverPacking(entry) }
                            } label: {
                                if model.packing.isCreating {
                                    ProgressView("正在打包…")
                                } else {
                                    Label("按原要求打包", systemImage: "suitcase.rolling")
                                }
                            }
                            .buttonStyle(.glass)
                            .accessibilityIdentifier("ask.retryPacking")
                        }
                        Button("修改问题", systemImage: "pencil", action: onEditQuestion)
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accent)
                            .accessibilityIdentifier("ask.editFailedQuestion")
                    }
                    .disabled(!allowRecovery || model.isBusy)
                } else if model.canGiveFeedback(entry) { feedback }
            case .unavailable:
                note("问问暂时还答不了，可以稍后重试。")
                recovery
            case let .failed(message):
                note(message)
                recovery
            }
        }
    }

    private func answerCopy(
        _ original: String, recovery: Wire.CreatePackingListRequest?, hasList: Bool
    ) -> String {
        if let recovery {
            let shared = recovery.singleOutfit == true ? "，只带一套" : ""
            return "上次没能生成清单。\(recovery.destination ?? "附近")玩 \(recovery.days) 天\(shared)，可以直接按原要求打包。"
        }
        if hasList, entry.failureReason != nil, let list = model.packingList {
            if list.items.isEmpty { return "清单已建好，衣橱里暂时没找到合适的搭配。" }
            return list.departureDate == nil
                ? "已经按当季选好衣物。出发日期未定，没参考天气预报。"
                : "已按行程重新打包，下面可以查看每天的搭配。"
        }
        return original
    }

    private var recovery: some View {
        HStack(spacing: Spacing.control) {
            Button("再问一次") { Task { await model.retry(entry) } }
                .buttonStyle(.glass)
                .disabled(model.isBusy || model.needsLatestVersion)
            Button("新对话") { Task { await model.startOver() } }
                .buttonStyle(.glass)
                .disabled(model.isBusy)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(Color.secondaryLabel)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.row)
            .background(Color.fill, in: .rect(cornerRadius: Radius.tile))
    }

    private var feedback: some View {
        HStack(spacing: 0) {
            feedbackButton(.like, title: "有帮助", symbol: "hand.thumbsup")
            feedbackButton(.dislike, title: "没帮上", symbol: "hand.thumbsdown")
        }
    }

    private func feedbackButton(_ kind: FeedbackKind, title: String, symbol: String) -> some View {
        let isSelected = entry.feedback == kind
        return Button {
            Task { await model.sendFeedback(kind, for: entry) }
        } label: {
            Image(systemName: isSelected ? "\(symbol).fill" : symbol)
                .font(.subheadline)
                .foregroundStyle(isSelected ? Color.accent : Color.secondaryLabel)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(entry.feedback != nil)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

