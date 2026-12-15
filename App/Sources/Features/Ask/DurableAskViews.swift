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

// MARK: - Public progress semantics

/// Stage keys are a finite workflow vocabulary, not timestamps. The server
/// records one identity per visited phase; snapshots may sort dictionary keys.
enum AskPublicProgress {
    static let orderedKeys = [
        "preparing", "consulting_wardrobe", "quality_check",
        "generating_narrative", "awaiting_revision"
    ]

    static func title(_ stage: String) -> String? {
        switch stage {
        case "preparing": "准备本次请求"
        case "consulting_wardrobe": "查看衣橱"
        case "quality_check": "检查效果"
        case "generating_narrative", "narrating": "整理建议"
        case "awaiting_revision": "核对搭配版本"
        default: nil
        }
    }

    static func recordedStages(_ run: ProjectedRun) -> [String] {
        let canonical = Set(run.activities.compactMap { activity -> String? in
            guard activity.activityType == "agent.progress", let stage = activity.stage,
                  activity.messageId == "\(run.runId)/activity/\(stage)" else { return nil }
            return stage == "narrating" ? "generating_narrative" : stage
        })
        return orderedKeys.filter { canonical.contains($0) }
    }

    static func currentStage(_ run: ProjectedRun?) -> String? {
        guard let run else { return nil }
        if let latest = recordedStages(run).last { return latest }
        let legacy = run.activities.filter { $0.activityType == "agent.progress" }
        guard legacy.count == 1, let stage = legacy[0].stage, title(stage) != nil else { return nil }
        return stage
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
                title = Self.workingCopy(AskPublicProgress.currentStage(working))
            }
        } else if latest?.status == "failed",
                  requested != nil || currentCommit != .confirmed || latest?.endSeqId != nil {
            if currentCommit == .confirmed {
                phase = .partial; title = "建议已保存，部分内容没有完整生成。"
            } else {
                phase = .failed
                switch latest?.errorCode {
                case "material_vision_unusable": title = "没有识别到清晰的服饰细节，请换一张参考图。"
                case "material_vision_unavailable": title = "图片暂时无法分析，未根据图片生成建议。"
                case "material_scope_conflict", "material_scope_unavailable":
                    title = "本对话参考资料已更改或失效，请重新确认。"
                case "design_setup_rejected":
                    title = "这次未能确认设计范围，原搭配已保留。请说明要调整和保留的衣物。"
                case "design_date_expired":
                    title = "原请求的日期已经过去。请重新指定穿搭日期。"
                default: title = "这次没有完成，可以稍后再问。"
                }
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
                Text(feedback.phase == .saved ? "对话已保存" : feedback.title)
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

// MARK: - Public execution details

/// A paired comparison is not a reconstructed model rationale. The committed
/// event identifies the actual selected outfit; otherwise both are candidates.
struct AskCandidateComparison: Equatable {
    struct Change: Identifiable, Equatable {
        let id: String
        let title: String
        let first: String
        let second: String
    }

    struct Dimension: Identifiable, Equatable {
        let id: String
        let title: String
        let detail: String
    }

    let isCommitted: Bool
    let changes: [Change]
    let dimensions: [Dimension]

    var firstLabel: String { isCommitted ? "已选方案" : "候选 A" }
    var secondLabel: String { isCommitted ? "备选方案" : "候选 B" }
    var summary: String { isCommitted ? "已选方案与备选取舍" : "已比较候选方案" }

    static func recorded(in run: ProjectedRun) -> Self? {
        for stage in ["selected_comparison", "candidate_comparison"] {
            let matching = run.activities.filter {
                $0.activityType == "aidrobe.ask_evidence"
                    && $0.messageId == "\(run.runId)/activity/\(stage)"
            }
            if matching.count == 1, let content = matching.first?.content,
               let comparison = Self(stage: stage, content: content) {
                return comparison
            }
        }
        return nil
    }

    private init?(stage: String, content: JSONValue) {
        guard let object = content.objectValue,
              Set(object.keys) == ["stage", "changes", "dimensions"],
              content["stage"]?.stringValue == stage,
              let changes = content["changes"]?.arrayValue, (1...5).contains(changes.count),
              let dimensions = content["dimensions"]?.arrayValue, dimensions.count <= 6 else { return nil }
        let committed = stage == "selected_comparison"
        let slots = ["top": "上衣", "bottom": "下装", "outerwear": "外套", "dress": "连衣裙", "shoes": "鞋子"]
        let colors = [
            "black": "黑色", "white": "白色", "gray": "灰色", "grey": "灰色", "navy": "藏蓝色",
            "beige": "米色", "red": "红色", "green": "绿色", "orange": "橙色", "purple": "紫色",
            "yellow": "黄色", "blue": "蓝色", "brown": "棕色", "pink": "粉色", "khaki": "卡其色",
            "olive": "橄榄绿", "cream": "奶油色", "burgundy": "酒红色", "silver": "银色", "gold": "金色",
            "unknown": "颜色未记录", "absent": "未选该类单品"
        ]
        let fits = [
            "regular": "常规", "fitted": "合体", "relaxed": "宽松", "oversized": "廓形",
            "cropped": "短款", "longline": "长款", "wide_leg": "阔腿", "straight": "直筒",
            "slim": "修身", "unknown": "版型未记录", "absent": "未选该类单品"
        ]
        func piece(_ color: String, _ fit: String) -> String? {
            guard let colorText = colors[color], let fitText = fits[fit],
                  (color == "absent") == (fit == "absent") else { return nil }
            if color == "absent" { return colorText }
            return fit == "unknown" ? colorText : colorText + " · " + fitText
        }
        var parsedChanges: [Change] = []
        var seenSlots = Set<String>()
        for change in changes {
            guard let data = change.objectValue,
                  Set(data.keys) == ["slot", "first_color", "second_color", "first_fit", "second_fit"],
                  let slot = change["slot"]?.stringValue, let title = slots[slot],
                  seenSlots.insert(slot).inserted,
                  let leftColor = change["first_color"]?.stringValue,
                  let rightColor = change["second_color"]?.stringValue,
                  let leftFit = change["first_fit"]?.stringValue,
                  let rightFit = change["second_fit"]?.stringValue,
                  leftColor != "absent" || rightColor != "absent",
                  let left = piece(leftColor, leftFit),
                  let right = piece(rightColor, rightFit) else { return nil }
            parsedChanges.append(Change(id: slot, title: title, first: left, second: right))
        }

        // Direction denotes a measured attribute difference, not an overall winner.
        let descriptions: [String: (String, String, String)] = [
            "color_rule": ("配色", "更符合基础配色规则", "基础配色规则结果一致"),
            "target_style": ("目标风格", "更贴近记录中的目标风格标签", "目标风格标签匹配程度一致"),
            "avoid_preferences": ("避开偏好", "较少触及已记录的避开偏好", "已知避开偏好匹配次数一致"),
            "preferred_attributes": ("偏好线索", "匹配更多已记录的正向偏好", "正向偏好匹配次数一致"),
            "fit_confirmation": ("合身反馈", "已确认合身或宽松可接受的单品比例更高", "已确认合身的单品比例一致"),
            "formality": ("正式程度", "正式程度更高，不等于更适合场合", "记录的平均正式程度一致")
        ]
        var parsedDimensions: [Dimension] = []
        var seenAxes = Set<String>()
        for dimension in dimensions {
            guard let data = dimension.objectValue, Set(data.keys) == ["axis", "direction"],
                  let axis = dimension["axis"]?.stringValue, let description = descriptions[axis],
                  seenAxes.insert(axis).inserted,
                  let direction = dimension["direction"]?.stringValue else { return nil }
            let detail: String
            switch direction {
            case "first": detail = (committed ? "已选方案" : "候选 A") + description.1
            case "second": detail = (committed ? "备选方案" : "候选 B") + description.1
            case "equal": detail = "两套方案" + description.2
            default: return nil
            }
            parsedDimensions.append(Dimension(id: axis, title: description.0, detail: detail))
        }
        self.isCommitted = committed
        self.changes = parsedChanges
        self.dimensions = parsedDimensions
    }
}

/// Only attributable, recorded workflow phases and a categorical, committed
/// Designer scope. Old servers may provide one overwritten progress snapshot;
/// never reconstruct missing phases, raw reasoning, tool args or provider text.
struct AskExecutionDetails: Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let status: String
    }

    let runID: String
    let rows: [Row]
    let isActive: Bool
    let initiallyExpanded: Bool
    let summary: String?
    let comparison: AskCandidateComparison?

    init?(runs: [ProjectedRun], requestedRunID: String?, awaitingRequestedRun: Bool = false,
          isLiveSubmission: Bool = false) {
        let receiptIDs = Set(runs.flatMap { $0.tools.compactMap(\.receiptRunId) })
        let roots = runs.filter {
            $0.parentRunId == nil && !receiptIDs.contains($0.runId)
        }

        // A public aidrobe.ask subagent is evidence of an Ask execution.
        // An empty root or a receipt's terminal activity is not.
        let asks = roots.filter { $0.subagents.contains { $0.name == "aidrobe.ask" } }
        let selected: ProjectedRun
        if let requestedRunID {
            guard let requested = asks.first(where: { $0.runId == requestedRunID }) else { return nil }
            if requested.status == "interrupted", !requested.interrupts.contains(where: \.isPending) {
                // A confirmed interrupt is no longer waiting for the user.
                // Follow only an explicitly linked, identifiable Ask resume;
                // do not infer a relationship from timing or a receipt Run.
                let resumeIDs = Set(requested.interrupts.compactMap(\.resumeRunId))
                guard resumeIDs.count == 1, let resumeID = resumeIDs.first,
                      let resumed = asks.first(where: { $0.runId == resumeID }) else { return nil }
                selected = resumed
            } else {
                selected = requested
            }
        } else {
            guard !awaitingRequestedRun else { return nil }
            let active = roots.filter { !$0.isTerminal }
            if !active.isEmpty {
                // In particular, do not promote an older answer while a
                // RUN_STARTED for an unidentified new/receipt Run is open.
                guard active.count == 1, let current = active.first,
                      asks.contains(where: { $0.runId == current.runId }) else { return nil }
                selected = current
            } else if roots.count == 1, let only = asks.first {
                selected = only
            } else {
                // A full server snapshot may omit terminal sequence numbers.
                // UUID order is not chronology. Abstain if ordering is missing
                // or ambiguous, including a newer unidentified terminal root.
                guard roots.allSatisfy({ $0.endSeqId != nil }),
                      let maximum = roots.compactMap(\.endSeqId).max(),
                      roots.filter({ $0.endSeqId == maximum }).count == 1,
                      let latest = asks.first(where: { $0.endSeqId == maximum }) else { return nil }
                selected = latest
            }
        }

        guard selected.status != "interrupted" || selected.interrupts.contains(where: \.isPending) else {
            return nil
        }

        var rows: [Row] = []
        if let status = Self.runStatus(selected.status) {
            rows.append(Row(id: "run", title: "本次请求", status: status))
        }
        let stages = AskPublicProgress.recordedStages(selected)
        for (index, stage) in stages.enumerated() {
            guard let title = AskPublicProgress.title(stage) else { continue }
            let status: String
            if index < stages.count - 1 {
                status = "已进行"
            } else {
                switch selected.status {
                case "completed": status = "已结束"
                case "interrupted": status = "等待确认"
                case "cancelled": status = "已停止"
                case "failed": status = "未确认完成"
                default: status = "进行中"
                }
            }
            rows.append(Row(id: "stage|\(stage)", title: title, status: status))
        }
        // Compatibility with an older ledger that replaces one progress row.
        if stages.isEmpty, !selected.isTerminal,
           let stage = AskPublicProgress.currentStage(selected),
           let title = AskPublicProgress.title(stage) {
            rows.append(Row(id: "stage", title: "当前阶段", status: title))
        }
        let scope = Self.publicScope(selected)
        let facts = Self.publicEvidence(selected)
        rows.append(contentsOf: facts.filter { $0.id == "fact|context_prepared" })
        rows.append(contentsOf: scope)
        rows.append(contentsOf: facts.filter { $0.id != "fact|context_prepared" })
        let decisions = selected.subagents.filter { $0.name == "aidrobe.ask" }
        if decisions.count == 1, let status = Self.decisionStatus(decisions[0].status, runStatus: selected.status) {
            // A finished subagent confirms execution only. It may have asked
            // a question, packed for a trip, or ended without a verified outfit.
            rows.append(Row(id: "decision", title: "回答处理", status: status))
        }
        for tool in selected.tools where tool.toolCallName == "ui.focus_garment_slot" {
            if let status = Self.focusStatus(tool.status, runStatus: selected.status) {
                rows.append(Row(id: "focus|\(tool.id)", title: "定位推荐衣物", status: status))
            }
        }
        guard !rows.isEmpty else { return nil }
        runID = selected.runId
        self.rows = rows
        isActive = !selected.isTerminal
        // Replay can briefly project a running state. Only the current submission
        // should open automatically; history must respect the user's disclosure choice.
        initiallyExpanded = isLiveSubmission && !selected.isTerminal
        comparison = AskCandidateComparison.recorded(in: selected)
        summary = comparison?.summary ?? scope.first?.status ?? facts.last?.title
            ?? AskPublicProgress.currentStage(selected).flatMap(AskPublicProgress.title)
    }

    private static func publicScope(_ run: ProjectedRun) -> [Row] {
        let committed = run.activities.filter {
            $0.activityType == "aidrobe.ask_plan" && $0.messageId == "\(run.runId)/activity/design_scope"
        }
        let planned = run.activities.filter {
            $0.activityType == "aidrobe.ask_plan" && $0.messageId == "\(run.runId)/activity/design_scope_planned"
        }
        let isCommitted = !committed.isEmpty
        let matching = isCommitted ? committed : planned
        guard matching.count == 1, let content = matching.first?.content,
              content["stage"]?.stringValue == (isCommitted ? "scope_committed" : "scope_planned"),
              let mode = content["mode"]?.stringValue else { return [] }
        let modeTitle: String
        switch mode {
        case "local_adjustment": modeTitle = "局部调整"
        case "additive_refinement": modeTitle = "补充搭配"
        case "full_redesign": modeTitle = "整套重新搭配"
        default: return []
        }
        let titles = ["top": "上衣", "bottom": "下装", "outerwear": "外套", "dress": "连衣裙", "shoes": "鞋子"]
        func slots(_ key: String) -> [String]? {
            guard let values = content[key]?.arrayValue, values.count <= titles.count else { return nil }
            let keys = values.compactMap(\.stringValue)
            guard keys.count == values.count, Set(keys).count == keys.count,
                  keys.allSatisfy({ titles[$0] != nil }) else { return nil }
            return keys.compactMap { titles[$0] }
        }
        guard let targets = slots("target_slots"), let preserved = slots("preserved_slots"),
              let locked = slots("locked_slots") else { return [] }
        var rows = [Row(id: "scope", title: isCommitted ? "搭配思路" : "搭配计划", status: modeTitle)]
        if !targets.isEmpty {
            rows.append(Row(id: "targets", title: "可调整范围", status: targets.joined(separator: "、")))
        }
        if !preserved.isEmpty {
            rows.append(Row(
                id: "preserved", title: isCommitted ? "保留原有单品" : "计划保留单品",
                status: preserved.joined(separator: "、")
            ))
        }
        if !locked.isEmpty {
            rows.append(Row(id: "locked", title: "锁定单品", status: locked.joined(separator: "、")))
        }
        return rows
    }

    /// Snapshot dictionaries have no chronology. Show a semantic collection
    /// of the latest recorded fact of each kind, never a made-up thought log.
    private static func publicEvidence(_ run: ProjectedRun) -> [Row] {
        let filters = [
            "category": "类别", "color": "颜色", "season": "季节", "formality": "正式程度",
            "fit": "合身状态", "name": "单品名称", "style": "风格", "preference": "已有偏好"
        ]
        let checks = [
            "wearable": "当前可穿", "completeness": "搭配完整", "season": "季节合适",
            "scope": "符合调整要求", "occasion": "场合检查", "weather": "已参考天气"
        ]
        let reasons = [
            "scope": "不符合本次调整要求", "unavailable_item": "有单品当前不可穿",
            "missing_piece": "缺少必要单品", "conflicting_slots": "单品类别冲突",
            "season": "单品不适合这个季节", "weather": "天气条件需要增加外套",
            "occasion": "正式程度不符合场合"
        ]
        func labels(_ value: JSONValue?, _ vocabulary: [String: String]) -> [String]? {
            guard let values = value?.arrayValue, values.count <= vocabulary.count else { return nil }
            let codes = values.compactMap(\.stringValue)
            guard codes.count == values.count, Set(codes).count == codes.count,
                  codes.allSatisfy({ vocabulary[$0] != nil }) else { return nil }
            return codes.compactMap { vocabulary[$0] }
        }
        let categories = ["top": "上衣", "bottom": "下装", "outerwear": "外套", "dress": "连衣裙", "shoes": "鞋子"]
        let categoryOrder = ["top", "bottom", "outerwear", "dress", "shoes"]
        let stages: [(String, String?)] = [
            ("image_observed", nil), ("reference_comparison", nil),
            ("materials_prepared", nil), ("context_prepared", nil), ("candidate_shortlist", nil), ("wardrobe_search", nil)
        ]
            + categoryOrder.map { ("wardrobe_search", Optional($0)) }
            + ["weather_read", "candidate_rejected", "candidate_validated", "reply_checked", "outfit_limits"].map { ($0, nil) }
        return stages.compactMap { stage, category in
            let key = stage + (category.map { "/" + $0 } ?? "")
            let matching = run.activities.filter {
                $0.activityType == "aidrobe.ask_evidence" && $0.messageId == "\(run.runId)/activity/\(key)"
            }
            guard matching.count == 1, let content = matching.first?.content,
                  content["stage"]?.stringValue == stage,
                  content["category"]?.stringValue == category else { return nil }
            let id = "fact|\(key)"
            switch stage {
            case "image_observed":
                guard let usable = content["usable"]?.boolValue,
                      let count = content["garment_count"]?.intValue, (0...8).contains(count),
                      let slots = labels(content["categories"], categories.merging(
                          ["accessory": "配饰", "other": "其他服饰", "unknown": "类别未确定"], uniquingKeysWith: { a, _ in a }
                      )),
                      let colors = labels(content["palette"], [
                          "black": "黑", "white": "白", "gray": "灰", "navy": "藏蓝", "blue": "蓝", "beige": "米色",
                          "brown": "棕", "green": "绿", "red": "红", "pink": "粉", "purple": "紫",
                          "yellow": "黄", "orange": "橙", "multicolor": "多色", "unknown": "色彩未确定"
                      ]),
                      let styles = labels(content["styles"], [
                          "minimal": "简约", "classic": "经典", "formal": "正式", "professional": "通勤",
                          "casual": "休闲", "sporty": "运动", "street": "街头", "elegant": "优雅",
                          "vintage": "复古", "soft": "柔和", "tailored": "利落", "layered": "叠穿"
                      ]), colors.count <= 5, styles.count <= 5 else { return nil }
                if !usable {
                    guard count == 0, slots.isEmpty, colors.isEmpty, styles.isEmpty else { return nil }
                    return Row(id: id, title: "观察参考图片", status: "未识别到可靠的服饰细节")
                }
                guard count > 0, !slots.isEmpty, slots.count <= count else { return nil }
                var facts = ["模型识别 \(count) 件服饰：\(slots.joined(separator: "、"))"]
                if !colors.isEmpty { facts.append("配色 " + colors.joined(separator: "、")) }
                if !styles.isEmpty { facts.append("风格 " + styles.joined(separator: "、")) }
                facts.append("不代表衣橱中已有这些单品")
                return Row(id: id, title: "观察参考图片", status: facts.joined(separator: "；"))
            case "reference_comparison":
                guard let sources = content["sources"]?.arrayValue, sources.count == 2 else { return nil }
                let palette = [
                    "black": "黑", "white": "白", "gray": "灰", "navy": "藏蓝", "blue": "蓝", "beige": "米色",
                    "brown": "棕", "green": "绿", "red": "红", "pink": "粉", "purple": "紫",
                    "yellow": "黄", "orange": "橙", "multicolor": "多色", "unknown": "色彩未确定"
                ]
                let sourceCategories = categories.merging(
                    ["accessory": "配饰", "other": "其他服饰", "unknown": "类别未确定"], uniquingKeysWith: { a, _ in a }
                )
                let style = [
                    "minimal": "简约", "classic": "经典", "formal": "正式", "professional": "通勤",
                    "casual": "休闲", "sporty": "运动", "street": "街头", "elegant": "优雅",
                    "vintage": "复古", "soft": "柔和", "tailored": "利落", "layered": "叠穿"
                ]
                let formality = [
                    "sport": "运动", "casual": "休闲", "smart_casual": "商务休闲",
                    "business": "商务", "formal": "正式", "unknown": "未确定"
                ]
                var descriptions: [String] = []
                var numbers: [Int] = []
                var sourceColors: [Set<String>] = []
                var sourceStyles: [Set<String>] = []
                var sourceFormality: [String] = []
                for source in sources {
                    guard source["usable"]?.boolValue == true,
                          let number = source["number"]?.intValue, (1...3).contains(number),
                          let count = source["garment_count"]?.intValue, (1...8).contains(count),
                          let slots = labels(source["categories"], sourceCategories),
                          !slots.isEmpty, slots.count <= count,
                          let colors = labels(source["palette"], palette), colors.count <= 5,
                          let styles = labels(source["styles"], style), styles.count <= 5,
                          let formalityCode = source["formality"]?.stringValue,
                          let formalityLabel = formality[formalityCode] else { return nil }
                    numbers.append(number)
                    sourceColors.append(Set(colors))
                    sourceStyles.append(Set(styles))
                    sourceFormality.append(formalityCode)
                    var facts = ["素材\(number)：\(count) 件服饰（\(slots.joined(separator: "、"))）", formalityLabel]
                    if !colors.isEmpty { facts.append("配色 " + colors.joined(separator: "、")) }
                    if !styles.isEmpty { facts.append("风格 " + styles.joined(separator: "、")) }
                    descriptions.append(facts.joined(separator: "，"))
                }
                let relation = sourceFormality.contains("unknown") ? "unknown" :
                    (sourceFormality[0] == sourceFormality[1] ? "same" : "different")
                guard numbers[0] < numbers[1],
                      let sharedColors = labels(content["shared_palette"], palette),
                      let sharedStyles = labels(content["shared_styles"], style),
                      Set(sharedColors) == sourceColors[0].intersection(sourceColors[1]).subtracting(["色彩未确定"]),
                      Set(sharedStyles) == sourceStyles[0].intersection(sourceStyles[1]),
                      content["formality_relation"]?.stringValue == relation else { return nil }
                if !sharedColors.isEmpty { descriptions.append("共同配色 " + sharedColors.joined(separator: "、")) }
                if !sharedStyles.isEmpty { descriptions.append("共同风格 " + sharedStyles.joined(separator: "、")) }
                descriptions.append("模型观察，不代表实际拥有的衣物")
                return Row(id: id, title: "比较参考图片", status: descriptions.joined(separator: "；"))
            case "materials_prepared":
                guard let count = content["count"]?.intValue, (1...3).contains(count) else { return nil }
                let images = content["image_count"]?.intValue ?? 0
                guard (0...2).contains(images), images <= count else { return nil }
                let textCount = count - images
                let word = content["docx_text_count"]?.intValue ?? 0
                guard (0...textCount).contains(word),
                      content["docx_text_count"] == nil || word > 0 else { return nil }
                var detail = images == 0 ? "已准备 \(count) 份文本素材" :
                    "已准备 \(images) 张参考图、\(textCount) 份文本素材"
                if content["pdf_text_count"] != nil || content["pdf_partial_count"] != nil {
                    guard let pdf = content["pdf_text_count"]?.intValue, pdf > 0, pdf <= textCount - word,
                          let partial = content["pdf_partial_count"]?.intValue, (0...pdf).contains(partial)
                    else { return nil }
                    let ocr = content["pdf_ocr_count"]?.intValue ?? 0
                    guard (0...pdf).contains(ocr), content["pdf_ocr_count"] == nil || ocr > 0 else { return nil }
                    detail += ocr > 0 ? "，含 \(pdf) 份 PDF 文字（\(ocr) 份含 OCR，识别可能有误）" :
                        "，含 \(pdf) 份 PDF 文字层"
                    if partial > 0 { detail += "，其中 \(partial) 份未覆盖全部页面文字" }
                } else {
                    guard content["pdf_ocr_count"] == nil else { return nil }
                    if images == 0 && word == 0 { detail += "，供本次回答参考" }
                }
                if word > 0 { detail += "，含 \(word) 份 Word 正文" }
                if content["reused"]?.boolValue == true {
                    detail = detail.replacingOccurrences(of: "已准备", with: "已沿用", options: .anchored)
                    return Row(id: id, title: "沿用本对话参考资料", status: detail)
                }
                return Row(id: id, title: "读取参考素材", status: detail)
            case "context_prepared":
                guard let count = content["count"]?.intValue, (0...80).contains(count),
                      let preferenceCount = content["preference_count"]?.intValue, (0...16).contains(preferenceCount),
                      let hasHistory = content["has_history"]?.boolValue else { return nil }
                var sources = [count == 0 ? "没有可用衣物资料" : "\(count) 件衣物资料"]
                if preferenceCount > 0 { sources.append("\(preferenceCount) 条偏好线索") }
                if hasHistory { sources.append("此前对话") }
                return Row(id: id, title: "理解你的情况", status: "本次上下文：" + sources.joined(separator: "、"))
            case "candidate_shortlist":
                guard let count = content["count"]?.intValue, (0...18).contains(count),
                      let feasible = content["feasible_count"]?.intValue, (0...4).contains(feasible),
                      feasible == 0 || count >= 2 else { return nil }
                let detail = feasible == 0
                    ? "本次筛选 \(count) 件候选，尚未形成符合计划的初步搭配"
                    : "本次筛选 \(count) 件候选，形成 \(feasible) 组初步搭配，仍需逐套核实"
                return Row(id: id, title: "缩小候选范围", status: detail)
            case "wardrobe_search":
                guard let count = content["count"]?.intValue, (0...20).contains(count),
                      let criteria = labels(content["filters"], filters) else { return nil }
                let description = count == 0 ? "最近一次检索没有找到符合条件的单品" : "最近一次检索找到 \(count) 件候选单品"
                let detail = criteria.isEmpty ? description : description + "，参考" + criteria.joined(separator: "、")
                return Row(id: id, title: category.flatMap { categories[$0] }.map { "检索" + $0 } ?? "检索衣橱", status: detail)
            case "weather_read":
                let detail: String
                switch content["kind"]?.stringValue {
                case "current": detail = "已取得实时天气"
                case "forecast": detail = "已取得目标日期的天气预报"
                case "unavailable": detail = "暂未取得天气，不将其当作已确认条件"
                default: return nil
                }
                return Row(id: id, title: "了解天气", status: detail)
            case "outfit_limits":
                guard let weatherChecked = content["weather_checked"]?.boolValue,
                      content.objectValue.map({ Set($0.keys) == ["stage", "weather_checked"] }) == true
                else { return nil }
                return Row(
                    id: id, title: "搭配依据与限制",
                    status: (weatherChecked ? "已参考天气；" : "未核实实际天气；")
                        + "未验证实际保暖、防风防水性能或个人体感"
                )
            case "candidate_rejected":
                guard let reason = content["reason"]?.stringValue, let detail = reasons[reason] else { return nil }
                return Row(id: id, title: "排除一个候选方案", status: detail)
            case "candidate_validated", "reply_checked":
                guard let count = content["count"]?.intValue, (1...8).contains(count),
                      let criteria = labels(content["criteria"], checks),
                      criteria.contains("当前可穿") else { return nil }
                return Row(
                    id: id, title: stage == "reply_checked" ? "回复前复核" : "候选方案通过检查",
                    status: "\(count) 件单品，" + criteria.joined(separator: "、")
                )
            default: return nil
            }
        }
    }

    private static func runStatus(_ status: String) -> String? {
        switch status {
        case "running": "处理中"
        case "completed": "已结束"
        case "interrupted": "等待确认"
        case "cancelled": "已停止"
        case "failed": "未完成"
        default: nil
        }
    }

    private static func decisionStatus(_ status: String, runStatus: String) -> String? {
        switch status {
        case "running":
            runStatus == "running" ? "处理中" : "未确认完成"
        case "completed": "已结束"
        case "failed": runStatus == "cancelled" ? "已停止" : "未完成"
        case "suspended": "已暂停"
        default: nil
        }
    }

    private static func focusStatus(_ status: String, runStatus: String) -> String? {
        switch status {
        case "streaming":
            runStatus == "running" ? "准备中" : "未确认完成"
        case "pending":
            (runStatus == "running" || runStatus == "completed") ? "等待设备确认" : "未确认完成"
        case "completed": "已确认"
        case "failed": "未完成"
        case "declined": "已跳过"
        default: nil
        }
    }
}

