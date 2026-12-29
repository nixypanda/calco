import SwiftUI
import WidgetKit

/// Both sizes are designed for a 170 pt height and scaled to the real one.
private enum DaySummaryScene {
    static let small = CGSize(width: 170, height: 170)
    static let medium = CGSize(width: 364, height: 170)
    static let headline = CGPoint(x: 14, y: 10)
    static let moon = CGPoint(x: 132, y: 15)

    static func scale(_ size: CGSize, design: CGSize) -> CGFloat {
        min(size.width / design.width, size.height / design.height)
    }
}

private enum DaySummaryType {
    static let calories: CGFloat = 29
    static let status: CGFloat = 12.5
    static let macro: CGFloat = 12
    static let weekday: CGFloat = 11
    static let moon: CGFloat = 21
    static let signedOutTitle: CGFloat = 20
    static let signedOut: CGFloat = 13
}

struct DaySummaryContent: View {
    @Environment(\.widgetFamily) private var family
    let entry: DaySummaryEntry

    var body: some View {
        DaySummaryFamilyContent(family: family, entry: entry)
            .redacted(reason: entry.isPlaceholder ? .placeholder : [])
    }
}

/// The family-specific layout. Split out because `widgetFamily` is read-only,
/// so previews cannot inject a family into `DaySummaryContent`.
private struct DaySummaryFamilyContent: View {
    let family: WidgetFamily
    let entry: DaySummaryEntry
    @Environment(\.showsWidgetContainerBackground) private var showsSky
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            let isMedium = family == .systemMedium
            let scale = DaySummaryScene.scale(
                proxy.size,
                design: isMedium ? DaySummaryScene.medium : DaySummaryScene.small,
            )
            if let layout = entry.layout {
                Group {
                    if isMedium {
                        DaySummaryMedium(layout: layout, size: proxy.size, scale: scale)
                    } else {
                        DaySummarySmall(layout: layout, size: proxy.size, scale: scale)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(DaySummaryAccessibility.label(for: layout, showsWeek: isMedium))
            } else {
                DaySummarySignedOut(isMedium: isMedium, scale: scale)
            }
        }
        // StandBy removes the sky and leaves black behind, even in light mode.
        .environment(\.colorScheme, showsSky ? colorScheme : .dark)
        .containerBackground(for: .widget) {
            DaySummarySky(sky: entry.layout.map(WidgetSky.init), family: family)
        }
    }
}

private struct DaySummarySky: View {
    let sky: WidgetSky?
    let family: WidgetFamily
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let sky {
            GeometryReader { proxy in
                let isMedium = family == .systemMedium
                let scale = DaySummaryScene.scale(
                    proxy.size,
                    design: isMedium ? DaySummaryScene.medium : DaySummaryScene.small,
                )
                ZStack(alignment: .topLeading) {
                    sky.color
                    if colorScheme == .dark {
                        NightStars(scale: scale)
                        if isMedium {
                            NightStars(scale: scale)
                                .scaleEffect(y: 0.7, anchor: .top)
                                .offset(x: proxy.size.width / 2)
                        }
                    }
                    if sky == .dusk {
                        Image(systemName: "moon.fill")
                            .font(.system(size: DaySummaryType.moon * scale))
                            .foregroundStyle(WidgetSky.moon.opacity(0.75))
                            .offset(x: DaySummaryScene.moon.x * scale, y: DaySummaryScene.moon.y * scale)
                    }
                }
            }
        } else {
            FamilyPalette.plate
        }
    }
}

private struct NightStars: View {
    private struct Star {
        let origin: CGPoint
        let size: CGFloat
        let opacity: Double
    }

    private static let stars = [
        Star(origin: CGPoint(x: 112, y: 13), size: 2, opacity: 0.45),
        Star(origin: CGPoint(x: 163, y: 64), size: 2, opacity: 0.4),
        Star(origin: CGPoint(x: 8, y: 84), size: 1.5, opacity: 0.4),
        Star(origin: CGPoint(x: 20, y: 98), size: 2, opacity: 0.3),
        Star(origin: CGPoint(x: 160, y: 84), size: 1.5, opacity: 0.3),
        Star(origin: CGPoint(x: 10, y: 124), size: 1.5, opacity: 0.35),
    ]

    let scale: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Self.stars.indices, id: \.self) { index in
                let star = Self.stars[index]
                Circle()
                    .fill(.white.opacity(star.opacity))
                    .frame(width: star.size * scale, height: star.size * scale)
                    .offset(x: star.origin.x * scale, y: star.origin.y * scale)
            }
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
}

