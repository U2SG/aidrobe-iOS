import AidrobeKit
import SwiftUI

// MARK: - Connection & Integrity Banner

struct DurableConnectionBanner: View {
    let state: DurableConnectionState
    let hasPendingIntent: Bool
    let onRetryPending: () -> Void

    var body: some View {
        switch state {
        case .idle, .live, .backgrounded, .connecting:
            if hasPendingIntent {
                bannerRow(
                    symbol: "arrow.clockwise.circle",
                    tint: Color.warning,
                    text: "上一项操作还没确认，可以安全重试。",
                    actionTitle: "重试",
                    action: onRetryPending
                )
            }
        case .reconnecting:
            bannerRow(
                symbol: "wifi.exclamationmark",
                tint: Color.secondaryLabel,
                text: "连接断开了，正在恢复…"
            )
        case .upgradeRequired:
            bannerRow(
                symbol: "arrow.up.circle",
                tint: Color.danger,
                text: "请更新衣然后继续同步。"
            )
        case let .unavailable(code, _):
            let copy = switch code {
            case "ledger_unavailable", "snapshot_unavailable", "archive_unavailable":
                "暂时无法同步，已有回答和进度仍然保留。"
            default:
                "服务暂不可用，已保留当前内容。"
            }
            bannerRow(symbol: "exclamationmark.triangle", tint: Color.warning, text: copy)
        }
    }

    private func bannerRow(
        symbol: String,
        tint: Color,
        text: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: Spacing.control) {
            Image(systemName: symbol)
                .font(.subheadline)
                .foregroundStyle(tint)
            Text(text)
                .font(.footnote)
                .foregroundStyle(Color.secondaryLabel)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
        .padding(Spacing.control)
        .background(Color.fill, in: .rect(cornerRadius: Radius.tile))
        .accessibilityIdentifier("ask.durable.connectionBanner")
    }
}

// MARK: - Assistant feedback

/// A presentation-only projection of the authoritative Run state. Successful
/// internal tasks (including frontend receipt Runs and child Runs) never
/// become separate messages. Keep failure, cancel, commit and interrupt
/// semantics distinct; the underlying ledger and controls are unchanged.
struct AskAssistantFeedback: Equatable {
    enum Phase: Equatable {
        case idle, working, saving, checking, saved, stopped, failed, partial, confirmation
    }

    let phase: Phase
    let title: String
    let cancelRunID: String?
    let cancelling: Bool
    let commitStatus: DomainCommitStatus?

    init(
        runs: [ProjectedRun],
        requestedRunID: String? = nil,
        awaitingRequestedRun: Bool = false,
        commitStatus: DomainCommitStatus? = nil,
        commitBelongsToPreviousTurn: Bool = false,
        interruptedRunIDs: Set<String> = [],
        cancellingRunIDs: Set<String> = [],
        hasPendingConfirmation: Bool = false
    ) {
        let receiptIDs = Set(runs.flatMap { $0.tools.compactMap(\.receiptRunId) })
        let hasPendingTools = runs.contains { !$0.pendingToolCallIds.isEmpty }
        let roots = runs.filter { $0.parentRunId == nil && !receiptIDs.contains($0.runId) }
        let requested = requestedRunID.flatMap { id in roots.first { $0.runId == id } }
        // Receipt admission publishes RUN_STARTED immediately before the
        // resolving CUSTOM event. Until its identity is known, do not flash a
        // new "thinking" row just because that empty root appeared.
        let active = roots.filter { run in
            !run.isTerminal && (!hasPendingTools || run.runId == requestedRunID
                || !run.activities.isEmpty || !run.subagents.isEmpty)
        }
        let latestTerminal = roots.filter(\.isTerminal).max {
            ($0.endSeqId ?? 0, $0.runId) < ($1.endSeqId ?? 0, $1.runId)
        }
        // On full Snapshot resync older endSeq values may be unavailable. In
        // that case prefer the explicit local user Run, and avoid promoting
        // an arbitrary historical failure over a confirmed current answer.
        let latest = requested ?? latestTerminal
        let working = requested.flatMap { !$0.isTerminal ? $0 : nil } ?? active.first
        let currentCommit = commitBelongsToPreviousTurn ? nil : commitStatus
        let cancel = working?.runId
        let isCancelling = cancel.map { cancellingRunIDs.contains($0) } ?? false
        let phase: Phase
        let title: String
        if hasPendingConfirmation {
            phase = .confirmation; title = "需要你确认后继续"
        } else if isCancelling {
            phase = .working; title = "正在停止…"
        } else if currentCommit == .failed {
            phase = .failed; title = "这次没有保存成功，已有内容仍然保留。"
        } else if currentCommit == .reconciling {
            phase = .checking; title = "正在核对保存结果…"
        } else if currentCommit == .pendingSync {
            phase = .saving; title = "正在保存这次建议…"
        } else if awaitingRequestedRun || working != nil {
            phase = .working
            if working.map({ interruptedRunIDs.contains($0.runId) }) == true {
                title = "正在恢复这次回答…"
            } else {
                title = Self.workingCopy(working?.activities.last?.stage)
            }
        } else if latest?.status == "failed",
                  requested != nil || currentCommit != .confirmed || latest?.endSeqId != nil {
            if currentCommit == .confirmed {
                phase = .partial; title = "建议已保存，部分内容没有完整生成。"
            } else {
                phase = .failed; title = "这次没有完成，可以稍后再问。"
            }
        } else if latest?.status == "cancelled" {
            phase = .stopped; title = "已停止"
        } else if currentCommit == .confirmed {
            phase = .saved; title = "已保存"
        } else {
            phase = .idle; title = ""
        }
        self.phase = phase
        self.title = title
        self.cancelRunID = cancel
        self.cancelling = isCancelling
        self.commitStatus = currentCommit
    }