private struct AskCandidateComparisonView: View {
    let comparison: AskCandidateComparison

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.control) {
            Text("方案取舍")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.label)
                .accessibilityIdentifier("ask.executionDetails.comparison")
            Text(comparison.isCommitted ? "最终选择与另一套已核实候选的差别" : "两套已通过检查的候选，尚未确认最终选择")
                .font(.caption)
                .foregroundStyle(Color.secondaryLabel)
            HStack(alignment: .top, spacing: Spacing.control) {
                Text(comparison.firstLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(comparison.isCommitted ? Color.accent : Color.label)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(comparison.secondLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondaryLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(comparison.changes) { change in
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    Text(change.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.secondaryLabel)
                    HStack(alignment: .top, spacing: Spacing.control) {
                        Text(change.first)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(change.second)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote)
                    .foregroundStyle(Color.label)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(change.title)，\(comparison.firstLabel)：\(change.first)，\(comparison.secondLabel)：\(change.second)")
                .accessibilityIdentifier("ask.executionDetails.comparison.change." + change.id)
            }
            Divider().overlay(Color.separator)
            if comparison.dimensions.isEmpty {
                Text("现有属性不足以判断哪套更合适。")
                    .font(.footnote)
                    .foregroundStyle(Color.secondaryLabel)
            } else {
                ForEach(comparison.dimensions) { dimension in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(dimension.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.secondaryLabel)
                        Text(dimension.detail)
                            .font(.footnote)
                            .foregroundStyle(Color.label)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("ask.executionDetails.comparison.axis." + dimension.id)
                }
            }
            Text("基于衣橱中可核实的属性，不代表整体审美评分，也不推断身材比例。")
                .font(.caption)
                .foregroundStyle(Color.tertiaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.control)
        .background(Color.secondaryLabel.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.tile))
    }
}

