import CalCoCore
import SwiftUI

/// Days as the diary writes them. The core sends `YYYY-MM-DD`.
enum DiaryDayText {
    static func eyebrow(_ day: String, compact: Bool) -> String {
        format(day, Date.FormatStyle.gregorian
            .weekday(compact ? .abbreviated : .wide).month(compact ? .abbreviated : .wide).day())
    }

    static func title(_ day: String, isToday: Bool) -> String {
        isToday
            ? String(localized: "diary.today")
            : format(day, Date.FormatStyle.gregorian.weekday(.abbreviated).month(.abbreviated).day())
    }

    static func spoken(_ day: String, isToday: Bool) -> String {
        isToday
            ? String(localized: "diary.today")
            : format(day, Date.FormatStyle.gregorian.weekday(.wide).month(.wide).day().year())
    }

    /// "Today", "Yesterday" or "Last Monday" within the past week, else the date.
    /// Seven days ago is still "Last <weekday>": the same weekday today reads "Today".
    static func relative(_ day: String, today: Date = .now) -> String {
        let calendar = Calendar.gregorianInCurrentTimeZone
        let daysAgo = date(day).flatMap {
            calendar.dateComponents([.day], from: calendar.startOfDay(for: $0), to: calendar.startOfDay(for: today)).day
        }
        return switch daysAgo {
        case 0: String(localized: "diary.today")
        case 1: String(localized: "diary.yesterday")
        case .some(2 ... 7):
            String(
                format: String(localized: "diary.lastWeekday"),
                format(day, Date.FormatStyle.gregorian.weekday(.wide)),
            )
        default: format(day, Date.FormatStyle.gregorian.day().month(.abbreviated).year())
        }
    }

    static func day(_ date: Date) -> String {
        let parts = Calendar.gregorianInCurrentTimeZone.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func date(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.gregorianInCurrentTimeZone.date(
            from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12),
        )
    }

    private static func format(_ day: String, _ style: Date.FormatStyle) -> String {
        date(day)?.formatted(style) ?? day
    }
}

extension Macro {
    var widgetMacro: WidgetMacro {
        switch self {
        case .protein: .protein
        case .carbs: .carbs
        case .fat: .fat
        }
    }

    var color: Color {
        MacroPalette.color(widgetMacro)
    }

    var code: String {
        widgetMacro.rawValue
    }
}

extension CalorieTone {
    var color: Color {
        switch self {
        case .under(.far): FamilyPalette.level(.far)
        case .under(.mid): FamilyPalette.level(.mid)
        case .under(.almost): FamilyPalette.level(.almost)
        case .under(.met), .onTarget: FamilyPalette.level(.met)
        case let .over(band): FamilyPalette.over(band: Int(band))
        }
    }
}

extension Pose {
    var ringo: RingoPose {
        switch self {
        case .idle: .idle
        case .hungry: .hungry
        case .eating: .eating
        case .strong: .strong
        case .stuffed: .stuffed
        }
    }
}

extension SummaryView {
    /// Sizes the card while its day loads.
    static let placeholder = SummaryView(
        eaten: "0", amount: "0", unit: "", target: " ", tone: .under(.far), fraction: 0, targetKcal: "0",
        overKcal: 0, pose: .idle,
        macros: [Macro.protein, .carbs, .fat].map {
            MacroView(
                kind: $0, label: $0.widgetMacro.name, value: "0", target: "0", fraction: 0, grams: "0",
                targetGrams: "0", percent: "0%", level: .far,
            )
        },
    )

    var hasTarget: Bool {
        !targetKcal.isEmpty
    }

    var isOver: Bool {
        if case .over = tone {
            true
        } else {
            false
        }
    }

    var status: String {
        amount.isEmpty ? unit : "\(amount) \(unit)"
    }

    /// Always carries the difference, also when it is nothing.
    var spokenStatus: String {
        amount.isEmpty ? "0 \(unit)" : status
    }

    var ring: RingoRing {
        func fraction(_ kind: Macro) -> Double {
            macros.first { $0.kind == kind }?.fraction ?? 0
        }
        return .macros(fat: fraction(.fat), protein: fraction(.protein), carbs: fraction(.carbs))
    }

    var spoken: String {
        let calories = if !hasTarget {
            String(format: String(localized: "diary.summary.a11y.noTarget"), eaten)
        } else {
            switch tone {
            case .under: String(format: String(localized: "diary.summary.a11y.under"), eaten, targetKcal, amount)
            case .onTarget: String(format: String(localized: "diary.summary.a11y.onTarget"), eaten, targetKcal)
            case .over: String(format: String(localized: "diary.summary.a11y.over"), eaten, targetKcal, amount)
            }
        }
        return ([calories] + macros.map(\.spoken)).joined(separator: " ")
    }
}

private extension MacroView {
    var spoken: String {
        guard let targetGrams else {
            return String(format: String(localized: "diary.summary.a11y.macroNoTarget"), label, grams)
        }
        return String(format: String(localized: "diary.summary.a11y.macro"), label, grams, targetGrams)
    }
}
