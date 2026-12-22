import Foundation

/// Text and accessibility copy for the day-summary widget.
///
/// Foundation only: the widget renders it and `CalCoTests` exercises it, so
/// the numbers VoiceOver reads have one source of truth. Calories and Ringo's
/// over state come from `CalorieStatus` (design-spec.md §3.3), not from
/// `WidgetDayLayout.status`, which counts any intake above the target as over.
enum DaySummaryAccessibility {
    /// A grouped whole number. Non-finite input reads "0": never NaN, inf or -0.
    static func number(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = value.rounded()
        if abs(rounded) <= 9.0e18 {
            return Int(rounded).formatted(.number)
        }
        return String(format: "%.0f", rounded)
    }

    /// The catalog name for a macro ("Protein", "Carbs", "Fat").
    static func macroName(_ macro: WidgetMacro) -> String {
        switch macro {
        case .protein: String(localized: "diary.macro.protein")
        case .carbs: String(localized: "diary.macro.carbs")
        case .fat: String(localized: "diary.macro.fat")
        }
    }

    /// The one-letter macro label ("P", "C", "F") for widget rows.
    static func macroInitial(_ macro: WidgetMacro) -> String {
        switch macro {
        case .protein: String(localized: "widget.daySummary.protein.initial")
        case .carbs: String(localized: "widget.daySummary.carbs.initial")
        case .fat: String(localized: "widget.daySummary.fat.initial")
        }
    }

    /// The widget's accessibility label: "Today", calories, then every macro.
    static func label(for layout: WidgetDayLayout) -> String {
        var parts = [String(localized: "widget.daySummary.a11y.today"), calorieText(for: layout)]
        parts.append(contentsOf: layout.stats.map(macroText))
        return parts.joined(separator: " ")
    }

    /// "1,340 of 2,000 kcal", then "660 left", "on target" or "350 over".
    static func calorieText(for layout: WidgetDayLayout) -> String {
        guard layout.targetKcal > 0 else {
            return String(format: String(localized: "widget.daySummary.a11y.calories"), number(layout.eatenKcal))
        }
        let eaten = number(layout.eatenKcal)
        let target = String(format: String(localized: "diary.brief.ofGoal"), number(layout.targetKcal))
        var parts = ["\(eaten) \(target)"]
        switch CalorieStatus.calorieStatus(eaten: layout.eatenKcal, target: layout.targetKcal) {
        case let .under(_, remaining):
            parts.append(String(format: String(localized: "widget.daySummary.a11y.left"), number(remaining)))
        case .onTarget:
            parts.append(String(localized: "diary.brief.onTarget"))
        case let .over(_, overKcal):
            parts.append(String(format: String(localized: "widget.daySummary.a11y.over"), number(overKcal)))
        }
        return parts.joined(separator: " ")
    }

    /// The macro part of the label: its value and target, or just what was
    /// eaten when there is no target.
    static func macroText(_ stat: WidgetDayLayout.Stat) -> String {
        let name = macroName(stat.macro)
        guard stat.targetG > 0 else {
            return "\(name) \(value(stat.value))"
        }
        let grams = String(localized: "widget.daySummary.gramsSuffix")
        return "\(name) \(value(stat.value)) / \(number(stat.targetG)) \(grams)"
    }

    /// A stat's spoken value: grams left, grams over or grams eaten.
    static func value(_ value: WidgetDayLayout.Stat.Value) -> String {
        switch value {
        case let .left(grams):
            String(format: String(localized: "widget.daySummary.a11y.gramsLeft"), number(grams))
        case let .over(grams):
            String(format: String(localized: "widget.daySummary.a11y.gramsOver"), number(grams))
        case let .eaten(grams):
            String(format: String(localized: "widget.daySummary.a11y.gramsEaten"), number(grams))
        }
    }

    /// The visible status line: "660 kcal left", "on target", "350 kcal over",
    /// or "1,560 kcal" when there is no target.
    static func statusText(for layout: WidgetDayLayout) -> String {
        guard layout.targetKcal > 0 else {
            return "\(number(layout.eatenKcal)) \(String(localized: "widget.daySummary.kcalSuffix"))"
        }
        switch CalorieStatus.calorieStatus(eaten: layout.eatenKcal, target: layout.targetKcal) {
        case let .under(_, remaining):
            return "\(number(remaining)) \(String(localized: "widget.daySummary.kcalLeftLabel"))"
        case .onTarget:
            return String(localized: "widget.daySummary.onTarget")
        case let .over(_, overKcal):
            return "\(number(overKcal)) \(String(localized: "widget.daySummary.kcalOverLabel"))"
        }
    }

    /// The visible legend amount: "108 / 120 g", or "48 g" with no target.
    static func macroAmount(eatenG: Double, targetG: Double) -> String {
        let eaten = number(eatenG)
        let grams = String(localized: "widget.daySummary.gramsSuffix")
        guard targetG > 0 else {
            return "\(eaten) \(grams)"
        }
        return "\(eaten) / \(number(targetG)) \(grams)"
    }
}
