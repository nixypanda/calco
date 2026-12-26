import Foundation

/// How close a value is to its target (design-spec.md §3).
///
/// Pure: no SwiftUI, no domain types. The app and the widget share this as the
/// single source for the family thresholds.
enum ProgressLevel: CaseIterable, Equatable, Sendable {
    case far
    case mid
    case almost
    case met

    /// Classify `value / target` against the shared thresholds.
    ///
    /// A missing target (zero, negative or non-finite) is `.far`, so an unset
    /// goal never looks complete. A `NaN` value is also `.far`; an infinite
    /// value against a real target is `.met`, matching the web `Ui.Level`.
    static func level(value: Double, target: Double) -> ProgressLevel {
        guard target.isFinite, target > 0, !value.isNaN else { return .far }
        // Logs that add up exactly to a threshold can sum a hair below it
        // (1.1 + 72.6 + 46.3 < 120), which would read as goal not met.
        let fraction = value / target + 1e-9
        if fraction < 0.5 {
            return .far
        }
        if fraction < 0.9 {
            return .mid
        }
        if fraction < 1 {
            return .almost
        }
        return .met
    }
}

/// The calorie summary for one day (design-spec.md §3.3).
///
/// `under` means below the tolerance band, with `remaining` kcal still to eat
/// (never negative). `onTarget` is inside `target ± tolerance`. `over` is above
/// the band, with `band` 1, 2 or 3 and `kcal` counted from `target + tolerance`,
/// not from the target.
enum CalorieStatus: Equatable, Sendable {
    case under(ProgressLevel, Double)
    case onTarget
    case over(band: Int, kcal: Double)

    /// The unchanged web tolerance: 2.5% of the target, clamped to 30–75 kcal.
    /// Non-finite targets fall back to the minimum band.
    static func calorieTolerance(_ target: Double) -> Double {
        guard target.isFinite else { return 30 }
        return min(max(target * 0.025, 30), 75)
    }

    /// Classify calories against a target. A missing target or a non-finite
    /// eaten value is `under(.far, 0)`: garbage never reads as success.
    static func calorieStatus(eaten: Double, target: Double) -> CalorieStatus {
        guard target.isFinite, target > 0, eaten.isFinite else { return .under(.far, 0) }
        let tolerance = calorieTolerance(target)
        let lowerBound = target - tolerance
        let upperBound = target + tolerance
        if eaten < lowerBound {
            return .under(ProgressLevel.level(value: eaten, target: target), max(target - eaten, 0))
        }
        if eaten <= upperBound {
            return .onTarget
        }
        let overKcal = eaten - upperBound
        let band = if overKcal < 400 {
            1
        } else if overKcal < 800 {
            2
        } else {
            3
        }
        return .over(band: band, kcal: overKcal)
    }

    /// Ringo's body fat fraction for a day's over-kcal amount, clamped to 0–1.
    static func ringoFat(overKcal: Double) -> Double {
        if overKcal.isNaN {
            return 0
        }
        return min(max(overKcal / 1000, 0), 1)
    }

    /// Ringo naps from 1,000 kcal past the band.
    static func isStuffed(overKcal: Double) -> Bool {
        overKcal >= 1000
    }

    /// Ringo's resting pose for a day (ringo-spec.md §6). He shows one mood at
    /// a time: calories decide, and protein only counts from 50% of the
    /// calorie target up to the over band, where he is otherwise mid-meal. The moods are for today, because an
    /// older low day may just be one that was never fully logged.
    static func ringoPose(
        calories: (eaten: Double, target: Double),
        protein: (eaten: Double, target: Double),
        isToday: Bool,
    ) -> RingoPose {
        let status = calorieStatus(eaten: calories.eaten, target: calories.target)
        if case let .over(_, overKcal) = status {
            return isStuffed(overKcal: overKcal) ? .stuffed : .idle
        }
        // A missing target also classifies as `.under(.far, 0)`; it is not hunger.
        guard isToday, calories.eaten.isFinite, calories.target.isFinite, calories.target > 0 else {
            return .idle
        }
        if case .under(.far, _) = status {
            return .hungry
        }
        return ProgressLevel.level(value: protein.eaten, target: protein.target) == .met ? .strong : .eating
    }
}