    static func workingCopy(_ stage: String?) -> String {
        switch stage {
        case "consulting_wardrobe": "正在看看你的衣橱…"
        case "generating_narrative", "narrating": "正在整理建议…"
        case "awaiting_revision": "正在核对最新搭配…"
        case "quality_check": "正在检查效果…"
        default: "正在想怎么帮你…"
        }
    }

    var isWorking: Bool { phase == .working || phase == .saving || phase == .checking }
    var isIssue: Bool { phase == .failed || phase == .partial || phase == .confirmation }
}

struct AskAssistantFeedbackRow: View {
    let feedback: AskAssistantFeedback
    let onCancel: (String) -> Void

    var body: some View {
        if feedback.phase != .idle {
            HStack(alignment: .center, spacing: Spacing.tight) {
                if feedback.isWorking {
                    ProgressView().controlSize(.small)
                } else if feedback.phase == .saved {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.tertiaryLabel)
                } else if feedback.isIssue {
                    Image(systemName: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(Color.warning)
                }
                Text(feedback.title)
                    .font(.footnote)
                    .foregroundStyle(feedback.isIssue ? Color.label : Color.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ask.assistant.feedback")
                Spacer(minLength: 0)
                if let runID = feedback.cancelRunID {
                    Button(feedback.cancelling ? "正在停止…" : "停止") { onCancel(runID) }
                        .font(.footnote)
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.secondaryLabel)
                        .frame(minHeight: 44)
                        .disabled(feedback.cancelling)
                        .accessibilityIdentifier("ask.durable.cancel.\(runID)")
                }
            }
            .accessibilityIdentifier(feedback.commitStatus.map { "ask.durable.domainCommit.\($0.rawValue)" }
                                     ?? "ask.assistant.status")
        }
    }
}

// MARK: - Cross-Device Interrupt Sheet

