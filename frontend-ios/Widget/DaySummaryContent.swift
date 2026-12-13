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
    let entry: DaySummaryEntry

    var body: some View {
        Group {
            if let layout = entry.layout {
                VStack(alignment: .leading, spacing: 0) {
                    DaySummaryHeader(layout: layout)
                    DaySummaryBar(layout: layout)
                        .padding(.top, 16)
                    Spacer(minLength: 8)
                    DaySummaryStats(layout: layout)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel(for: layout))
            } else {
                DaySummarySignedOut()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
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

private struct DaySummaryHeader: View {
    let layout: WidgetDayLayout

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(daySummaryFormattedNumber(layout.eatenKcal))
                .font(.title.bold())
                .monospacedDigit()
                .widgetAccentable()
            Text(targetSuffix)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            statusText
        }
    }

    /// The eaten value is rendered separately above, so these keys
    /// supply only the suffix that follows it.
    private var targetSuffix: String {
        if layout.targetKcal > 0 {
            String(
                format: String(localized: "widget.daySummary.kcalOfTargetSuffix"),
                daySummaryFormattedNumber(layout.targetKcal),
            )
        } else {
            String(localized: "widget.daySummary.kcalSuffix")
        }
    }

    @ViewBuilder
    private var statusText: some View {
        switch layout.status {
        case let .under(leftKcal):
            Text(
                String(
                    format: String(localized: "widget.daySummary.left"),
                    daySummaryFormattedNumber(leftKcal),
                ),
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        case let .over(byKcal):
            Text(
                String(
                    format: String(localized: "widget.daySummary.over"),
                    daySummaryFormattedNumber(byKcal),
                ),
            )
            .font(.subheadline)
            .foregroundStyle(.red)
        case .noTarget:
            EmptyView()
        }
    }
}

private struct DaySummaryBar: View {
    let layout: WidgetDayLayout

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let widths = segmentWidths(totalWidth: width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.2))
                    .frame(height: 12)
                HStack(spacing: 1.5) {
                    ForEach(layout.segments.indices, id: \.self) { index in
                        let segment = layout.segments[index]
                        Capsule()
                            .fill(segmentColor(segment.macro))
                            .frame(width: widths[index], height: 12)
                    }
                }
                .frame(width: width, height: 12, alignment: .leading)
                .clipShape(Capsule())
                .widgetAccentable()
                if let goalTickFraction = layout.goalTickFraction {
                    Rectangle()
                        .fill(Color.primary)
                        .frame(width: 2, height: 16)
                        .offset(x: goalTickFraction * width - 1)
                }
            }
            .frame(width: width, height: 16)
        }
        .frame(height: 16)
    }

    /// The gaps between segments are drawn inside the filled span, so segment
    /// bodies plus gaps always equal the filled fraction of the full track
    /// width (sum of segment fractions is that filled fraction). A non-zero
    /// segment is bumped to the 2pt minimum only when it fits; if enforcing
    /// the minimum would exceed the filled span, all widths shrink
    /// proportionally so bodies plus gaps still equal the filled span
    /// (unless the filled span is smaller than the gaps alone, where the
    /// bodies shrink to 0).
    private func segmentWidths(totalWidth: CGFloat) -> [CGFloat] {
        let fractions = layout.segments.map(\.fraction)
        let totalFraction = fractions.reduce(0, +)
        guard totalFraction > 0 else {
            return Array(repeating: 0, count: fractions.count)
        }
        let filledWidth = CGFloat(totalFraction) * totalWidth
        let gapsWidth: CGFloat = 1.5 * CGFloat(max(0, fractions.count - 1))
        let availableWidth = max(0, filledWidth - gapsWidth)
        var widths = fractions.map { CGFloat($0) / CGFloat(totalFraction) * availableWidth }
        widths = widths.map { $0 > 0 ? max(2, $0) : $0 }
        let widthsTotal = widths.reduce(0, +)
        if widthsTotal > availableWidth, widthsTotal > 0 {
            let scale = availableWidth / widthsTotal
            widths = widths.map { $0 * scale }
        }
        return widths
    }

    private func segmentColor(_ macro: WidgetMacro?) -> Color {
        if let macro {
            MacroPalette.color(macro)
        } else {
            Color.secondary
        }
    }
}

private struct DaySummaryStats: View {
    let layout: WidgetDayLayout

    var body: some View {
        Grid(alignment: .leading) {
            GridRow(alignment: .firstTextBaseline) {
                ForEach(layout.stats, id: \.macro.rawValue) { stat in
                    Text(stat.macro.daySummaryDisplayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(MacroPalette.color(stat.macro))
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            GridRow(alignment: .firstTextBaseline) {
                ForEach(layout.stats, id: \.macro.rawValue) { stat in
                    statValue(stat)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The number is rendered separately above, so these keys supply
    /// only the unit suffix that follows it.
    @ViewBuilder
    private func statValue(_ stat: WidgetDayLayout.Stat) -> some View {
        switch stat.value {
        case let .left(grams):
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(daySummaryFormattedNumber(grams))
                    .font(.subheadline.weight(.semibold))
                Text(String(localized: "widget.daySummary.gramsLeftSuffix"))
                    .font(.caption2)
            }
        case let .over(grams):
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(daySummaryFormattedNumber(grams))
                    .font(.subheadline.weight(.semibold))
                Text(String(localized: "widget.daySummary.gramsOverSuffix"))
                    .font(.caption2)
            }
            .foregroundStyle(.red)
        case let .eaten(grams):
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(daySummaryFormattedNumber(grams))
                    .font(.subheadline.weight(.semibold))
                Text(String(localized: "widget.daySummary.gramsSuffix"))
                    .font(.caption2)
            }
        }
    }
}

private struct DaySummarySignedOut: View {
    var body: some View {
        Text(String(localized: "widget.daySummary.signedOut"))
            .font(.subheadline)
            .foregroundStyle(.secondary)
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