private extension CalorieStatus {
    var barColor: Color {
        switch self {
        case let .under(level, _): FamilyPalette.level(level)
        case .onTarget: FamilyPalette.level(.met)
        case let .over(band, _): FamilyPalette.over(band: band)
        }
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

private struct DaySummaryHeadline: View {
    let layout: WidgetDayLayout
    let scale: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(DaySummaryAccessibility.number(layout.eatenKcal))
                .font(.system(size: DaySummaryType.calories * scale, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(FamilyPalette.text)
                .widgetAccentable()
            Text(DaySummaryAccessibility.statusText(for: layout))
                .font(.system(size: DaySummaryType.status * scale, weight: .bold, design: .rounded))
                .foregroundStyle(FamilyPalette.text.opacity(0.75))
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

private struct DaySummaryMacros: View {
    private static let dotSize: CGFloat = 7

    let stats: [WidgetDayLayout.Stat]
    let scale: CGFloat
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        ForEach(stats, id: \.macro.rawValue) { stat in
            HStack(spacing: Spacing.xs * scale) {
                // Tinted and clear modes flatten the dot colours, so the letter identifies the macro there.
                if renderingMode == .fullColor {
                    Circle()
                        .fill(MacroPalette.color(stat.macro))
                        .frame(width: Self.dotSize * scale, height: Self.dotSize * scale)
                } else {
                    Text(DaySummaryAccessibility.macroInitial(stat.macro))
                }
                Text(DaySummaryAccessibility.number(stat.eatenG))
                    .monospacedDigit()
            }
        }
        .font(.system(size: DaySummaryType.macro * scale, weight: .bold, design: .rounded))
        .foregroundStyle(FamilyPalette.text)
        .lineLimit(1)
        .fixedSize()
    }
}

private struct DaySummaryRingo: View {
    let layout: WidgetDayLayout
    let size: CGFloat
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        let calories = DaySummaryCalories(layout: layout)
        RingoView(
            pose: calories.pose,
            size: size,
            ring: layout.ringoRing,
            body: calories.ringoBody,
            isMonochrome: renderingMode != .fullColor,
            track: WidgetSky(layout: layout).ringTrack,
            animated: false,
        )
        .widgetAccentable()
    }
}

/// Ringo stands on the calorie bar.
private struct DaySummarySmall: View {
    private static let barHeight: CGFloat = 10
    private static let ringoCenterX: CGFloat = 110
    /// How far below his centre his feet are, as a share of his size.
    private static let feetFraction: CGFloat = 0.44

    let layout: WidgetDayLayout
    let size: CGSize
    let scale: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let calories = DaySummaryCalories(layout: layout)
        let barTop = size.height - (Spacing.m + Self.barHeight) * scale
        let ringoSize = calories.smallRingoSize * scale
        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: Spacing.s * scale) {
                DaySummaryMacros(stats: layout.stats, scale: scale)
                DaySummaryCaloriesBar(
                    progress: calories.progress,
                    color: calories.status.barColor,
                    track: WidgetSky(layout: layout).barTrack(colorScheme),
                )
                .frame(height: Self.barHeight * scale)
            }
            .padding(.horizontal, DaySummaryScene.headline.x * scale)
            .padding(.bottom, Spacing.m * scale)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            DaySummaryRingo(layout: layout, size: ringoSize)
                .position(
                    x: size.width - (DaySummaryScene.small.width - Self.ringoCenterX) * scale,
                    y: barTop - ringoSize * Self.feetFraction,
                )
            DaySummaryHeadline(layout: layout, scale: scale)
                .frame(maxWidth: size.width - 2 * DaySummaryScene.headline.x * scale, alignment: .leading)
                .offset(x: DaySummaryScene.headline.x * scale, y: DaySummaryScene.headline.y * scale)
        }
    }
}

/// The last 7 days as a skyline. Ringo stands on today, always the last bar, so it is
/// wide enough for his widest pose.
private struct DaySummaryMedium: View {
    private static let margin: CGFloat = 13
    private static let columnGap: CGFloat = 5
    private static let todayWidth: CGFloat = 80
    private static let ringoBox: CGFloat = 88
    private static let smallRingoSize: CGFloat = 104
    private static let feetFraction: CGFloat = 0.43
    /// Room for the weekday letter, so a day without food still has a step.
    private static let stepHeight: CGFloat = 22
    private static let barHeight: CGFloat = 46
    private static let macrosTop: CGFloat = 65

    let layout: WidgetDayLayout
    let size: CGSize
    let scale: CGFloat

    var body: some View {
        let calories = DaySummaryCalories(layout: layout)
        let box = Self.ringoBox * scale
        ZStack(alignment: .topLeading) {
            bars
            DaySummaryRingo(layout: layout, size: box * calories.smallRingoSize / Self.smallRingoSize)
                .frame(width: box, height: box, alignment: .bottom)
                .position(
                    x: size.width - (Self.margin + Self.todayWidth / 2) * scale,
                    y: size.height - height(layout.eatenKcal) * scale - box * Self.feetFraction,
                )
            HStack(spacing: Self.macroSpacing * scale) {
                DaySummaryMacros(stats: layout.stats, scale: scale)
            }
            .offset(x: DaySummaryScene.headline.x * scale, y: Self.macrosTop * scale)
            DaySummaryHeadline(layout: layout, scale: scale)
                .frame(
                    maxWidth: size.width - (DaySummaryScene.headline.x + Self.margin + Self.todayWidth) * scale,
                    alignment: .leading,
                )
                .offset(x: DaySummaryScene.headline.x * scale, y: DaySummaryScene.headline.y * scale)
        }
    }

