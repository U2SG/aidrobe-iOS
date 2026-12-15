import AidrobeKit
import SwiftUI

/// Today reads as one page of a daily: the date, one outfit laid out from the
/// user's own garments, why it was chosen, and a single decision to make.
struct TodayView: View {
    @Environment(AppModel.self) private var app
    @State private var model: TodayModel?

    var body: some View {
        // ZStack, not Group: with no model yet a Group is empty and its
        // modifiers (including the task that creates the model) attach to nothing.
        ZStack {
            if let model {
                switch model.phase {
                case .loading:
                    ProgressView("正在看你的衣橱…")
                case let .failed(message):
                    ContentUnavailableView {
                        Label("没能拿到今天的搭配", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("再试一次") { Task { await model.load() } }
                            .buttonStyle(.glass)
                    }
                case .loaded:
                    if model.isReady {
                        TodayPage(model: model)
                    } else {
                        TodayEmptyPage(guidance: model.today?.guidanceText) { await model.load() }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.background)
        .overlay {
            if let sky = model?.sky { WeatherLight(visual: sky) }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: app.todayChange) {
            if model == nil {
                model = TodayModel(
                    api: app.api, wardrobe: app.wardrobe,
                    onRevision: app.stylingDidChange, onFavoritesChange: app.favoritesDidChange,
                    onWearChange: app.outfitActionsDidChange, pendingWear: app.pendingWear
                )
            }
            await model?.load()
        }
    }
}

private struct TodayHeader: View {
    let title: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Date.now.formatted(.dateTime.month().day().weekday(.wide).locale(Locale(identifier: "zh_CN"))))
                .kicker()
            Text(title)
                .font(.display(34, weight: .black, relativeTo: .largeTitle))
                .foregroundStyle(Color.label)
        }
    }
}

private struct TodayEmptyPage: View {
    let guidance: String?
    let reload: () async -> Void
    @State private var isImporting = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.row) {
                TodayHeader(title: "还搭不出一套")
                Text(guidance ?? "衣橱里至少要有一件上装、一件下装和一双鞋。先放进几件常穿的，明早就有搭配。")
                    .font(.body)
                    .foregroundStyle(Color.secondaryLabel)
                Button("添加衣物") { isImporting = true }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .padding(.top, Spacing.tight)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .refreshable { await reload() }
        .sheet(isPresented: $isImporting) {
            ImportFlowView { Task { await reload() } }
        }
    }
}

private struct SwapTarget: Identifiable {
    let outfit: Wire.OutfitResponse
    let slot: BoardItem
    let offersTooCasualReason: Bool

    var id: String { outfit.outfitId + slot.slotID }
}

private struct TodayPage: View {
    let model: TodayModel
    @Environment(AppModel.self) private var app
    @State private var currentID: String?
    @State private var swapTarget: SwapTarget?
    @State private var feedbackOutfit: Wire.OutfitResponse?
    @State private var showsContext = false
    @State private var shareDraft: OutfitShareDraft?
    @State private var showPieces: Set<String> = []
    @State private var showsGarmentDetails = false
    @State private var showsReasons = false

    private var outfit: Wire.OutfitResponse {
        model.outfits.first { $0.outfitId == currentID } ?? model.outfits[0]
    }

    private var isWorn: Bool { model.wear.isWorn(outfit.outfitId, deviceDay: JournalDay.today) }

    var body: some View {
        // A refresh can come back empty; the parent swaps this page out, but
        // never index into an empty list on the way.
        if !model.outfits.isEmpty { page }
    }

