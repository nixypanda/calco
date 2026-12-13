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

struct MealArtBackground: View {
    let slot: MealSlot

    private var assetName: String {
        switch slot {
        case .breakfast: "breakfast"
        case .lunch: "lunch"
        case .dinner: "dinner"
        case .snack: "snacks"
        case .lateNightSnack: "late-night-snack"
        }
    }

    private var imageAspect: CGFloat {
        switch slot {
        case .breakfast: 3432.0 / 364.0
        case .lunch: 3432.0 / 382.0
        case .dinner: 3432.0 / 380.0
        case .snack: 3434.0 / 374.0
        case .lateNightSnack: 3432.0 / 382.0
        }
    }

    private var focusX: CGFloat {
        switch slot {
        case .breakfast: 0.13
        case .lunch: 0.50
        case .dinner: 0.47
        case .snack: 0.82
        case .lateNightSnack: 0.73
        }
    }

    var body: some View {
        GeometryReader { geo in
            let containerWidth = geo.size.width
            let containerHeight = geo.size.height
            // The 1x slot art has a light border along its bottom edge. Overscan
            // and clip it so the row below starts on the artwork, not a scrimmed
            // white strip.
            let overscan: CGFloat = 8
            let renderedHeight = max(containerHeight, containerWidth / imageAspect) + overscan
            let renderedWidth = renderedHeight * imageAspect
            // Bring the web focus point toward the horizontal centre, then pin
            // the leading edge into [containerWidth - renderedWidth, 0] so the
            // art always spans the full width with no uncovered band.
            let focusedLeading = containerWidth / 2 - focusX * renderedWidth
            let leadingOffset = min(0, max(focusedLeading, containerWidth - renderedWidth))
            let verticalOffset = (containerHeight - renderedHeight) / 2

            Image(decorative: assetName)
                .resizable()
                .scaledToFill()
                .frame(width: renderedWidth, height: renderedHeight)
                .offset(x: leadingOffset, y: verticalOffset)
                .frame(width: containerWidth, height: containerHeight, alignment: .topLeading)
                .clipped()
                .accessibilityHidden(true)
                .overlay {
                    // The white text can land over bright sky, so the scrim needs an opacity floor across the text
                    // band.
                    LinearGradient(
                        colors: [.black.opacity(0.55), .black.opacity(0.35)],
                        startPoint: .bottom,
                        endPoint: .top,
                    )
                    .allowsHitTesting(false)
                }
        }
        .accessibilityHidden(true)
    }
}

struct MealHeroText: View {
    let mode: MealHeroMode
    let slot: MealSlot
    let title: String
    let calories: Double
    let macros: String?
    let onArt: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var caloriesText: String {
        "\(DiaryValueFormat.amount(calories)) kcal"
    }

    private var titleColor: Color {
        onArt ? .white : .primary
    }

    private var caloriesColor: Color {
        onArt ? .white : .primary
    }

    private var macrosColor: Color {
        onArt ? .white.opacity(0.9) : .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            AdaptiveLabeledRow(
                usesAccessibilityLayout,
                horizontal: {
                    HStack(alignment: .firstTextBaseline) {
                        titleText
                        Spacer(minLength: 8)
                        caloriesLabel
                    }
                },
                vertical: {
                    VStack(alignment: .leading, spacing: 4) {
                        titleText
                        caloriesLabel
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                },
            )
            if let macros {
                Text(macros)
                    .font(.footnote)
                    .foregroundStyle(macrosColor)
                    .monospacedDigit()
                    .accessibilityIdentifier(
                        ifPresent: mode == .live ? "diary.section.macros.\(slot.rawValue)" : nil,
                    )
                    .accessibilityHidden(mode == .placeholder)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .bottomLeading)
        .redacted(reason: mode == .placeholder ? .placeholder : [])
    }

    private var titleText: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(titleColor)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHidden(mode == .placeholder)
    }

    private var caloriesLabel: some View {
        Text(caloriesText)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(caloriesColor)
            .monospacedDigit()
            .accessibilityHidden(mode == .placeholder)
    }
}

struct MealHeroRow: View {
    let mode: MealHeroMode
    let surfaceFill: Color
    let slot: MealSlot
    let title: String
    let calories: Double
    let macros: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(spacing: 0) {
                    MealArtBackground(slot: slot)
                        .frame(height: 88)
                        .clipped()
                    MealHeroText(
                        mode: mode,
                        slot: slot,
                        title: title,
                        calories: calories,
                        macros: macros,
                        onArt: false,
                    )
                    .background(surfaceFill)
                }
            } else {
                MealHeroText(
                    mode: mode,
                    slot: slot,
                    title: title,
                    calories: calories,
                    macros: macros,
                    onArt: true,
                )
            }
        }
        .accessibilityHidden(mode == .placeholder)
    }
}
