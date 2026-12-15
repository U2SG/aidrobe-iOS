import AidrobeKit
import SwiftUI

/// A compact preview of the actual saved daily selection, including gaps.
struct PackingDayPreview: View {
    let list: Wire.PackingListResponse
    @Environment(AppModel.self) private var app

    var body: some View {
        let shared = list.sharesOneOutfit
        let days = shared ? 1 : min(max(list.days ?? 0, 0), 3)
        VStack(alignment: .leading, spacing: Spacing.control) {
            ForEach(0..<days, id: \.self) { index in
                let items = list.items.filter { $0.day == index + 1 }
                HStack(spacing: Spacing.tight) {
                    Text(shared ? "\(list.days ?? 0) 天共穿" : "第 \(index + 1) 天")
                        .font(.subheadline).frame(minWidth: 52, alignment: .leading)
                    if items.isEmpty {
                        Text("还没排出搭配").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(items.prefix(5).enumerated()), id: \.offset) { _, item in
                        GarmentImage(url: app.wardrobe.imageURL(item.itemId))
                            .frame(width: 40, height: 49)
                            .clipShape(.rect(cornerRadius: 6))
                            .accessibilityLabel(app.wardrobe.item(item.itemId)?.displayName ?? "衣物")
                    }
                    if items.count > 5 { Text("+\(items.count - 5)").font(.caption) }
                }
            }
            if list.plan?.missingItems?.contains(where: { $0.category == "shoes" }) == true {
                Label("还缺一双合适的鞋，出发前记得补上。", systemImage: "shoe.2")
                    .font(.footnote).foregroundStyle(Color.secondaryLabel)
            }
        }
    }
}

/// One trip: the garments to bring, grouped by kind and tickable as packed,
/// then how they are worn day by day and what the wardrobe can't cover.
struct PackingListDetailView: View {
    let listID: String
    let model: PackingModel
    @Environment(AppModel.self) private var app

    var body: some View {
        ZStack {
            if let list = model.list(listID) {
                page(list)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.background)
        .navigationBarTitleDisplayMode(.inline)
        .toast(Binding(get: { model.notice }, set: { model.notice = $0 }))
    }

    private func page(_ list: Wire.PackingListResponse) -> some View {
        let pieces = list.pieces
        let packed = pieces.count { $0.isPacked }
        return ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("出行打包").kicker()
                    Text(PackingCopy.title(list))
                        .font(.display(34, weight: .black, relativeTo: .largeTitle))
                        .foregroundStyle(Color.label)
                    Text(PackingCopy.summary(list))
                        .font(.subheadline)
                        .foregroundStyle(Color.secondaryLabel)
                    if let summary = list.plan?.weatherSummary {
                        Text(summary).font(.caption).foregroundStyle(Color.secondaryLabel)
                    }
                    if list.stylingRevisionId != nil {
                        Text("这份清单保留生成时的搭配，不会随对话中的新设计自动更新。")
                            .font(.caption)
                            .foregroundStyle(Color.secondaryLabel)
                    }
                }
                if pieces.isEmpty {
                    Text("衣橱里的衣服还不够排出这趟行程。先放进几件上装、下装和鞋，再排一次。")
                        .font(.body)
                        .foregroundStyle(Color.secondaryLabel)
                } else {
                    bring(pieces, packed: packed, list: list)
                }
                days(list)
                missing(list)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .sensoryFeedback(.success, trigger: packed == pieces.count && !pieces.isEmpty)
    }

    // MARK: What to bring

