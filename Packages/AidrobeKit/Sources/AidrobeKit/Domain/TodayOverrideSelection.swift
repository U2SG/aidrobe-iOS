import Foundation

public enum ContextChip: String, CaseIterable, Identifiable, Sendable {
    case meeting, comfy, walk, lowKey, coldOffice, stayIn, noSkirt

    public var id: String { rawValue }
}

public enum TodayOverrideSelection: Equatable, Sendable {
    case chip(ContextChip)
    case text(String)

    /// GET restores only a known chip. A refresh may also confirm the text just submitted.
    public static func applied(
        _ context: Wire.AppliedContextResponse?, submittedChip: ContextChip? = nil, submittedText: String? = nil
    ) -> Self? {
        guard let context else { return nil }
        let text = submittedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch context.source {
        case .chip:
            return context.chipId.flatMap(ContextChip.init(rawValue:)).map(Self.chip)
        case nil:
            // Earlier servers acknowledged the refresh without returning the chip ID.
            if let submittedChip, text.isEmpty { return .chip(submittedChip) }
        case .freeText:
            break
        }
        guard !text.isEmpty, context.overrideText == text else { return nil }
        return .text(text)
    }
}

extension Wire.TodayRecommendationResponse {
    public func offersTooCasualSwapReason(for role: String) -> Bool {
        let constraints = appliedContext?.constraints ?? context?.constraints ?? []
        return role == "top" && constraints.contains("formal")
    }
}