/// Native sheet rendering pending server interrupts (e.g. `revision_conflict`)
/// using the server's `response_schema`. Automatically dismisses if resolved on another device.
struct DurableInterruptSheet: View {
    let interruptedRun: ProjectedRun
    let controller: DurableAskController
    @Environment(\.dismiss) private var dismiss
    @State private var inspectedByID: [String: InterruptInfo] = [:]
    @State private var selectedDecisions: [String: String] = [:]
    @State private var isSubmitting = false
    @State private var localError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.section) {
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        Text("需要确认").kicker()
                        Text("方案版本有变动")
                            .font(.display(26, relativeTo: .title2))
                            .foregroundStyle(Color.label)
                        Text("在其他设备或刚才的操作中保存了新版本。请选择如何继续。")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondaryLabel)
                    }

                    ForEach(interruptedRun.interrupts) { item in
                        interruptCard(item)
                    }

                    if let localError {
                        Text(localError)
                            .font(.footnote)
                            .foregroundStyle(Color.danger)
                    }

                    VStack(spacing: Spacing.control) {
                        Button {
                            Task { await submit(cancelledOnly: false) }
                        } label: {
                            Group {
                                if isSubmitting {
                                    ProgressView()
                                } else {
                                    Text("确认选择").frame(maxWidth: .infinity)
                                }
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .disabled(isSubmitting || !canSubmitResolved)
                        .accessibilityIdentifier("ask.durable.interrupt.confirm")

                        Button("取消本次操作", role: .destructive) {
                            Task { await submit(cancelledOnly: true) }
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                        .disabled(isSubmitting)
                        .accessibilityIdentifier("ask.durable.interrupt.cancel")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.screen)
            }
            .background(Color.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后处理") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task(id: interruptedRun.runId) {
            await loadInterruptDetails()
        }
        .onChange(of: controller.activeInterruptedRun?.runId) { _, activeID in
            if activeID != interruptedRun.runId {
                dismiss()
            }
        }
    }

    private func interruptCard(_ item: ProjectedInterrupt) -> some View {
        let info = inspectedByID[item.id]
        let expired = isExpired(item, info: info)
        let choices = supportedDecisions(for: item, info: info)

        return VStack(alignment: .leading, spacing: Spacing.control) {
            SectionHeading(title: Self.reasonLabel(item.reason))
            if let message = item.message, !message.isEmpty {
                Text(message)
                    .font(.body)
                    .foregroundStyle(Color.label)
            }
            if expired {
                Text("这条确认已过期，只能取消本次操作。")
                    .font(.footnote)
                    .foregroundStyle(Color.warning)
            } else if !choices.isEmpty {
                FlowLayout {
                    ForEach(choices, id: \.self) { choice in
                        Chip(
                            title: Self.decisionLabel(choice),
                            isSelected: selectedDecisions[item.id] == choice
                        ) {
                            selectedDecisions[item.id] = choice
                        }
                    }
                }
            }
        }
    }

    private var canSubmitResolved: Bool {
        let pending = interruptedRun.interrupts.filter(\.isPending)
        guard !pending.isEmpty else { return false }
        return pending.allSatisfy { item in
            let info = inspectedByID[item.id]
            if isExpired(item, info: info) { return false }
            let choices = supportedDecisions(for: item, info: info)
            if choices.isEmpty { return true }
            return selectedDecisions[item.id] != nil
        }
    }

    private func loadInterruptDetails() async {
        for item in interruptedRun.interrupts {
            if let info = await controller.inspectInterrupt(id: item.id) {
                inspectedByID[item.id] = info
                if info.status != "pending" {
                    dismiss()
                    return
                }
            }
            let choices = supportedDecisions(for: item, info: inspectedByID[item.id])
            if selectedDecisions[item.id] == nil, let first = choices.first {
                selectedDecisions[item.id] = first
            }
        }
    }

    private func submit(cancelledOnly: Bool) async {
        isSubmitting = true
        localError = nil
        defer { isSubmitting = false }

        // Always cover every interrupt ID of this Run in one complete resume bundle.
        let resolutions: [InterruptResolutionInput] = interruptedRun.interrupts.map { item in
            let expired = isExpired(item, info: inspectedByID[item.id])
            if cancelledOnly || expired {
                return InterruptResolutionInput(interruptId: item.id, status: .cancelled, payload: nil)
            }
            let decision = selectedDecisions[item.id] ?? "keep_current"
            return InterruptResolutionInput(
                interruptId: item.id,
                status: .resolved,
                payload: .object(["decision": .string(decision)])
            )
        }

        let ok = await controller.submitInterruptResolutions(forRunID: interruptedRun.runId, resolutions: resolutions)
        if ok {
            dismiss()
        } else {
            localError = controller.actionError ?? "未能提交选择，请重试。"
        }
    }

    private func isExpired(_ item: ProjectedInterrupt, info: InterruptInfo?) -> Bool {
        if let info { return info.isExpired }
        guard let raw = item.expiresAt, let date = JSONCoding.parseDate(raw) else { return false }
        return date <= Date()
    }

    private func supportedDecisions(for item: ProjectedInterrupt, info: InterruptInfo?) -> [String] {
        if let info, !info.supportedDecisions.isEmpty { return info.supportedDecisions }
        return item.responseSchema?["properties"]?["decision"]?["enum"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    static func reasonLabel(_ reason: String) -> String {
        switch reason {
        case "revision_conflict": "版本冲突"
        default: reason
        }
    }

    static func decisionLabel(_ decision: String) -> String {
        switch decision {
        case "keep_current": "保留当前版本"
        case "retry_current": "基于当前版本重试"
        default: decision
        }
    }
}