    private static let macroSpacing: CGFloat = Spacing.s + Spacing.xxs

    private var bars: some View {
        HStack(alignment: .bottom, spacing: Self.columnGap * scale) {
            ForEach(layout.days, id: \.date) { day in
                DaySummaryDayBar(
                    day: day,
                    targetKcal: layout.targetKcal,
                    height: height(day.kcal) * scale,
                    scale: scale,
                )
                .frame(width: day.isToday ? Self.todayWidth * scale : nil)
            }
        }
        .padding(.horizontal, Self.margin * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private func height(_ kcal: Double) -> CGFloat {
        let most = max(layout.days.map(\.kcal).max() ?? 0, 1)
        return Self.stepHeight + Self.barHeight * kcal / most
    }
}

private struct DaySummaryDayBar: View {
    private static let barRadius: CGFloat = 10

    let day: WidgetDayLayout.Day
    let targetKcal: Double
    let height: CGFloat
    let scale: CGFloat
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        shape
            .fill(fill)
            .overlay {
                if isPale, renderingMode == .fullColor {
                    shape
                        .strokeBorder(FamilyPalette.level(.met).opacity(0.5), lineWidth: 1)
                        .padding(.bottom, -Spacing.xxs)
                }
            }
            .widgetAccentable(isFilled)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay(alignment: .bottom) {
                Text(day.initial)
                    .font(.system(size: DaySummaryType.weekday * scale, weight: day.isToday ? .heavy : .semibold))
                    .foregroundStyle(label)
                    .padding(.bottom, Spacing.xs * scale)
            }
    }

    private var isFilled: Bool {
        day.kcal > 0
    }

    private var shape: UnevenRoundedRectangle {
        let barRadius = Self.barRadius * scale
        return UnevenRoundedRectangle(topLeadingRadius: barRadius, topTrailingRadius: barRadius, style: .continuous)
    }

    private var status: CalorieStatus {
        CalorieStatus.calorieStatus(eaten: day.kcal, target: targetKcal)
    }

    /// The palest level almost disappears against a light sky.
    private var isPale: Bool {
        guard isFilled, case .under(.far, _) = status else { return false }
        return true
    }

    private var fill: Color {
        guard isFilled else { return FamilyPalette.text.opacity(0.12) }
        return renderingMode == .fullColor ? status.barColor : FamilyPalette.text.opacity(tintedOpacity)
    }

    /// Tinted and clear widgets keep only opacity. It stays low enough for the letter to show.
    private var tintedOpacity: Double {
        switch status {
        case .under(.far, _): 0.22
        case .under: 0.35
        case .onTarget, .over: 0.5
        }
    }

    private var label: Color {
        guard isFilled, renderingMode == .fullColor else { return FamilyPalette.text.opacity(0.7) }
        return isPale ? FamilyPalette.text : .black.opacity(0.85)
    }
}

private struct DaySummaryCaloriesBar: View {
    let progress: Double
    let color: Color
    let track: Color
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(track.opacity(renderingMode.tracksOpacity))
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * min(max(progress, 0), 1))
                    .widgetAccentable()
            }
        }
    }
}

private struct DaySummarySignedOut: View {
    private static let mediumRingoSize: CGFloat = 100
    private static let smallRingoSize: CGFloat = 88

    let isMedium: Bool
    let scale: CGFloat
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        Group {
            if isMedium {
                HStack(spacing: Spacing.l * scale) {
                    ringo(size: Self.mediumRingoSize * scale)
                    VStack(alignment: .leading, spacing: Spacing.xxs * scale) {
                        Text(String(localized: "widget.daySummary.signedOutTitle"))
                            .font(.system(size: DaySummaryType.signedOutTitle * scale, weight: .bold, design: .rounded))
                            .foregroundStyle(FamilyPalette.text)
                        Text(String(localized: "widget.daySummary.signedOut"))
                            .font(.system(size: DaySummaryType.signedOut * scale))
                            .foregroundStyle(FamilyPalette.text2)
                    }
                }
            } else {
                VStack(spacing: Spacing.s * scale) {
                    ringo(size: Self.smallRingoSize * scale)
                    Text(String(localized: "widget.daySummary.signedOut"))
                        .font(.system(size: DaySummaryType.signedOut * scale, weight: .semibold, design: .rounded))
                        .foregroundStyle(FamilyPalette.text2)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .padding(Spacing.m * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func ringo(size: CGFloat) -> some View {
        RingoView(pose: .signedOut, size: size, isMonochrome: renderingMode != .fullColor, animated: false)
            .widgetAccentable()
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
        pastDays: zip(1 ... 6, [2040.0, 1980, 2350, 1720, 2100, 1850]).map { offset, kcal in
            WidgetDaySummary.Day(
                date: WidgetTimeline.dayString(daySummaryPreviewDate - Double(offset) * 86400, timeZone: .current),
                kcal: kcal,
            )
        },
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
            entry: entry,
        )
        .frame(width: family == .systemSmall ? 158 : 338, height: 158)
        .background(DaySummarySky(sky: entry.layout.map(WidgetSky.init), family: family))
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