struct AskExecutionDetailsView: View {
    let details: AskExecutionDetails
    @State private var expanded: Bool
    @State private var userToggled = false

    init(details: AskExecutionDetails) {
        self.details = details
        _expanded = State(initialValue: details.initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.tight) {
            Button {
                userToggled = true
                expanded.toggle()
            } label: {
                HStack(spacing: Spacing.control) {
                    VStack(alignment: .leading, spacing: Spacing.tight) {
                        Text("思考与搭配过程")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Color.label)
                        if !expanded, let summary = details.summary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(Color.secondaryLabel)
                        }
                    }
                    Spacer(minLength: Spacing.tight)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondaryLabel)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("思考与搭配过程")
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            .accessibilityIdentifier("ask.executionDetails")
            .onChange(of: details.isActive) { _, active in
                if !active && !userToggled { expanded = false }
            }

            if expanded {
                VStack(alignment: .leading, spacing: Spacing.tight) {
                    if let comparison = details.comparison {
                        AskCandidateComparisonView(comparison: comparison)
                    }
                    ForEach(details.rows) { row in
                        if row.id.hasPrefix("fact|") {
                            VStack(alignment: .leading, spacing: Spacing.tight) {
                                Text(row.title)
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(Color.label)
                                Text(row.status)
                                    .font(.footnote)
                                    .foregroundStyle(Color.secondaryLabel)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, Spacing.tight)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("ask.executionDetails.row." + row.id)
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: Spacing.control) {
                                Text(row.title)
                                    .foregroundStyle(Color.secondaryLabel)
                                Spacer(minLength: Spacing.tight)
                                Text(row.status)
                                    .foregroundStyle(Color.label)
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.footnote)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("ask.executionDetails.row." + row.id)
                        }
                    }
                    Text("展示实际记录的搭配计划、检索、比较与检查依据。")
                        .font(.caption)
                        .foregroundStyle(Color.tertiaryLabel)
                        .accessibilityIdentifier("ask.executionDetails.content")
                }
                .padding(.top, Spacing.tight)
            }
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
