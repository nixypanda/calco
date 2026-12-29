import Foundation

public extension Calendar {
    /// Diary days are Gregorian on the wire. `Calendar.current` follows the region,
    /// so in Thailand it says 2569 for 2026.
    static var gregorianInCurrentTimeZone: Calendar {
        gregorian(in: .current)
    }

    static func gregorian(in timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

public extension Date.FormatStyle {
    /// A plain style names the region's own months, which don't match a Gregorian day.
    static var gregorian: Date.FormatStyle {
        var style = Date.FormatStyle()
        style.calendar = .gregorianInCurrentTimeZone
        return style
    }
}
