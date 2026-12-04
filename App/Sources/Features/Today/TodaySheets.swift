import AidrobeKit
import SwiftUI

/// Swap one garment for another of the same kind from the wardrobe.
struct SwapSheet: View {
    let outfit: Wire.OutfitResponse
    let slot: BoardItem
    let model: TodayModel
    var offersTooCasualReason = false
    var onRevision: ((Wire.StylingResponse) -> Void)?
    var onConflict: (() async -> Bool)?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [Wire.ReplacementCandidateResponse]?
    @State private var failure: String?
    @State private var isSaving = false
    @State private var needsReload = false
    @State private var isTooCasualSelected = false
    @State private var pendingRequest: (itemID: String, reason: Wire.ReviseOutfitRequest.SwapReasonPayload?, id: String)?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: Spacing.control), count: 3)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.row) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("换一件\(Garment.category(slot.role))")
                        .font(.display(26, relativeTo: .title))
                        .foregroundStyle(Color.label)
                    Text("现在是「\(slot.name)」")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondaryLabel)
                }
                if let candidates {
                    if candidates.isEmpty {
                        Text("衣橱里暂时没有能替换的\(Garment.category(slot.role))。")
                            .font(.body)
                            .foregroundStyle(Color.secondaryLabel)
                            .padding(.top, Spacing.tight)
                    } else {
                        if offersTooCasualReason {
                            Toggle("原来这件太随意", isOn: $isTooCasualSelected)
                                .font(.subheadline)
                                .foregroundStyle(Color.label)
                                .tint(Color.accent)
                                .frame(minHeight: 44)
                                .disabled(isSaving || needsReload)
                        }
                        LazyVGrid(columns: columns, alignment: .leading, spacing: Spacing.row) {
                            ForEach(candidates, id: \.itemId) { candidate in
                                Button {
                                    Task { await save(candidate.itemId) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        GarmentImage(url: app.wardrobe.imageURL(candidate.itemId))
                                            .aspectRatio(0.8, contentMode: .fit)
                                        Text(app.wardrobe.item(candidate.itemId)?.displayName ?? candidate.title)
                                            .font(.caption)
                                            .foregroundStyle(Color.secondaryLabel)
                                            .lineLimit(2, reservesSpace: true)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(isSaving || needsReload)
                            }
                        }
                    }
                } else if failure == nil {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, Spacing.section)
                }
                if isSaving { ProgressView("正在保存这套搭配…") }
                if let failure {
                    Text(failure).font(.subheadline).foregroundStyle(Color.secondaryLabel)
                    if needsReload {
                        Button("查看最新搭配") {
                            Task {
                                guard !isSaving else { return }
                                isSaving = true
                                let recovered: Bool
                                if let onConflict { recovered = await onConflict() }
                                else { recovered = await model.reloadAfterConflict() }
                                isSaving = false
                                if recovered { dismiss() }
                                else { self.failure = "没能读取最新搭配，请再试一次。" }
                            }
                        }
                        .buttonStyle(.glass)
                        .disabled(isSaving)
                    } else {
                        Button("再试一次") {
                            Task {
                                if let pendingRequest { await save(pendingRequest.itemID) }
                                else { await load() }
                            }
                        }
                        .buttonStyle(.glass)
                        .disabled(isSaving)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
            .padding(.top, Spacing.tight)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color.background)
        .interactiveDismissDisabled(isSaving)
        .task { await load() }
    }

    private func load() async {
        failure = nil
        do { candidates = try await model.replacements(for: slot, in: outfit) }
        catch { failure = userMessage(for: error) }
    }

    private func save(_ itemID: String) async {
        guard !isSaving, !needsReload else { return }
        let swapReason: Wire.ReviseOutfitRequest.SwapReasonPayload? =
            offersTooCasualReason && isTooCasualSelected ? .tooCasual : nil
        // A retry must keep the exact operation id after a lost response.
        let requestID: String
        if let pendingRequest, pendingRequest.itemID == itemID, pendingRequest.reason == swapReason {
            requestID = pendingRequest.id
        } else {
            requestID = UUID().uuidString
            pendingRequest = (itemID, swapReason, requestID)
        }
        isSaving = true
        failure = nil
        defer { isSaving = false }
        do {
            let result = try await model.swap(slot, to: itemID, in: outfit, requestID: requestID, swapReason: swapReason)
            onRevision?(result)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            let apiError = error as? APIError
            needsReload = apiError?.status == 409
            if needsReload {
                failure = "这套已经有新修改，请先看最新版本。"
            } else if apiError?.status == 422, apiError?.reason == "same_replacement_item" {
                failure = "这件已经在搭配里，请换一件。"
            } else {
                failure = userMessage(for: error)
            }
        }
    }
}

