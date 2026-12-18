import SwiftUI
import WidgetKit

private extension WidgetMacro {
    var daySummaryDisplayName: String {
        switch self {
        case .protein: String(localized: "diary.macro.protein")
        case .carbs: String(localized: "diary.macro.carbs")
        case .fat: String(localized: "diary.macro.fat")
        }
    }
}

private func daySummaryFormattedNumber(_ value: Double) -> String {
    guard value.isFinite else { return "0" }
    let rounded = value.rounded()
    if abs(rounded) <= 9.0e18 {
        return Int(rounded).formatted(.number)
    }
    return String(format: "%.0f", rounded)
}

struct DaySummaryContent: View {
    @Environment(\.widgetFamily) private var family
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
                .accessibilityLabel(accessibilityLabel(for: layout))
            } else {
                DaySummarySignedOut(centered: family == .systemSmall)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dynamicTypeSize(.xxLarge)
        .redacted(reason: entry.isPlaceholder ? .placeholder : [])
    }

    private func accessibilityLabel(for layout: WidgetDayLayout) -> String {
        var parts = [String(localized: "widget.daySummary.a11y.today")]
        let eaten = daySummaryFormattedNumber(layout.eatenKcal)
        if layout.targetKcal > 0 {
            parts.append(
                String(
                    format: String(localized: "widget.daySummary.a11y.caloriesOfTarget"),
                    eaten,
                    daySummaryFormattedNumber(layout.targetKcal),
                ),
            )
            switch layout.status {
            case let .under(leftKcal):
                parts.append(
                    String(
                        format: String(localized: "widget.daySummary.a11y.left"),
                        daySummaryFormattedNumber(leftKcal),
                    ),
                )
            case let .over(byKcal):
                parts.append(
                    String(
                        format: String(localized: "widget.daySummary.a11y.over"),
                        daySummaryFormattedNumber(byKcal),
                    ),
                )
            case .noTarget:
                break
            }
        } else {
            parts.append(
                String(
                    format: String(localized: "widget.daySummary.a11y.calories"),
                    eaten,
                ),
            )
        }
        for stat in layout.stats {
            parts.append(
                "\(stat.macro.daySummaryDisplayName): \(accessibilityValue(stat.value))",
            )
        }
        return parts.joined(separator: " ")
    }

    private func accessibilityValue(_ value: WidgetDayLayout.Stat.Value) -> String {
        switch value {
        case let .left(grams):
            String(
                format: String(localized: "widget.daySummary.a11y.gramsLeft"),
                daySummaryFormattedNumber(grams),
            )
        case let .over(grams):
            String(
                format: String(localized: "widget.daySummary.a11y.gramsOver"),
                daySummaryFormattedNumber(grams),
            )
        case let .eaten(grams):
            String(
                format: String(localized: "widget.daySummary.a11y.gramsEaten"),
                daySummaryFormattedNumber(grams),
            )
        }
    }
}

/// A trimmed ring arc drawn inside its frame. `start` and `length` are
/// fractions of a full turn, with `0` at 12 o'clock.
private struct ProgressArc: View {
    let color: Color
    let progress: Double
    let start: Double
    let length: Double
    let lineWidth: CGFloat

    var body: some View {
        let clampedProgress = min(max(progress, 0), 1)
        ZStack {
            Circle()
                .trim(from: start, to: start + length)
                .stroke(
                    color.opacity(0.22),
                    style: StrokeStyle(
                        lineWidth: lineWidth,
                        lineCap: length < 1 ? .round : .butt,
                    ),
                )
            if clampedProgress > 0 {
                Circle()
                    .trim(from: start, to: start + length * clampedProgress)
                    .stroke(
                        color,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round),
                    )
                    .widgetAccentable()
            }
        }
        .rotationEffect(.degrees(-90))
        .padding(lineWidth / 2)
    }
}

private struct CalorieCenter: View {
    let layout: WidgetDayLayout
    let diameter: CGFloat
    let numberRatio: CGFloat
    let widthRatio: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            Text(daySummaryFormattedNumber(numberValue))
                .font(.system(size: diameter * numberRatio, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(numberColor)
                .widgetAccentable()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.system(size: max(9, diameter * 0.065), weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: diameter * widthRatio)
        .multilineTextAlignment(.center)
    }

    private var numberValue: Double {
        switch layout.status {
        case let .under(leftKcal):
            leftKcal
        case let .over(byKcal):
            byKcal
        case .noTarget:
            layout.eatenKcal
        }
    }

    private var label: String {
        switch layout.status {
        case .under:
            String(localized: "widget.daySummary.kcalLeftLabel")
        case .over:
            String(localized: "widget.daySummary.kcalOverLabel")
        case .noTarget:
            String(localized: "widget.daySummary.kcalSuffix")
        }
    }

    private var numberColor: Color {
        switch layout.status {
        case .under, .noTarget:
            .primary
        case .over:
            .red
        }
    }
}

private struct DaySummaryMedium: View {
    let layout: WidgetDayLayout

