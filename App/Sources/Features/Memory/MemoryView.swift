import AidrobeKit
import SwiftUI

/// What the app has learned about the user, with the evidence and controls to correct it.
struct MemoryView: View {
    @Environment(AppModel.self) private var app
    @State private var items: [Wire.MemoryItemResponse]?
    @State private var failure: String?
    @State private var confirmsClear = false
    @State private var notice: String?
    @State private var workingIDs: Set<String> = []
    @State private var mutationRevision = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.section) {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text("记住的偏好")
                        .font(.display(34, weight: .black, relativeTo: .largeTitle))
                        .foregroundStyle(Color.label)
                    Text("衣然会根据你明确说过的话和反复出现的反馈调整搭配。每条记忆都可以查看依据、纠正或删除。")
                        .font(.body)
                        .foregroundStyle(Color.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let items {
                    if items.isEmpty {
                        empty
                    } else {
                        section("会避开", items.filter { MemoryCopy.polarityGroup(for: $0) == .negative })
                        section("会多选", items.filter { MemoryCopy.polarityGroup(for: $0) == .positive })
                        section("暂不偏向", items.filter { MemoryCopy.polarityGroup(for: $0) == .neutral })
                        Button("全部忘掉", role: .destructive) { confirmsClear = true }
                            .frame(minHeight: 44)
                    }
                } else if let failure {
                    VStack(alignment: .leading, spacing: Spacing.control) {
                        Text(failure).foregroundStyle(Color.secondaryLabel)
                        Button("再试一次") { Task { await load() } }
                            .buttonStyle(.glass)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, Spacing.section)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.screen)
        }
        .background(Color.background)
        .navigationBarTitleDisplayMode(.inline)
        .toast($notice)
        .refreshable { await load() }
        .task { await load() }
        .confirmationDialog("全部忘掉？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("全部忘掉", role: .destructive) {
                perform("已清除记忆，之后会重新学习") {
                    _ = try await app.api.send(Endpoints.forgetAllMemory())
                    mutationRevision += 1
                    items = []
                }
            }
        } message: {
            Text("学到的偏好会全部清除，搭配会重新学习。衣物和穿着记录不受影响。")
        }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            SectionHeading(title: "还没有记住的偏好")
            Text("当你明确告诉衣然某种偏好，或同类反馈反复出现时，记忆会显示在这里。")
                .font(.body)
                .foregroundStyle(Color.secondaryLabel)
            Text("一次偶然的换装或未点击，不会被直接当成长期偏好。")
                .font(.body)
                .foregroundStyle(Color.secondaryLabel)
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ entries: [Wire.MemoryItemResponse]) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeading(title: title)
                    .padding(.bottom, 4)
                ForEach(entries, id: \.id) { entry in
                    memoryRow(entry)
                    Divider().overlay(Color.separator)
                }
            }
        }
    }

    private func memoryRow(_ entry: Wire.MemoryItemResponse) -> some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            HStack(alignment: .top, spacing: Spacing.row) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(MemoryCopy.sentence(for: entry))
                        .font(.body)
                        .foregroundStyle(Color.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(MemoryCopy.scope(for: entry))
                        .font(.caption)
                        .foregroundStyle(Color.secondaryLabel)
                }
                Spacer(minLength: Spacing.tight)
                Menu {
                    Button("这条不准", systemImage: "xmark.circle") {
                        perform("已纠正，这条依据不再生效", id: entry.id) {
                            _ = try await app.api.send(Endpoints.markMemoryWrong(entry.id))
                            mutationRevision += 1
                            items?.removeAll { $0.id == entry.id }
                        }
                    }
                    Button("删除", systemImage: "trash", role: .destructive) {
                        perform("已删除", id: entry.id) {
                            _ = try await app.api.send(Endpoints.forgetMemory(entry.id))
                            mutationRevision += 1
                            items?.removeAll { $0.id == entry.id }
                        }
                    }
                } label: {
                    Group {
                        if workingIDs.contains(entry.id) {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "ellipsis")
                                .foregroundStyle(Color.tertiaryLabel)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
                }
                .disabled(workingIDs.contains(entry.id))
                .accessibilityLabel("处理这条偏好")
            }

            HStack(alignment: .top, spacing: Spacing.row) {
                metadata("置信度", MemoryCopy.confidence(for: entry))
                metadata("证据", MemoryCopy.evidence(for: entry))
            }
            .padding(.top, 2)

            HStack(alignment: .firstTextBaseline, spacing: Spacing.tight) {
                Text(MemoryCopy.provenance(for: entry))
                    .font(.caption)
                    .foregroundStyle(Color.secondaryLabel)
                Spacer(minLength: Spacing.tight)
                Text(MemoryCopy.observation(for: entry))
                    .font(.caption)
                    .foregroundStyle(Color.tertiaryLabel)
                    .multilineTextAlignment(.trailing)
            }

            Text(MemoryCopy.validity(for: entry))
                .font(.caption)
                .foregroundStyle(Color.tertiaryLabel)
        }
        .padding(.vertical, Spacing.row)
    }

    private func metadata(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(Color.tertiaryLabel)
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.label)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func load() async {
        let revision = mutationRevision
        do {
            let response = try await app.api.send(Endpoints.memory())
            // A read started before a successful correction/deletion must not
            // resurrect the row from its stale response.
            guard revision == mutationRevision else { return }
            items = response.preferences
            failure = nil
        } catch {
            guard revision == mutationRevision else { return }
            if items == nil { failure = userMessage(for: error) }
            else { notice = userMessage(for: error) }
        }
    }

    private func perform(
        _ success: String,
        id: String? = nil,
        _ action: @escaping () async throws -> Void
    ) {
        Task {
            if let id {
                guard !workingIDs.contains(id) else { return }
                workingIDs.insert(id)
            }
            defer {
                if let id { workingIDs.remove(id) }
            }
            do {
                try await action()
                notice = success
            } catch {
                notice = userMessage(for: error)
            }
        }
    }
}

