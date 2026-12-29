import Foundation

public extension Calendar {
    /// Diary days are Gregorian on the wire. `Calendar.current` follows the region,
    /// so in Thailand it says 2569 for 2026.
    static var gregorianInCurrentTimeZone: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
}