/// How the outfit worked out. Tags come from the backend, so every one of
/// them is something the next recommendation can act on.
struct FeedbackSheet: View {
    let outfit: Wire.OutfitResponse
    let model: TodayModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind: FeedbackKind
    @State private var selected: Set<String> = []
    @State private var isSending = false
    @State private var errorMessage: String?

    init(outfit: Wire.OutfitResponse, model: TodayModel) {
        self.outfit = outfit
        self.model = model
        // Opened before wearing means "not this one"; after wearing, start neutral-positive.
        _kind = State(initialValue: model.wear.isWorn(outfit.outfitId, deviceDay: JournalDay.today) ? .like : .dislike)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.section) {
            Text("这套怎么样？")
                .font(.display(26, relativeTo: .title))
                .foregroundStyle(Color.label)
            Picker("感受", selection: Binding(get: { kind }, set: { value in
                guard kind != value else { return }
                kind = value
                selected.removeAll()
            })) {
                Text("挺好").tag(FeedbackKind.like)
                Text("不太合适").tag(FeedbackKind.dislike)
            }
            .pickerStyle(.segmented)
            FeedbackReasons(tags: model.feedbackTags, kind: kind, selected: $selected)
            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(Color.danger)
            }
            Spacer(minLength: 0)
            Button {
                let submission = (kind, selected.sorted())
                isSending = true
                errorMessage = nil
                Task {
                    if await model.sendFeedback(submission.0, tags: submission.1, for: outfit) {
                        dismiss()
                    } else {
                        errorMessage = model.notice ?? "没能保存反馈，请重试。"
                    }
                    isSending = false
                }
            } label: {
                Text(isSending ? "正在记下…" : "记下").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(isSending)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.screen)
        .padding(.top, Spacing.row)
        .presentationDetents([.medium])
        .presentationBackground(Color.background)
        .disabled(isSending)
        .interactiveDismissDisabled(isSending)
    }
}

private struct FeedbackReasons: View {
    let tags: [Wire.FeedbackTagResponse]
    let kind: FeedbackKind
    @Binding var selected: Set<String>

    private static let positiveKeys: Set<String> = ["complimented", "comfortable", "confident"]

    var body: some View {
        let matchingTags = tags.filter {
            $0.appliesTo.contains(.overall) && (Self.positiveKeys.contains($0.key) == (kind == .like) ||
                selected.contains($0.key))
        }
        VStack(alignment: .leading, spacing: Spacing.control) {
            FlowLayout {
                ForEach(matchingTags, id: \.key) { tag in
                    Chip(title: tag.labelZhCn, isSelected: selected.contains(tag.key)) {
                        selected.formSymmetricDifference([tag.key])
                    }
                }
            }
            Text(selected.isEmpty ? "可选原因，帮助调整下一次搭配。" : "已选 \(selected.count) 项原因")
                .font(.footnote)
                .foregroundStyle(Color.tertiaryLabel)
        }
    }
}

struct DesignFeedbackSheet: View {
    let styling: Wire.StylingResponse
    let model: AskModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind: FeedbackKind?
    @State private var selected: Set<String> = []
    @State private var note = ""
    @State private var isLoaded = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    private static let noteLimit = 300
    private var outfitID: String { styling.outfit.outfitId }
    private var cleanedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var noteLength: Int { cleanedNote.unicodeScalars.count }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.row) {
                Text("记录穿着感受")
                    .font(.display(26, relativeTo: .title))
                    .foregroundStyle(Color.label)
                Text("第\(styling.revision)版 · \(styling.outfit.title)")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondaryLabel)
                if isLoaded {
                    form
                } else if errorMessage == nil {
                    ProgressView("正在读取穿着感受…")
                }
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(Color.danger)
                    if !isLoaded {
                        Button("重新读取") { Task { await load() } }
                            .buttonStyle(.glass)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            if isLoaded {
                Button {
                    Task { await save() }
                } label: {
                    Text(isSaving ? "正在保存…" : "保存穿着感受").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(kind == nil || noteLength > Self.noteLimit)
                .padding(.horizontal, Spacing.screen)
                .padding(.vertical, Spacing.tight)
                .background(Color.background)
            }
        }
        .disabled(isSaving)
        .interactiveDismissDisabled(isSaving)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color.background)
        .task { await load() }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            Picker("感受", selection: Binding(get: { kind }, set: { value in
                guard kind != value else { return }
                kind = value
                selected.removeAll()
            })) {
                Text("挺好").tag(FeedbackKind.like)
                Text("不太合适").tag(FeedbackKind.dislike)
            }
            .pickerStyle(.segmented)
            if let kind {
                FeedbackReasons(tags: model.outfitActions.feedbackTags, kind: kind, selected: $selected)
            }
            VStack(alignment: .leading, spacing: Spacing.tight) {
                Text("具体感受（选填）").font(.subheadline.weight(.semibold))
                TextField("在室内偏热，出门走路很舒服", text: $note, axis: .vertical)
                    .lineLimit(3...6)
                    .accessibilityLabel("具体感受")
                    .padding(Spacing.control)
                    .background(Color.elevatedBackground, in: .rect(cornerRadius: Radius.tile))
                    .overlay(RoundedRectangle(cornerRadius: Radius.tile).strokeBorder(Color.separator))
                Text(noteLength > Self.noteLimit ? "最多输入 300 个字符。" : "\(noteLength)/\(Self.noteLimit)")
                    .font(.footnote)
                    .foregroundStyle(noteLength > Self.noteLimit ? Color.danger : Color.tertiaryLabel)
            }
        }
    }

    private func load() async {
        errorMessage = nil
        do {
            let feedback = try await model.outfitActions.loadWearFeedback(outfitID: outfitID)
            try await model.outfitActions.loadFeedbackTags()
            try Task.checkCancellation()
            if let feedback {
                kind = feedback.feedbackType == .like ? .like : .dislike
                selected = Set(feedback.reasonTags ?? [])
                note = feedback.note ?? ""
            }
            isLoaded = true
        } catch is CancellationError {
            return
        } catch {
            errorMessage = userMessage(for: error)
        }
    }

    private func save() async {
        guard let kind, noteLength <= Self.noteLimit, !isSaving else { return }
        let feedback = Wire.WearFeedbackRecord(
            feedbackType: kind == .like ? .like : .dislike,
            reasonTags: selected.sorted(),
            note: cleanedNote.isEmpty ? nil : cleanedNote
        )
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            try await model.outfitActions.saveWearFeedback(outfitID: outfitID, feedback: feedback)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = userMessage(for: error)
        }
    }
}