    private var page: some View {
        @Bindable var model = model
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding(.horizontal, Spacing.screen)
                    .padding(.top, Spacing.tight)
                pager
                    .padding(.top, Spacing.row)
                VStack(alignment: .leading, spacing: Spacing.section) {
                    caption
                    pieces
                    reasons
                    prep
                }
                .padding(.horizontal, Spacing.screen)
                .padding(.top, Spacing.row)
                .padding(.bottom, Spacing.section)
            }
        }
        .refreshable { await model.load() }
        .safeAreaBar(edge: .bottom) { actionBar }
        .scrollEdgeEffectStyle(.hard, for: .bottom)
        .toast($model.notice)
        .task(id: outfit.outfitId) { await model.loadGeneratedImage(for: outfit.outfitId) }
        .sheet(item: $swapTarget) { target in
            SwapSheet(
                outfit: target.outfit, slot: target.slot, model: model, offersTooCasualReason: target.offersTooCasualReason
            )
        }
        .sheet(item: $feedbackOutfit) { outfit in
            FeedbackSheet(outfit: outfit, model: model)
        }
        .sheet(isPresented: $showsContext) {
            ContextSheet(model: model)
        }
        .sheet(item: $shareDraft) { draft in
            OutfitShareSheet(draft: draft)
        }
        .sensoryFeedback(.success, trigger: model.wear.wornIDs)
        .sensoryFeedback(.selection, trigger: currentID)
        .onChange(of: model.revisedOutfitID) { currentID = model.revisedOutfitID }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.control) {
            HStack(alignment: .bottom) {
                TodayHeader(title: isWorn ? "今天就这套" : "今天怎么穿")
                Spacer()
                Button {
                    showsContext = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("今天的情况")
            }
            if let line = contextLine {
                Text(line)
                    .font(.subheadline)
                    .foregroundStyle(Color.secondaryLabel)
            }
            if model.needsLatestVersion {
                Text("这套已经有新修改，读取最新搭配后可以继续调整。")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondaryLabel)
                Button("读取最新搭配") { Task { await model.load() } }
                    .buttonStyle(.glass)
            }
        }
    }

    /// Weather and any situation the user stated, in one quiet line.
    private var contextLine: String? {
        var parts: [String] = []
        if let weather = model.weather {
            parts.append("\(weather.condition) \(Int(weather.temperatureC.rounded()))°")
            if abs(weather.feelsLikeC - weather.temperatureC) >= 2 {
                parts.append("体感 \(Int(weather.feelsLikeC.rounded()))°")
            }
            if weather.rainProbability >= 0.3 {
                parts.append("降雨 \(Int((weather.rainProbability * 100).rounded()))%")
            }
            if let place = weather.locationName { parts.append(place) }
        }
        if let context = model.appliedText ?? model.appliedChip?.title {
            parts.append("已按「\(context)」搭配")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Board

    private var pager: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: Spacing.control) {
                ForEach(model.outfits) { outfit in
                    let items = model.boardItems(for: outfit)
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        outfitPreview(outfit, items: items)
                            .overlay(alignment: .topTrailing) {
                                HStack(spacing: 0) {
                                    Button {
                                        shareDraft = OutfitShareDraft(
                                            items: items,
                                            date: Garment.day(model.today?.recommendationDate)
                                        )
                                    } label: {
                                        Image(systemName: "square.and.arrow.up")
                                            .foregroundStyle(Color.secondaryLabel)
                                            .frame(width: 44, height: 44)
                                            .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("分享这套")
                                    .disabled(model.isPreparingShare(for: outfit))
                                    favoriteButton(outfit)
                                }
                            }

                        outfitImageActions(outfit)
                    }
                    .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, Spacing.screen, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $currentID)
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private func outfitPreview(_ outfit: Wire.OutfitResponse, items: [BoardItem]) -> some View {
        if !showPieces.contains(outfit.outfitId), let image = model.generatedImages[outfit.outfitId] {
            GarmentImage(url: image, forceOriginal: true, fit: true, photoAspectRatio: 2.0 / 3.0)
                .accessibilityHidden(false)
                .accessibilityLabel("AI 生成的整套搭配图")
        } else {
            OutfitBoard(items: items) { slot in
                guard !model.needsLatestVersion, !model.isRevising, !model.isRefreshing else { return }
                openSwap(for: slot, in: outfit)
            }
        }
    }

    private func openSwap(for slot: BoardItem, in outfit: Wire.OutfitResponse) {
        swapTarget = SwapTarget(
            outfit: outfit, slot: slot,
            offersTooCasualReason: model.today?.offersTooCasualSwapReason(for: slot.role) == true
        )
    }

    @ViewBuilder
    private func outfitImageActions(_ outfit: Wire.OutfitResponse) -> some View {
        let id = outfit.outfitId
        if model.generatedImages[id] != nil {
            HStack(spacing: Spacing.control) {
                Picker("搭配图片", selection: Binding(
                    get: { showPieces.contains(id) },
                    set: { if $0 { showPieces.insert(id) } else { showPieces.remove(id) } }
                )) {
                    Text("整套图").tag(false)
                    Text("看单品").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("today.imagePresentation")
                Menu {
                    Button("获取最新整套图", systemImage: "arrow.clockwise") {
                        Task { await model.generateImage(for: outfit) }
                    }
                    .disabled(model.generatingOutfits.contains(id))
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("搭配图片操作")
            }
            if model.generatingOutfits.contains(id) {
                ProgressView(model.outfitImageProgressText(for: id))
                    .font(.footnote)
            }
            if let issue = model.outfitImageIssues[id] {
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(Color.secondaryLabel)
            }
        } else if model.generatingOutfits.contains(id) {
            ProgressView(model.outfitImageProgressText(for: id))
                .font(.footnote)
        } else {
            let issue = model.outfitImageIssues[id]
            if let issue {
                Text(issue)
                    .font(.footnote)
                    .foregroundStyle(Color.secondaryLabel)
            }
            Button(issue == nil ? "生成整套搭配图" : "重新生成整套图", systemImage: "sparkles") {
                Task { await model.generateImage(for: outfit) }
            }
            .buttonStyle(.glass)
        }
    }

    private func favoriteButton(_ outfit: Wire.OutfitResponse) -> some View {
        let isFavorite = model.favoriteOutfitIDs.contains(outfit.outfitId)
        return Button {
            Task { await model.toggleFavorite(outfit) }
        } label: {
            Image(systemName: isFavorite ? "heart.fill" : "heart")
                .font(.body)
                .foregroundStyle(isFavorite ? Color.accent : Color.tertiaryLabel)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(4)
        .sensoryFeedback(.impact, trigger: isFavorite)
        .disabled(model.changingFavorites.contains(outfit.outfitId))
        .accessibilityLabel(isFavorite ? "取消收藏" : "收藏这套")
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(outfit.title)
                    .font(.display(22, relativeTo: .title2))
                    .foregroundStyle(Color.label)
                Spacer()
                if model.outfits.count > 1, let index = model.outfits.firstIndex(where: { $0.outfitId == outfit.outfitId }) {
                    Text("\(index + 1) / \(model.outfits.count)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Color.tertiaryLabel)
                }
            }
            Text(outfit.reason)
                .font(.body)
                .foregroundStyle(Color.secondaryLabel)
            Button("聊聊这套", systemImage: "text.bubble") { app.discussOutfit(outfit) }
                .font(.subheadline)
                .frame(minHeight: 44)
                .disabled(model.needsLatestVersion || model.isRevising || model.isRefreshing)
        }
    }

    // MARK: Sections

    private var pieces: some View {
        DisclosureGroup("这套的 \(outfit.items.count) 件衣服", isExpanded: $showsGarmentDetails) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.boardItems(for: outfit)) { item in
                    Button {
                        openSwap(for: item, in: outfit)
                    } label: {
                        HStack(spacing: Spacing.row) {
                            Text(Garment.category(item.role))
                                .font(.subheadline)
                                .foregroundStyle(Color.tertiaryLabel)
                                .frame(width: 52, alignment: .leading)
                            Text(item.name)
                                .font(.body)
                                .foregroundStyle(Color.label)
                            Spacer(minLength: Spacing.tight)
                            Text("换一件")
                                .font(.subheadline)
                                .foregroundStyle(Color.secondaryLabel)
                        }
                        .frame(minHeight: 48)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isRevising || model.isRefreshing || model.wear.isSubmitting(outfit.outfitId))
                    Divider().overlay(Color.separator)
                }
            }
        }
        .tint(Color.secondaryLabel)
        .accessibilityIdentifier("today.pieces")
    }

    @ViewBuilder private var reasons: some View {
        let reasoning = outfit.reasoning ?? []
        // What the user told us earlier and how it changed this outfit comes
        // first and reads differently: it is the app keeping its promise.
        let remembered = reasoning.filter { $0._type == "feedback" }
        let others = reasoning.filter { $0._type != "feedback" }.prefix(3)
        if !reasoning.isEmpty {
            DisclosureGroup("为什么是这套", isExpanded: $showsReasons) {
                VStack(alignment: .leading, spacing: Spacing.control) {
                    ForEach(Array(remembered.enumerated()), id: \.offset) { _, reason in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("记得你说过")
                                .font(.caption.weight(.medium))
                                .kerning(1.5)
                                .foregroundStyle(Color.accent)
                            Text(reason.text)
                                .font(.body)
                                .foregroundStyle(Color.label)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.row)
                        .background(Color.accentSoft, in: .rect(cornerRadius: Radius.tile))
                    }
                    ForEach(Array(others.enumerated()), id: \.offset) { index, reason in
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.control) {
                            Text("0\(index + 1)")
                                .font(.display(15, weight: .regular, relativeTo: .subheadline))
                                .foregroundStyle(Color.accent)
                            Text(reason.text)
                                .font(.body)
                                .foregroundStyle(Color.secondaryLabel)
                        }
                    }
                }
            }
            .tint(Color.secondaryLabel)
            .accessibilityIdentifier("today.reasons")
        }
    }

    @ViewBuilder private var prep: some View {
        // "Fetch these pieces" only repeats the list above; show real preparation (ironing, drying).
        let steps = (outfit.prepSteps ?? []).filter { $0.key != "prep.fetch_unknown" }
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.control) {
                SectionHeading(title: "出门前")
                ForEach(steps, id: \.key) { step in
                    Text(step.fallbackText)
                        .font(.body)
                        .foregroundStyle(Color.secondaryLabel)
                }
            }
        }
    }

    // MARK: Actions

    private var actionBar: some View {
        let refreshLabel = model.outfits.count > 1 ? "换一套" : "重新搭"
        let shownID = outfit.outfitId
        let shownDay = model.today?.recommendationDate
        return GlassEffectContainer(spacing: Spacing.tight) {
            HStack(spacing: Spacing.tight) {
                Button {
                    Task { await another() }
                } label: {
                    Text(refreshLabel)
                        .opacity(model.isRefreshing ? 0 : 1)
                        .overlay {
                            if model.isRefreshing {
                                ProgressView()
                                    .controlSize(.small)
                                    .accessibilityHidden(true)
                            }
                        }
                }
                .buttonStyle(.glass)
                .disabled(model.isRefreshing)
                .accessibilityLabel(Text(refreshLabel))
                .accessibilityValue(model.isRefreshing ? Text("正在搭配") : Text(""))

                if isWorn {
                    Button {
                        feedbackOutfit = outfit
                    } label: {
                        Text(model.feedbackByOutfit[outfit.outfitId] == nil ? "说说穿着感受" : "已记下感受")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    if model.wear.offersWear(shownID, deviceDay: JournalDay.today) {
                        Button {
                            Task { await model.setWorn(false, for: shownID, on: shownDay) }
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .accessibilityLabel("撤销今天的穿着记录")
                        .accessibilityIdentifier("today.undoWear")
                        .disabled(!model.canSetWorn(false, for: shownID, on: shownDay))
                    }
                } else {
                    Button {
                        Task { await model.setWorn(true, for: shownID, on: shownDay) }
                    } label: {
                        Text("今天穿了这套").fontWeight(.semibold).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!model.canSetWorn(true, for: shownID, on: shownDay))
                    .accessibilityIdentifier("today.markWorn")
                    .accessibilityHint("记录今天实际穿过这套衣服")

                    Button {
                        feedbackOutfit = outfit
                    } label: {
                        Image(systemName: "hand.thumbsdown")
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("这套不合适")
                }
            }
            .controlSize(.large)
        }
        .padding(.horizontal, Spacing.screen)
        .padding(.bottom, Spacing.tight)
    }

    /// Next prepared outfit, or a fresh set when there is only one.
    private func another() async {
        let outfits = model.outfits
        guard outfits.count > 1, let index = outfits.firstIndex(where: { $0.outfitId == outfit.outfitId }) else {
            do {
                try await model.refresh(chip: model.appliedChip, text: model.appliedText)
                currentID = model.outfits.first?.outfitId
            } catch {
                model.notice = TodayModel.refreshMessage(error)
            }
            return
        }
        withAnimation { currentID = outfits[(index + 1) % outfits.count].outfitId }
    }
}

extension Wire.OutfitResponse: @retroactive Identifiable {
    public var id: String { outfitId }
}

/// The outfit as a flat-lay: every garment in a two-column arrangement sized
/// by how tall the piece is. Tapping a garment offers to swap it.
struct OutfitBoard: View {
    let items: [BoardItem]
    var pictures: [String: GarmentRender]?
    var onTap: ((BoardItem) -> Void)?

    private let gap: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            let frames = OutfitBoardLayout.frames(for: items.map(\.role))
            ZStack(alignment: .topLeading) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    tile(item, in: rect(frames[index], in: proxy.size))
                }
            }
        }
        .padding(gap)
        .aspectRatio(0.86, contentMode: .fit)
        .background(Color.elevatedBackground, in: .rect(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Color.separator))
    }

    /// A unit-square frame scaled to the board, inset by half the gap on every side.
    private func rect(_ frame: OutfitBoardLayout.Frame, in size: CGSize) -> CGRect {
        let x: CGFloat = size.width * frame.x + gap / 2
        let y: CGFloat = size.height * frame.y + gap / 2
        let width: CGFloat = max(0, size.width * frame.width - gap)
        let height: CGFloat = max(0, size.height * frame.height - gap)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func tile(_ item: BoardItem, in rect: CGRect) -> some View {
        Group {
            if let onTap {
                Button {
                    onTap(item)
                } label: {
                    piece(item)
                }
                .buttonStyle(.plain)
            } else if let pictures, let picture = pictures[item.id] {
                GarmentPicture(render: picture, fit: true, matchProductBackground: item.usesGeneratedCover)
            } else {
                piece(item)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .offset(x: rect.minX, y: rect.minY)
        .accessibilityLabel("\(Garment.category(item.role))，\(item.name)")
    }

    @ViewBuilder
    private func piece(_ item: BoardItem) -> some View {
        if let url = item.imageURL {
            GarmentImage(
                url: url, forceOriginal: item.usesGeneratedCover, fit: true,
                matchProductBackground: item.usesGeneratedCover
            )
        } else {
            RoundedRectangle(cornerRadius: Radius.tile)
                .fill(Color.fill)
                .overlay {
                    Text(item.name)
                        .font(.footnote)
                        .foregroundStyle(Color.secondaryLabel)
                        .multilineTextAlignment(.center)
                        .padding(Spacing.control)
                }
        }
    }
}

