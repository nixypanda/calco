import SwiftUI

func macroColor(_ kind: DiaryMacroKind) -> Color {
    switch kind {
    case .protein: MacroPalette.color(.protein)
    case .carbs: MacroPalette.color(.carbs)
    case .fat: MacroPalette.color(.fat)
    }
}

/// Maps a nutrient code to its Diary macro identity, when it is one of the
/// three macros whose colors Diary already uses for progress bars.
func macroKind(forNutrientCode code: String) -> DiaryMacroKind? {
    switch code.uppercased() {
    case NutrientCodes.proteinG: .protein
    case NutrientCodes.carbsG: .carbs
    case NutrientCodes.fatG: .fat
    default: nil
    }
}

/// Measures a single child at its one-line intrinsic width for `ViewThatFits`,
/// then places it at the full proposed width so flexible spacers still expand.
/// Callers therefore do not have to pin individual labels with `fixedSize`.
private struct IntrinsicWidthFit: Layout {
    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache _: inout (),
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let fitted = child.sizeThatFits(proposal)
        let intrinsic = child.sizeThatFits(.unspecified)
        return CGSize(width: max(fitted.width, intrinsic.width), height: fitted.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache _: inout (),
    ) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            proposal: ProposedViewSize(bounds.size),
        )
    }
}

struct AdaptiveLabeledRow<Horizontal: View, Vertical: View>: View {
    let accessibilityLayout: Bool
    let horizontal: Horizontal
    let vertical: Vertical

    init(
        _ accessibilityLayout: Bool,
        @ViewBuilder horizontal: () -> Horizontal,
        @ViewBuilder vertical: () -> Vertical,
    ) {
        self.accessibilityLayout = accessibilityLayout
        self.horizontal = horizontal()
        self.vertical = vertical()
    }

    var body: some View {
        if accessibilityLayout {
            vertical
        } else {
            ViewThatFits(in: .horizontal) {
                IntrinsicWidthFit {
                    horizontal
                }
                vertical
            }
        }
    }
}

enum DiarySectionMacros {
    static func line(
        for logs: [DiaryLog],
        mode: DiaryMacroDisplayMode = .grams,
        goal: DiaryGoalTargets? = nil,
    ) -> String? {
        guard !logs.isEmpty else { return nil }
        let protein = logs.reduce(0) { $0 + $1.proteinG }
        let carbs = logs.reduce(0) { $0 + $1.carbsG }
        let fat = logs.reduce(0) { $0 + $1.fatG }
        guard [protein, carbs, fat].allSatisfy(\.isFinite) else { return nil }
        let rounded = [protein, carbs, fat].map { $0.rounded() }
        guard rounded.contains(where: { $0 != 0 }) else { return nil }

        switch mode {
        case .grams:
            return String(
                format: String(localized: "diary.section.macros"),
                grams(protein), grams(carbs), grams(fat),
            )
        case .percent:
            return String(
                format: String(localized: "diary.section.macros.percent"),
                percent(protein, target: goal?.proteinTargetG),
                percent(carbs, target: goal?.carbsTargetG),
                percent(fat, target: goal?.fatTargetG),
            )
        }
    }

    private static func grams(_ value: Double) -> String {
        let rounded = value.rounded()
        if abs(rounded) < 9_000_000_000_000_000 {
            return Int64(rounded).formatted(.number)
        }
        return String(format: "%.0f", rounded)
    }

    private static func percent(_ value: Double, target: Double?) -> String {
        DiaryMacroDisplay.text(
            for: DiaryGoalProgress(current: value, target: target ?? 0),
            mode: .percent,
        )
    }
}

enum MealHeroMode: Equatable {
    case live
    case placeholder
    case preview
}
