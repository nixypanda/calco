import SwiftUI
import WidgetKit

struct DaySummaryContent: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetContentMargins) private var margins
    let entry: DaySummaryEntry

    var body: some View {
        DaySummaryFamilyContent(family: family, margins: margins, entry: entry)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .dynamicTypeSize(.xxLarge)
            .redacted(reason: entry.isPlaceholder ? .placeholder : [])
    }
}

/// The family-specific layout. Split out because `widgetFamily` is read-only,
/// so previews cannot inject a family into `DaySummaryContent`.
private struct DaySummaryFamilyContent: View {
    let family: WidgetFamily
    let margins: EdgeInsets
    let entry: DaySummaryEntry

    var body: some View {
        if let layout = entry.layout {
            Group {
                if family == .systemSmall {
                    DaySummarySmall(layout: layout)
                } else {
                    DaySummaryMedium(layout: layout)
                        .padding(margins)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(DaySummaryAccessibility.label(for: layout))
        } else {
            DaySummarySignedOut(centered: family == .systemSmall)
                .padding(margins)
        }
    }
}

/// The tolerance-aware calorie state shared by the text, bar and Ringo.
/// `WidgetDayLayout.status` is not used: it calls any intake above the target
/// over, so 2,400 against 2,000 would read 400 over instead of 350.
private struct DaySummaryCalories {
    let status: CalorieStatus
    let progress: Double
    let pose: RingoPose

    init(layout: WidgetDayLayout) {
        progress = layout.kcalProgress
        status = CalorieStatus.calorieStatus(eaten: layout.eatenKcal, target: layout.targetKcal)
        pose = layout.ringoPose
    }

    var ringoBody: RingoBody {
        guard case let .over(_, overKcal) = status else { return .normal }
        return .fat(CalorieStatus.ringoFat(overKcal: overKcal))
    }

    /// Ringo's size on a 170 pt small widget. He widens as calories go over, so
    /// he shrinks to stay clear of the macro column and the edge.
    var smallRingoSize: Double {
        guard case let .over(_, overKcal) = status else { return 104 }
        return 104 * (1 - 0.16 * CalorieStatus.ringoFat(overKcal: overKcal))
    }

    /// Shrinks as he widens, so his hands stay clear of the columns beside him.
    var mediumRingoSize: Double {
        guard case let .over(_, overKcal) = status, pose != .stuffed else { return 92 }
        return 92 - 16 * CalorieStatus.ringoFat(overKcal: overKcal)
    }

    var barColor: Color {
        switch status {
        case let .under(level, _): FamilyPalette.level(level)
        case .onTarget: FamilyPalette.level(.met)
        case let .over(band, _): FamilyPalette.over(band: band)
        }
    }

    var textColor: Color {
        if case .over = status {
            return FamilyPalette.overText
        }
        return FamilyPalette.text2
    }
}

private extension WidgetDayLayout {
    var ringoRing: RingoRing {
        .macros(
            fat: macroProgress(.fat),
            protein: macroProgress(.protein),
            carbs: macroProgress(.carbs),
        )
    }

    func macroProgress(_ macro: WidgetMacro) -> Double {
        stats.first { $0.macro == macro }?.progress ?? 0
    }
}

private extension WidgetRenderingMode {
    /// Tinted and clear widgets keep only opacity, so an opaque track would
    /// look the same as the progress drawn on it.
    var tracksOpacity: Double {
        self == .fullColor ? 1 : 0.3
    }
}

/// Ringo stands on the calorie bar. Drawn edge to edge, with every measure
/// designed for a 170 pt side and scaled to the real one.
private struct DaySummarySmall: View {
    private static let designSide: CGFloat = 170
    private static let caloriesSize: CGFloat = 29
    private static let statusSize: CGFloat = 12.5
    private static let macroSize: CGFloat = 12
    private static let barHeight: CGFloat = 10
    private static let ringoCenterX: CGFloat = 110
    /// How far below his centre his feet are, as a share of his size.
    private static let feetFraction: CGFloat = 0.44

    let layout: WidgetDayLayout
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        let calories = DaySummaryCalories(layout: layout)
        GeometryReader { proxy in
            let scale = min(proxy.size.width, proxy.size.height) / Self.designSide
            let barTop = proxy.size.height - (Spacing.m + Self.barHeight) * scale
            let ringoSize = calories.smallRingoSize * scale
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    headline(calories, scale: scale)
                    Spacer(minLength: 0)
                    macros(scale: scale)
                        .padding(.bottom, Spacing.s * scale)
                    DaySummaryCaloriesBar(progress: calories.progress, color: calories.barColor)
                        .frame(height: Self.barHeight * scale)
                }
                .padding(Spacing.m * scale)
                RingoView(
                    pose: calories.pose,
                    size: ringoSize,
                    ring: layout.ringoRing,
                    body: calories.ringoBody,
                    tracksOpacity: renderingMode.tracksOpacity,
                    animated: false,
                )
                .position(
                    x: proxy.size.width - (Self.designSide - Self.ringoCenterX) * scale,
                    y: barTop - ringoSize * Self.feetFraction,
                )
            }
        }
    }

    private func headline(_ calories: DaySummaryCalories, scale: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(DaySummaryAccessibility.number(layout.eatenKcal))
                .font(.system(size: Self.caloriesSize * scale, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(FamilyPalette.text)
                .widgetAccentable()
            Text(DaySummaryAccessibility.statusText(for: layout))
                .font(.system(size: Self.statusSize * scale, weight: .semibold))
                .foregroundStyle(calories.textColor)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    private func macros(scale: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s * scale) {
            ForEach(layout.stats, id: \.macro.rawValue) { stat in
                HStack(spacing: Spacing.xs * scale) {
                    // Tinted and clear modes flatten the dot colours, so the letter identifies the macro there.
                    if renderingMode == .fullColor {
                        Circle()
                            .fill(MacroPalette.color(stat.macro))
                            .frame(width: 7 * scale, height: 7 * scale)
                    } else {
                        Text(DaySummaryAccessibility.macroInitial(stat.macro))
                    }
                    Text(DaySummaryAccessibility.number(stat.eatenG))
                        .monospacedDigit()
                }
            }
        }
        .font(.system(size: Self.macroSize * scale, weight: .bold, design: .rounded))
        .foregroundStyle(FamilyPalette.text)
        .lineLimit(1)
        .fixedSize()
    }
}

private struct DaySummaryMedium: View {
    private static let caloriesSize: CGFloat = 28

    let layout: WidgetDayLayout
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        let calories = DaySummaryCalories(layout: layout)
        HStack(spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(String(localized: "meals.nutrient.energy"))
                    .font(.caption2.weight(.semibold))
                    .textCase(.uppercase)
                    .tracking(0.5)
                    .foregroundStyle(FamilyPalette.text2)
                Text(DaySummaryAccessibility.number(layout.eatenKcal))
                    .font(.system(size: Self.caloriesSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(FamilyPalette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .widgetAccentable()
                Text(DaySummaryAccessibility.statusText(for: layout))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(calories.textColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                DaySummaryCaloriesBar(progress: calories.progress, color: calories.barColor)
                    .frame(height: 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            RingoView(
                pose: calories.pose,
                size: calories.mediumRingoSize,
                ring: layout.ringoRing,
                body: calories.ringoBody,
                tracksOpacity: renderingMode.tracksOpacity,
                animated: false,
            )
            .frame(width: 92, height: 92)

            VStack(alignment: .leading, spacing: Spacing.s) {
                ForEach(layout.stats, id: \.macro.rawValue) { stat in
                    DaySummaryMacroRow(stat: stat)
                }
            }
        }
    }
}

private struct DaySummaryCaloriesBar: View {
    let progress: Double
    let color: Color
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(FamilyPalette.track.opacity(renderingMode.tracksOpacity))
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * min(max(progress, 0), 1))
                    .widgetAccentable()
            }
        }
    }
}

private struct DaySummaryMacroRow: View {
    private static let textSize: CGFloat = 12

    let stat: WidgetDayLayout.Stat

    /// Every row reserves the width of the widest usual amount, so all three
    /// share one text size and their numbers line up.
    private static let widestAmount = DaySummaryAccessibility.macroAmount(eatenG: 888, targetG: 888)

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Circle()
                .fill(MacroPalette.color(stat.macro))
                .frame(width: 9, height: 9)
            Text(DaySummaryAccessibility.macroInitial(stat.macro))
                .foregroundStyle(FamilyPalette.text)
                .frame(width: 10)
            Text(Self.widestAmount)
                .hidden()
                .overlay(alignment: .trailing) {
                    Text(DaySummaryAccessibility.macroAmount(eatenG: stat.eatenG, targetG: stat.targetG))
                        .foregroundStyle(FamilyPalette.text2)
                        .minimumScaleFactor(0.6)
                }
        }
        .font(.system(size: Self.textSize, weight: .semibold))
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
    }
}

