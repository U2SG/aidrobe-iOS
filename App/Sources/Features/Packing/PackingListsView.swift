import AidrobeKit
import SwiftUI

/// Trips: what to bring from your own wardrobe, and what is already in the bag.
struct PackingListsView: View {
    @Environment(AppModel.self) private var app
    @State private var model: PackingModel?
    @State private var isCreating = false
    @State private var opened: String?

    var body: some View {
        // ZStack, not Group: the task that creates the model must attach to something.
        ZStack {
            if let model {
                switch model.phase {
                case .loading:
                    ProgressView()
                case .unavailable:
                    ContentUnavailableView(
                        "暂时用不了", systemImage: "suitcase", description: Text("出行打包现在没有开放，晚些时候再来。")
                    )
                case let .failed(message):
                    ContentUnavailableView {
                        Label("没能打开打包清单", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("再试一次") { Task { await model.load() } }
                            .buttonStyle(.glass)
                    }
                case .loaded:
                    page(model)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.background)
        .navigationTitle("出行打包")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model?.phase == .loaded {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("新的行程", systemImage: "plus") { isCreating = true }
                }
            }
        }
        .navigationDestination(item: $opened) { id in
            if let model { PackingListDetailView(listID: id, model: model) }
        }
        .sheet(isPresented: $isCreating) {
            if let model {
                NewTripSheet(model: model) { opened = $0 }
            }
        }
        .toast(Binding(get: { model?.notice }, set: { model?.notice = $0 }))
        .task {
            if model == nil { model = PackingModel(api: app.api) }
            async let wardrobe: Void = app.wardrobe.items.isEmpty ? app.wardrobe.load() : ()
            await model?.load()
            await wardrobe
        }
    }

    private func page(_ model: PackingModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                VStack(alignment: .leading, spacing: Spacing.control) {
                    Text("出行").kicker()
                    Text("出门几天，带什么")
                        .font(.display(30, weight: .black, relativeTo: .largeTitle))
                        .foregroundStyle(Color.label)
                    Text("说一下去哪、去几天，从你的衣橱里排出每天的搭配，尽量一件多穿、少带几件。")
                        .font(.body)
                        .foregroundStyle(Color.secondaryLabel)
                }
                if model.lists.isEmpty {
                    Button {
                        isCreating = true
                    } label: {
                        Text("排一趟行程").fontWeight(.semibold).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        SectionHeading(title: "行程")
                            .padding(.bottom, 4)
                        ForEach(model.lists, id: \.packingListId) { list in
                            Button {
                                opened = list.packingListId
                            } label: {
                                TripRow(list: list)
                            }
                            .buttonStyle(.plain)
                            Divider().overlay(Color.separator)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .refreshable { await model.load() }
    }
}

struct TripRow: View {
    let list: Wire.PackingListResponse

    var body: some View {
        let pieces = list.pieces
        let packed = pieces.count { $0.isPacked }
        HStack(alignment: .firstTextBaseline, spacing: Spacing.row) {
            VStack(alignment: .leading, spacing: 4) {
                Text(PackingCopy.title(list))
                    .font(.display(20, relativeTo: .title3))
                    .foregroundStyle(Color.label)
                Text(PackingCopy.summary(list))
                    .font(.subheadline)
                    .foregroundStyle(Color.secondaryLabel)
            }
            Spacer(minLength: Spacing.tight)
            if !pieces.isEmpty {
                Text(packed == pieces.count ? "装好了" : "\(packed) / \(pieces.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(packed == pieces.count ? Color.success : Color.tertiaryLabel)
            }
        }
        .padding(.vertical, Spacing.control)
        .frame(minHeight: 64)
        .contentShape(.rect)
    }
}

/// Where, how long, and what for. The backend builds the list on create.
struct NewTripSheet: View {
    let model: PackingModel
    let source: PackingDesignSource?
    let onCreated: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var destination = ""
    @State private var days: Int
    @State private var hasDate = false
    @State private var departure = Date.now
    @State private var dayScenes: [String]
    @State private var singleOutfit: Bool
    @State private var weather = ""
    @State private var lastRequest: Wire.CreatePackingListRequest?
    @State private var requestID = UUID().uuidString

    init(
        model: PackingModel, source: PackingDesignSource? = nil,
        intent: Wire.AskTripIntent? = nil, onCreated: @escaping (String) -> Void
    ) {
        self.model = model
        self.source = source
        self.onCreated = onCreated
        let initialDays = intent?.durationDays.map { min(90, max(1, $0)) } ?? 3
        let date = PackingCopy.departure(intent?.departureDate)
        _destination = State(initialValue: intent?.destination ?? "")
        _hasDate = State(initialValue: date != nil)
        _departure = State(initialValue: date ?? .now)
        let scene = PackingCopy.scenes.first { $0.key == intent?.scene }?.key ?? "casual"
        _days = State(initialValue: initialDays)
        _singleOutfit = State(initialValue: intent?.singleOutfit == true && (source?.revision ?? 0) == 0)
        _dayScenes = State(initialValue: Array(repeating: scene, count: initialDays))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("去哪里（可以不填）", text: $destination)
                    Stepper("去 \(days) 天", value: $days, in: 1...90)
                    Toggle("定了出发日期", isOn: $hasDate.animation())
                    if hasDate {
                        DatePicker("出发", selection: $departure, in: Calendar.current.startOfDay(for: .now)..., displayedComponents: .date)
                    }
                }
                Section {
                    if days > 1 && (source?.revision ?? 0) == 0 {
                        Toggle("全程穿同一套", isOn: $singleOutfit)
                    }
                    ForEach(0..<(singleOutfit ? 1 : dayScenes.count), id: \.self) { index in
                        Picker(
                            singleOutfit ? "全程场合" : PackingCopy.dayTitle(
                                index + 1, departure: hasDate ? PackingModel.calendarDay(departure) : nil
                            ),
                            selection: $dayScenes[index]
                        ) {
                            ForEach(PackingCopy.scenes, id: \.key) { scene in
                                Text(scene.title).tag(scene.key)
                            }
                        }
                        .accessibilityIdentifier("packing.dayScene.\(index + 1)")
                    }
                } header: {
                    Text(singleOutfit ? "出行场合" : "每天的场合")
                } footer: {
                    Text(singleOutfit ? "只选一套衣物，清单里每件只计一次。" : "按日期安排场合，已保存的搭配会保留在对应日期。")
                }
                Section("预计天气") {
                    TextField("比如：4度、无雨（可以不填）", text: $weather)
                    Text("优先参考可用的目的地预报；没有预报的日期使用这里填写的条件。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.groupedBackground)
            .navigationTitle("新的行程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) { dismiss() }
                        .disabled(model.isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isCreating {
                        ProgressView()
                    } else {
                        Button("排出来", action: submit)
                            .accessibilityIdentifier("packing.submit")
                            .disabled(dayScenes.count != days)
                    }
                }
            }
            .toast(Binding(get: { model.notice }, set: { model.notice = $0 }))
            .onChange(of: days) { _, count in
                if count == 1 { singleOutfit = false }
                dayScenes = PackingCopy.resizedSchedule(dayScenes, days: count)
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(model.isCreating)
    }

    private func submit() {
        let place = destination.trimmingCharacters(in: .whitespaces)
        let hint = weather.trimmingCharacters(in: .whitespaces)
        var request = Wire.CreatePackingListRequest(
            destination: place.isEmpty ? nil : place,
            days: days,
            scenes: singleOutfit ? Array(dayScenes.prefix(1)) : dayScenes,
            weatherHint: hint.isEmpty ? nil : hint,
            departureDate: hasDate ? PackingModel.calendarDay(departure) : nil
        )
        if singleOutfit { request.singleOutfit = true }
        if let source {
            request.conversationId = source.conversationID
            request.expectedRevision = source.revision
            if request != lastRequest {
                lastRequest = request
                requestID = UUID().uuidString
            }
            request.requestId = requestID
        }
        Task { [request] in
            if let id = await model.create(request) {
                onCreated(id)
                dismiss()
            }
        }
    }
}