    private func bring(_ pieces: [PackingPiece], packed: Int, list: Wire.PackingListResponse) -> some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            VStack(alignment: .leading, spacing: Spacing.control) {
                SectionHeading(title: "要带的")
                Text(packed == pieces.count ? "\(pieces.count) 件，都装好了" : "\(pieces.count) 件，已装 \(packed) 件")
                    .font(.body)
                    .foregroundStyle(Color.secondaryLabel)
            }
            // Wardrobe order; anything of an unknown kind goes last.
            ForEach(Garment.categories + ["other"], id: \.self) { kind in
                let group = pieces.filter { self.kind(of: $0.itemID) == kind }
                if !group.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(kind == "other" ? "其他" : Garment.category(kind))
                            .font(.subheadline)
                            .foregroundStyle(Color.tertiaryLabel)
                            .padding(.bottom, Spacing.tight)
                        ForEach(group) { piece in
                            pieceRow(piece, totalDays: list.days)
                            Divider().overlay(Color.separator)
                        }
                    }
                }
            }
        }
    }

    private func kind(of itemID: String) -> String {
        guard let category = app.wardrobe.item(itemID)?.category, Garment.categories.contains(category) else {
            return "other"
        }
        return category
    }

    private func pieceRow(_ piece: PackingPiece, totalDays: Int?) -> some View {
        Button {
            Task { await model.setPacked(!piece.isPacked, itemID: piece.itemID, in: listID) }
        } label: {
            HStack(spacing: Spacing.row) {
                Image(systemName: piece.isPacked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(piece.isPacked ? Color.accent : Color.tertiaryLabel)
                GarmentImage(url: app.wardrobe.imageURL(piece.itemID))
                    .frame(width: 48, height: 60)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.wardrobe.item(piece.itemID)?.displayName ?? "已不在衣橱里的一件")
                        .font(.body)
                        .foregroundStyle(piece.isPacked ? Color.tertiaryLabel : Color.label)
                        .strikethrough(piece.isPacked, color: Color.tertiaryLabel)
                        .lineLimit(1)
                    Text(wornOn(piece.days, totalDays: totalDays))
                        .font(.caption)
                        .foregroundStyle(Color.tertiaryLabel)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 72)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: piece.isPacked)
        .accessibilityAddTraits(piece.isPacked ? .isSelected : [])
        .accessibilityIdentifier("packing.piece.\(piece.itemID.lowercased())")
        .accessibilityValue(piece.isPacked ? "已装包" : "未装包")
    }

    private func wornOn(_ days: [Int], totalDays: Int?) -> String {
        if let totalDays, totalDays > 1, days.count == totalDays { return "每天都穿" }
        return "第 \(days.map(String.init).joined(separator: "、")) 天穿"
    }

    // MARK: Day by day

    @ViewBuilder private func days(_ list: Wire.PackingListResponse) -> some View {
        let byDay = Dictionary(grouping: list.items, by: \.day)
        let count = max(0, min(list.days ?? (byDay.keys.max() ?? 0), 90))
        let schedule = PackingCopy.dayScenes(list.scenes, days: count)
        VStack(alignment: .leading, spacing: Spacing.row) {
            SectionHeading(title: "每天怎么穿")
            ForEach(0..<count, id: \.self) { index in
                let day = index + 1
                let rows = byDay[day] ?? []
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                        Text(PackingCopy.dayTitle(day, departure: list.departureDate))
                            .font(.display(17, relativeTo: .headline))
                            .foregroundStyle(Color.label)
                        Text(PackingCopy.scene(rows.first?.scene ?? schedule[index]))
                            .font(.subheadline)
                            .foregroundStyle(Color.tertiaryLabel)
                    }
                    if rows.isEmpty {
                        Text("当天尚未安排衣物")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondaryLabel)
                    } else {
                        ScrollView(.horizontal) {
                            HStack(spacing: Spacing.tight) {
                                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                    GarmentImage(url: app.wardrobe.imageURL(row.itemId))
                                        .frame(width: 64, height: 80)
                                        .background(Color.elevatedBackground, in: .rect(cornerRadius: Radius.tile))
                                        .overlay(RoundedRectangle(cornerRadius: Radius.tile).strokeBorder(Color.separator))
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                        let reasons = PackingCopy.dayReasons(list, day: day)
                        if !reasons.isEmpty {
                            Text(reasons.joined(separator: "；"))
                                .font(.caption)
                                .foregroundStyle(Color.secondaryLabel)
                                .accessibilityIdentifier("packing.day.\(day).reasons")
                        }
                    }
                }
            }
        }
    }

    // MARK: Gaps

    /// The backend returns localized gap and condition descriptions. A
    /// weather-related check is not proof of a missing item or a reason to buy.
    @ViewBuilder private func missing(_ list: Wire.PackingListResponse) -> some View {
        let reasons = (list.plan?.missingItems ?? []).map(\.reason).reduce(into: [String]()) { unique, reason in
            if !unique.contains(reason) { unique.append(reason) }
        }
        if !reasons.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.control) {
                SectionHeading(title: "还需确认")
                ForEach(reasons, id: \.self) { reason in
                    Text(reason)
                        .font(.subheadline)
                        .foregroundStyle(Color.secondaryLabel)
                }
            }
        }
    }
}
