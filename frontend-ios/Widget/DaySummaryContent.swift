import SwiftUI
import WidgetKit

struct DaySummaryContent: View {
    @Environment(\.widgetFamily) private var family
    let entry: DaySummaryEntry

    var body: some View {
        DaySummaryFamilyContent(family: family, entry: entry)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .dynamicTypeSize(.xxLarge)
            .redacted(reason: entry.isPlaceholder ? .placeholder : [])
    }
}

/// The family-specific layout. Split out because `widgetFamily` is read-only,
/// so previews cannot inject a family into `DaySummaryContent`.
private struct DaySummaryFamilyContent: View {
    let family: WidgetFamily
    let entry: DaySummaryEntry

    var body: some View {
        Group {
            if let layout = entry.layout {
                Group {
                    if family == .systemSmall {
                        DaySummarySmall(layout: layout)
                    } else {
                        DaySummaryMedium(layout: layout)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(DaySummaryAccessibility.label(for: layout))
            } else {
                DaySummarySignedOut(centered: family == .systemSmall)
            }
        }
        // The plate stays light in both appearances, so the content always
        // draws with light-surface inks and the light over text.
        .environment(\.colorScheme, .light)
    }
}

/// The tolerance-aware calorie state shared by the text, bar and Ringo.
/// `WidgetDayLayout.status` is not used: it calls any intake above the target
/// over, so 2,400 against 2,000 would read 400 over instead of 350.
private struct DaySummaryCalories {
    let status: CalorieStatus
    let progress: Double

    init(layout: WidgetDayLayout) {
        progress = layout.kcalProgress
        status = CalorieStatus.calorieStatus(eaten: layout.eatenKcal, target: layout.targetKcal)
    }

    var pose: RingoPose {
        guard case let .over(_, overKcal) = status, CalorieStatus.isStuffed(overKcal: overKcal) else {
            return .idle
        }
        return .stuffed
    }

    var ringoBody: RingoBody {
        guard case let .over(_, overKcal) = status else { return .normal }
        return .fat(CalorieStatus.ringoFat(overKcal: overKcal))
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
    var ringoTracksOpacity: Double {
        self == .fullColor ? 1 : 0.3
    }
}

private struct DaySummarySmall: View {
    let layout: WidgetDayLayout
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        let calories = DaySummaryCalories(layout: layout)
        ViewThatFits(in: .vertical) {
            stack(calories: calories, ringoSize: 108, numberSize: 20)
            stack(calories: calories, ringoSize: 98, numberSize: 20)
            stack(calories: calories, ringoSize: 82, numberSize: 18)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stack(
        calories: DaySummaryCalories,
        ringoSize: CGFloat,
        numberSize: CGFloat,
    ) -> some View {
        VStack(spacing: 0) {
            RingoView(
                pose: calories.pose,
                size: ringoSize,
                ring: layout.ringoRing,
                body: calories.ringoBody,
                heldRing: RingoHeldRing(progress: calories.progress, color: calories.barColor),
                tracksOpacity: renderingMode.ringoTracksOpacity,
                animated: false,
            )
            // The canvas is empty above the held ring; give that room to Ringo.
            .frame(height: ringoSize * 0.9, alignment: .bottom)
            Text(DaySummaryAccessibility.number(layout.eatenKcal))
                .font(.system(size: numberSize, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(FamilyPalette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .widgetAccentable()
            Text(DaySummaryAccessibility.statusText(for: layout))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(calories.textColor)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }
}

private struct DaySummaryMedium: View {
    let layout: WidgetDayLayout
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        let calories = DaySummaryCalories(layout: layout)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(String(localized: "meals.nutrient.energy"))
                    .font(.caption2.weight(.semibold))
                    .textCase(.uppercase)
                    .tracking(0.5)
                    .foregroundStyle(FamilyPalette.text2)
                Text(DaySummaryAccessibility.number(layout.eatenKcal))
                    .font(.system(size: 28, weight: .bold, design: .rounded))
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
                size: 92,
                ring: layout.ringoRing,
                body: calories.ringoBody,
                tracksOpacity: renderingMode.ringoTracksOpacity,
                animated: false,
            )

            VStack(alignment: .leading, spacing: 7) {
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

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(FamilyPalette.track)
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * min(max(progress, 0), 1))
                    .widgetAccentable()
            }
        }
    }
}

private struct DaySummaryMacroRow: View {
    let stat: WidgetDayLayout.Stat

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(MacroPalette.color(stat.macro))
                .frame(width: 10, height: 10)
            Text(DaySummaryAccessibility.macroName(stat.macro))
                .font(.caption2)
                .foregroundStyle(FamilyPalette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Spacer(minLength: 2)
            Text(DaySummaryAccessibility.macroAmount(eatenG: stat.eatenG, targetG: stat.targetG))
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(FamilyPalette.text2)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }
}

private struct DaySummarySignedOut: View {
    let centered: Bool

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: 8) {
            RingoView(pose: .signedOut, size: 56, animated: false)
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
        DaySummaryFamilyContent(family: family, entry: entry)
            .dynamicTypeSize(.xxLarge)
            .padding(16)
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
