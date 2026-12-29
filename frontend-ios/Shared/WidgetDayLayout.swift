import Foundation

public struct WidgetDayLayout: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case noTarget
        case under(leftKcal: Double)
        case over(byKcal: Double)
    }

    public struct Stat: Equatable, Sendable {
        public enum Value: Equatable, Sendable {
            case left(Double)
            case over(Double)
            case eaten(Double)
        }

        public let macro: WidgetMacro
        public let value: Value
        public let eatenG: Double
        public let targetG: Double
        /// Eaten over target, capped to `0...1`; `0` when there is no target.
        public let progress: Double

        public init(macro: WidgetMacro, value: Value, eatenG: Double, targetG: Double, progress: Double) {
            self.macro = macro
            self.value = value
            self.eatenG = eatenG
            self.targetG = targetG
            self.progress = progress
        }
    }

    public struct Day: Equatable, Sendable {
        public let date: String
        public let initial: String
        public let kcal: Double
        public let isToday: Bool
    }

    public let status: Status
    public let stats: [Stat]
    /// The last 7 days, oldest first, ending today.
    public let days: [Day]
    public let eatenKcal: Double
    public let targetKcal: Double
    /// Eaten over target kcal, capped to `0...1`; `0` when there is no target.
    public let kcalProgress: Double

    public init(
        status: Status,
        stats: [Stat],
        days: [Day] = [],
        eatenKcal: Double,
        targetKcal: Double,
        kcalProgress: Double,
    ) {
        self.status = status
        self.stats = stats
        self.days = days
        self.eatenKcal = eatenKcal
        self.targetKcal = targetKcal
        self.kcalProgress = kcalProgress
    }

    public static func make(
        summary: WidgetDaySummary?,
        today: String,
        locale: Locale = .current,
    ) -> WidgetDayLayout? {
        guard let summary, summary.version == WidgetDaySummary.schemaVersion else { return nil }

        let isToday = summary.date == today
        let eatenKcal = isToday ? clamped(summary.eaten.kcal) : 0
        let eatenProteinG = isToday ? clamped(summary.eaten.proteinG) : 0
        let eatenCarbsG = isToday ? clamped(summary.eaten.carbsG) : 0
        let eatenFatG = isToday ? clamped(summary.eaten.fatG) : 0
        let targetKcal = clamped(summary.target.kcal)

        let status: Status = if targetKcal == 0 {
            .noTarget
        } else if eatenKcal > targetKcal {
            .over(byKcal: eatenKcal - targetKcal)
        } else {
            .under(leftKcal: targetKcal - eatenKcal)
        }

        let stats = [
            stat(macro: .protein, eatenG: eatenProteinG, targetG: clamped(summary.target.proteinG)),
            stat(macro: .carbs, eatenG: eatenCarbsG, targetG: clamped(summary.target.carbsG)),
            stat(macro: .fat, eatenG: eatenFatG, targetG: clamped(summary.target.fatG)),
        ]

        return WidgetDayLayout(
            status: status,
            stats: stats,
            days: days(known: summary.knownDays, endingOn: today, eatenToday: eatenKcal, locale: locale),
            eatenKcal: eatenKcal,
            targetKcal: targetKcal,
            kcalProgress: progress(eaten: eatenKcal, target: targetKcal),
        )
    }

    /// `eatenToday` also wins over a known total, so today's bar matches the headline when
    /// the date moved back since saving, as it can when travelling west.
    private static func days(
        known: [WidgetDaySummary.Day],
        endingOn today: String,
        eatenToday: Double,
        locale: Locale,
    ) -> [Day] {
        var calendar = Calendar.gregorian(in: .gmt)
        calendar.locale = locale
        let parts = today.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let end = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else { return [] }
        let kcal = Dictionary(known.map { ($0.date, clamped($0.kcal)) }, uniquingKeysWith: { $1 })
        return (-6 ... 0).compactMap { calendar.date(byAdding: .day, value: $0, to: end) }.map { day in
            let date = WidgetTimeline.dayString(day, timeZone: .gmt)
            let weekday = calendar.component(.weekday, from: day)
            return Day(
                date: date,
                initial: calendar.veryShortStandaloneWeekdaySymbols[weekday - 1],
                kcal: date == today ? eatenToday : kcal[date] ?? 0,
                isToday: date == today,
            )
        }
    }

    private static func stat(macro: WidgetMacro, eatenG: Double, targetG: Double) -> Stat {
        let value: Stat.Value = if targetG > 0 {
            if eatenG > targetG {
                .over(eatenG - targetG)
            } else {
                .left(targetG - eatenG)
            }
        } else {
            .eaten(eatenG)
        }
        return Stat(
            macro: macro,
            value: value,
            eatenG: eatenG,
            targetG: targetG,
            progress: progress(eaten: eatenG, target: targetG),
        )
    }

    private static func progress(eaten: Double, target: Double) -> Double {
        target > 0 ? min(1, eaten / target) : 0
    }

    private static func clamped(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }
}

extension WidgetDayLayout {
    var ringoPose: RingoPose {
        let protein = stats.first { $0.macro == .protein }
        return CalorieStatus.ringoPose(
            calories: (eatenKcal, targetKcal),
            protein: (protein?.eatenG ?? 0, protein?.targetG ?? 0),
            // `make` drops any other day's intake.
            isToday: true,
        )
    }
}