    var body: some View {
        HStack(spacing: 16) {
            ProgressArc(
                color: MacroPalette.calories,
                progress: layout.kcalProgress,
                start: 0,
                length: 1,
                lineWidth: 14,
            )
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    CalorieCenter(
                        layout: layout,
                        diameter: min(proxy.size.width, proxy.size.height),
                        numberRatio: 0.21,
                        widthRatio: 0.72,
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                ForEach(layout.stats, id: \.macro.rawValue) { stat in
                    DaySummaryMacroRow(stat: stat)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}

private struct DaySummaryMacroRow: View {
    let stat: WidgetDayLayout.Stat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(stat.macro.daySummaryDisplayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(MacroPalette.color(stat.macro))
                Spacer()
                amount
            }
            DaySummaryMacroBar(stat: stat)
        }
    }

    @ViewBuilder
    private var amount: some View {
        if stat.targetG > 0 {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(daySummaryFormattedNumber(stat.eatenG))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(isOver ? Color.red : Color.primary)
                Text(
                    String(
                        format: String(localized: "widget.daySummary.gramsOfTargetSuffix"),
                        daySummaryFormattedNumber(stat.targetG),
                    ),
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(daySummaryFormattedNumber(stat.eatenG))
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Text(String(localized: "widget.daySummary.gramsSuffix"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var isOver: Bool {
        if case .over = stat.value {
            return true
        }
        return false
    }
}

private struct DaySummaryMacroBar: View {
    let stat: WidgetDayLayout.Stat

    private let barHeight: CGFloat = 7

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let progress = min(max(stat.progress, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(MacroPalette.color(stat.macro).opacity(0.22))
                if progress > 0 {
                    Capsule()
                        .fill(MacroPalette.color(stat.macro))
                        .frame(width: max(barHeight, width * progress))
                        .widgetAccentable()
                }
            }
        }
        .frame(height: barHeight)
    }
}

private struct DaySummarySmall: View {
    let layout: WidgetDayLayout

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let innerSide = side * 0.75
            let innerLineWidth = side * 0.07
            let innerRadius = (innerSide - innerLineWidth) / 2
            // Round caps extend lineWidth/2 past the trimmed ends; shrink the arc
            // sweep so the visible gap between neighbouring arcs stays 10°.
            let capDegrees = innerRadius > 0
                ? Double(innerLineWidth / 2 / innerRadius) * 180 / .pi
                : 0
            let visibleGapDegrees = 10.0
            let arcDegrees = 120 - visibleGapDegrees - 2 * capDegrees
            ZStack {
                ProgressArc(
                    color: MacroPalette.calories,
                    progress: layout.kcalProgress,
                    start: 0,
                    length: 1,
                    lineWidth: side * 0.09,
                )
                ForEach(layout.stats.indices, id: \.self) { index in
                    let stat = layout.stats[index]
                    ProgressArc(
                        color: MacroPalette.color(stat.macro),
                        progress: stat.progress,
                        start: (Double(index) * 120 + visibleGapDegrees / 2 + capDegrees) / 360,
                        length: arcDegrees / 360,
                        lineWidth: innerLineWidth,
                    )
                    .frame(width: innerSide, height: innerSide)
                }
                CalorieCenter(
                    layout: layout,
                    diameter: side,
                    numberRatio: 0.15,
                    widthRatio: 0.46,
                )
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

private struct DaySummarySignedOut: View {
    let centered: Bool

    var body: some View {
        Text(String(localized: "widget.daySummary.signedOut"))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(centered ? .center : .leading)
            .frame(
                maxWidth: .infinity,
                maxHeight: .infinity,
                alignment: centered ? .center : .leading,
            )
    }
}

private let daySummaryPreviewDate = Calendar(identifier: .gregorian).date(
    from: DateComponents(year: 2026, month: 12, day: 3, hour: 12, minute: 0, second: 0),
) ?? Date(timeIntervalSince1970: 0)

private func daySummaryPreviewEntry(
    eaten: WidgetDaySummary.Macros,
    target: WidgetDaySummary.Macros,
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

#Preview("Typical", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
        target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
    )
})

#Preview("Over goal", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 2380, proteinG: 120, carbsG: 262, fatG: 94),
        target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
    )
})

#Preview("Empty new day", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
        target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
    )
})

#Preview("No goals", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
        target: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
    )
})

#Preview("Kcal only", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 800, proteinG: 0, carbsG: 0, fatG: 0),
        target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
    )
})

#Preview("Signed out", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    DaySummaryEntry(date: daySummaryPreviewDate, layout: nil, isPlaceholder: false)
})

#Preview("Stale snapshot", as: .systemMedium, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
        target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
        summaryDate: "2026-12-02",
        today: "2026-12-03",
    )
})

#Preview("Typical (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
        target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
    )
})

#Preview("Over goal (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 2380, proteinG: 120, carbsG: 262, fatG: 94),
        target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
    )
})

#Preview("No goals (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    daySummaryPreviewEntry(
        eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
        target: WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
    )
})

#Preview("Signed out (small)", as: .systemSmall, widget: {
    DaySummaryWidget()
}, timeline: {
    DaySummaryEntry(date: daySummaryPreviewDate, layout: nil, isPlaceholder: false)
})
