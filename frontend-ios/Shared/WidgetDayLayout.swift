import Foundation

public struct WidgetDayLayout: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case noTarget
        case under(leftKcal: Double)
        case over(byKcal: Double)
    }

    public struct Segment: Equatable, Sendable {
        public let macro: WidgetMacro?
        public let fraction: Double

        public init(macro: WidgetMacro?, fraction: Double) {
            self.macro = macro
            self.fraction = fraction
        }
    }

    public struct Stat: Equatable, Sendable {
        public enum Value: Equatable, Sendable {
            case left(Double)
            case over(Double)
            case eaten(Double)
        }

        public let macro: WidgetMacro
        public let value: Value
        public let kcal: Double

        public init(macro: WidgetMacro, value: Value, kcal: Double) {
            self.macro = macro
            self.value = value
            self.kcal = kcal
        }
    }

    public let status: Status
    public let segments: [Segment]
    public let goalTickFraction: Double?
    public let stats: [Stat]
    public let eatenKcal: Double
    public let targetKcal: Double

    public init(
        status: Status,
        segments: [Segment],
        goalTickFraction: Double?,
        stats: [Stat],
        eatenKcal: Double,
        targetKcal: Double,
    ) {
        self.status = status
        self.segments = segments
        self.goalTickFraction = goalTickFraction
        self.stats = stats
        self.eatenKcal = eatenKcal
        self.targetKcal = targetKcal
    }

    public static func make(summary: WidgetDaySummary?, today: String) -> WidgetDayLayout? {
        guard let summary, summary.version == WidgetDaySummary.schemaVersion else { return nil }

        let isToday = summary.date == today
        let eatenKcal = isToday ? clamped(summary.eaten.kcal) : 0
        let eatenProteinG = isToday ? clamped(summary.eaten.proteinG) : 0
        let eatenCarbsG = isToday ? clamped(summary.eaten.carbsG) : 0
        let eatenFatG = isToday ? clamped(summary.eaten.fatG) : 0
        let targetKcal = clamped(summary.target.kcal)
        let targetProteinG = clamped(summary.target.proteinG)
        let targetCarbsG = clamped(summary.target.carbsG)
        let targetFatG = clamped(summary.target.fatG)

        let status: Status = if targetKcal == 0 {
            .noTarget
        } else if eatenKcal > targetKcal {
            .over(byKcal: eatenKcal - targetKcal)
        } else {
            .under(leftKcal: targetKcal - eatenKcal)
        }

        let scale = max(targetKcal, eatenKcal)
        var segments: [Segment] = []
        if scale > 0, eatenKcal > 0 {
            let filled = eatenKcal / scale
            let energies: [(macro: WidgetMacro, kcal: Double)] = [
                (.protein, 4 * eatenProteinG),
                (.carbs, 4 * eatenCarbsG),
                (.fat, 9 * eatenFatG),
            ]
            let total = energies.reduce(0) { $0 + $1.kcal }
            if total > 0 {
                for entry in energies where entry.kcal > 0 {
                    let fraction = filled * (entry.kcal / total)
                    if fraction > 0 {
                        segments.append(Segment(macro: entry.macro, fraction: fraction))
                    }
                }
            } else {
                segments.append(Segment(macro: nil, fraction: filled))
            }
        }

        let goalTickFraction: Double? =
            if targetKcal > 0, eatenKcal > targetKcal {
                targetKcal / eatenKcal
            } else {
                nil
            }

        let stats = [
            stat(macro: .protein, eatenG: eatenProteinG, targetG: targetProteinG, kcal: 4 * eatenProteinG),
            stat(macro: .carbs, eatenG: eatenCarbsG, targetG: targetCarbsG, kcal: 4 * eatenCarbsG),
            stat(macro: .fat, eatenG: eatenFatG, targetG: targetFatG, kcal: 9 * eatenFatG),
        ]

        return WidgetDayLayout(
            status: status,
            segments: segments,
            goalTickFraction: goalTickFraction,
            stats: stats,
            eatenKcal: eatenKcal,
            targetKcal: targetKcal,
        )
    }

    private static func stat(macro: WidgetMacro, eatenG: Double, targetG: Double, kcal: Double) -> Stat {
        let value: Stat.Value = if targetG > 0 {
            if eatenG > targetG {
                .over(eatenG - targetG)
            } else {
                .left(targetG - eatenG)
            }
        } else {
            .eaten(eatenG)
        }
        return Stat(macro: macro, value: value, kcal: kcal)
    }

    private static func clamped(_ value: Double) -> Double {
        value.isFinite ? max(0, value) : 0
    }
}