private struct DaySummarySignedOut: View {
    let centered: Bool

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: Spacing.s) {
            RingoView(pose: .signedOut, size: 90, animated: false)
            Text(String(localized: "widget.daySummary.signedOut"))
                .font(.subheadline)
                .foregroundStyle(FamilyPalette.text2)
                .multilineTextAlignment(centered ? .center : .leading)
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: centered ? .center : .leading,
        )
    }
}

// MARK: - Previews

private let daySummaryPreviewDate = Calendar(identifier: .gregorian).date(
    from: DateComponents(year: 2026, month: 12, day: 3, hour: 12, minute: 0, second: 0),
) ?? Date(timeIntervalSince1970: 0)

private let daySummaryPreviewTarget = WidgetDaySummary.Macros(
    kcal: 2000,
    proteinG: 120,
    carbsG: 250,
    fatG: 70,
)

private let daySummaryPreview30 = WidgetDaySummary.Macros(kcal: 600, proteinG: 36, carbsG: 75, fatG: 21)
private let daySummaryPreview67 = WidgetDaySummary.Macros(kcal: 1340, proteinG: 80, carbsG: 168, fatG: 47)
private let daySummaryPreviewOnTarget = WidgetDaySummary.Macros(kcal: 2000, proteinG: 108, carbsG: 210, fatG: 65)
private let daySummaryPreviewOver350 = WidgetDaySummary.Macros(kcal: 2400, proteinG: 132, carbsG: 270, fatG: 80)
private let daySummaryPreviewOver1100 = WidgetDaySummary.Macros(kcal: 3150, proteinG: 150, carbsG: 300, fatG: 95)