enum MemoryPolarityGroup: Equatable {
    case positive
    case negative
    case neutral
}

enum MemoryCopy {
    static func polarityGroup(for item: Wire.MemoryItemResponse) -> MemoryPolarityGroup {
        switch item.polarity {
        case "positive", "like": .positive
        case "negative", "dislike": .negative
        default: .neutral
        }
    }

    static func sentence(for item: Wire.MemoryItemResponse) -> String {
        item.displayText
    }

    static func scope(for item: Wire.MemoryItemResponse) -> String {
        item.scopeText.flatMap { $0.isEmpty ? nil : $0 } ?? "所有场合"
    }

    static func confidence(for item: Wire.MemoryItemResponse) -> String {
        let level = switch item.confidence {
        case "high": "较强"
        case "medium": "中等"
        default: "初步"
        }
        guard let score = item.confidenceScore, score.isFinite else { return level }
        let percentage = Int((min(1, max(0, score)) * 100).rounded())
        return "\(level) · \(percentage)%"
    }

    static func evidence(for item: Wire.MemoryItemResponse) -> String {
        guard let count = item.evidenceCount else { return "历史依据暂不可用" }
        return item.source == "explicit" ? "\(count) 次明确表达" : "\(count) 次观察"
    }

    static func provenance(for item: Wire.MemoryItemResponse) -> String {
        switch item.source {
        case "explicit": "你明确告诉过衣然"
        case "feedback": "来自你的反馈"
        default: "从穿着习惯推断"
        }
    }

    static func observation(for item: Wire.MemoryItemResponse) -> String {
        if let date = item.lastObservedAt {
            return "最近观察 " + date.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN")))
        }
        let created = String(item.createdAt.prefix(10))
        return Garment.day(created).map { "记录于 \($0)" } ?? "观察时间暂不可用"
    }

    static func validity(for item: Wire.MemoryItemResponse) -> String {
        if let expiry = item.expiresAt {
            return "自动过期 " + expiry.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN")))
        }
        return item.source == "explicit" ? "长期保留 · 可随时删除" : "自动过期时间暂未记录"
    }
}