/// A one-time request that applies to the next recommendation.
struct ContextSheet: View {
    let model: TodayModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingRequest: Bool
    @State private var chip: ContextChip?
    @State private var request = ""
    @State private var errorMessage: String?

    private static let compact = PresentationDetent.height(410)
    @State private var detent = Self.compact

    private var cleaned: String { request.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tooLong: Bool { cleaned.unicodeScalars.count > Endpoints.todayContextTextLimit }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.row) {
                HStack(alignment: .top, spacing: Spacing.tight) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("今天有什么不一样？")
                            .font(.display(26, relativeTo: .title))
                            .foregroundStyle(Color.label)
                            .accessibilityAddTraits(.isHeader)
                        Text("只影响今天这一次，不会记成你的长期偏好。")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondaryLabel)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(Color.elevatedBackground, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                }
                FlowLayout {
                    ForEach(ContextChip.allCases) { option in
                        Chip(title: option.title, isSelected: chip == option && cleaned.isEmpty) {
                            request = ""
                            chip = chip == option ? nil : option
                            editingRequest = false
                            errorMessage = nil
                        }
                    }
                }
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text("也可以自己说")
                        .font(.subheadline.weight(.semibold))
                    TextField("例如：下午有会，想穿得正式一点", text: $request, axis: .vertical)
                        .lineLimit(2...4)
                        .focused($editingRequest)
                        .accessibilityLabel("今天的穿搭要求")
                        .padding(Spacing.control)
                        .background(Color.elevatedBackground, in: RoundedRectangle(cornerRadius: Radius.tile))
                        .overlay(RoundedRectangle(cornerRadius: Radius.tile).strokeBorder(Color.separator))
                        .onChange(of: request) {
                            if !cleaned.isEmpty { chip = nil }
                            errorMessage = nil
                        }
                    if tooLong {
                        Text("最多输入 200 个字符。").font(.footnote).foregroundStyle(Color.danger)
                    } else if let errorMessage {
                        Text(errorMessage).font(.footnote).foregroundStyle(Color.danger)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) {
            Button {
                let choice = cleaned.isEmpty ? chip : nil
                let text = cleaned.isEmpty ? nil : cleaned
                errorMessage = nil
                editingRequest = false
                Task {
                    do {
                        try await model.refresh(chip: choice, text: text)
                        if (choice != nil || text != nil) && model.appliedChip == nil && model.appliedText == nil {
                            errorMessage = "当前服务未启用临时穿搭要求。"
                        } else {
                            dismiss()
                        }
                    } catch {
                        errorMessage = TodayModel.refreshMessage(error)
                    }
                }
            } label: {
                Text(model.isRefreshing ? "正在重新搭…" : (chip == nil && cleaned.isEmpty ? "重新搭一套" : "按这个重新搭"))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(tooLong)
            .padding(.horizontal, Spacing.screen)
            .padding(.vertical, Spacing.tight)
            .background(Color.background)
        }
        .disabled(model.isRefreshing)
        .interactiveDismissDisabled(model.isRefreshing)
        .presentationDetents([Self.compact, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Color.background)
        .onChange(of: editingRequest) { _, focused in
            detent = focused ? .large : Self.compact
        }
        .onAppear {
            chip = model.appliedChip
            request = model.appliedText ?? ""
        }
    }
}