private func daySummaryPreviewEntry(
    eaten: WidgetDaySummary.Macros,
    target: WidgetDaySummary.Macros = daySummaryPreviewTarget,
    summaryDate: String = "2026-12-03",
    today: String = "2026-12-03",
) -> DaySummaryEntry {
    let summary = WidgetDaySummary(
        version: WidgetDaySummary.schemaVersion,
        date: summaryDate,
        generatedAt: daySummaryPreviewDate,
        eaten: eaten,
        target: target,
    )
    return DaySummaryEntry(
        date: daySummaryPreviewDate,
        layout: WidgetDayLayout.make(summary: summary, today: today),
        isPlaceholder: false,
    )
}

private func daySummarySignedOutEntry() -> DaySummaryEntry {
    DaySummaryEntry(date: daySummaryPreviewDate, layout: nil, isPlaceholder: false)
}

/// Dark and tinted/clear variants cannot use the widget preview form (it takes
/// a Widget, not a view), so they render the family content directly. In
/// tinted/clear the system desaturates the macro arcs and bar; the plate, Ringo's
/// face and every number must stay legible. The widget gallery is authoritative.
private struct DaySummaryFamilyPreview: View {
    let entry: DaySummaryEntry
    let family: WidgetFamily

    var body: some View {
        DaySummaryFamilyContent(
            family: family,
            margins: EdgeInsets(top: Spacing.l, leading: Spacing.l, bottom: Spacing.l, trailing: Spacing.l),
            entry: entry,
        )
        .dynamicTypeSize(.xxLarge)
        .frame(width: family == .systemSmall ? 158 : 338, height: 158)
        .background(FamilyPalette.plate)
    }
}

#Preview("30% (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreview30)
})

#Preview("30% (medium)", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreview30)
})

#Preview("67% (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreview67)
})

#Preview("67% (medium)", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreview67)
})

#Preview("On target (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreviewOnTarget)
})

#Preview("On target (medium)", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreviewOnTarget)
})

#Preview("+350 (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreviewOver350)
})

#Preview("+350 (medium)", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreviewOver350)
})

#Preview("+1,100 (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreviewOver1100)
})

#Preview("+1,100 (medium)", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(eaten: daySummaryPreviewOver1100)
})

#Preview("Signed out (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummarySignedOutEntry()
})

#Preview("Signed out (medium)", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummarySignedOutEntry()
})

#Preview("No goals (medium)", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 800, proteinG: 40, carbsG: 60, fatG: 20),
        target: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
    )
})

#Preview("On target (medium, dark)") {
    DaySummaryFamilyPreview(
        entry: daySummaryPreviewEntry(eaten: daySummaryPreviewOnTarget),
        family: .systemMedium,
    )
    .preferredColorScheme(.dark)
}

#Preview("+1,100 (medium, dark)") {
    DaySummaryFamilyPreview(
        entry: daySummaryPreviewEntry(eaten: daySummaryPreviewOver1100),
        family: .systemMedium,
    )
    .preferredColorScheme(.dark)
}

#Preview("On target (small, dark)") {
    DaySummaryFamilyPreview(
        entry: daySummaryPreviewEntry(eaten: daySummaryPreviewOnTarget),
        family: .systemSmall,
    )
    .preferredColorScheme(.dark)
}

#Preview("+1,100 (small, dark)") {
    DaySummaryFamilyPreview(
        entry: daySummaryPreviewEntry(eaten: daySummaryPreviewOver1100),
        family: .systemSmall,
    )
    .preferredColorScheme(.dark)
}

#Preview("Signed out (medium, dark)") {
    DaySummaryFamilyPreview(
        entry: daySummarySignedOutEntry(),
        family: .systemMedium,
    )
    .preferredColorScheme(.dark)
}

#Preview("On target (medium, tinted)") {
    DaySummaryFamilyPreview(
        entry: daySummaryPreviewEntry(eaten: daySummaryPreviewOnTarget),
        family: .systemMedium,
    )
    .environment(\.widgetRenderingMode, .accented)
}

#Preview("+1,100 (medium, clear)") {
    DaySummaryFamilyPreview(
        entry: daySummaryPreviewEntry(eaten: daySummaryPreviewOver1100),
        family: .systemMedium,
    )
    .environment(\.widgetRenderingMode, .vibrant)
}
