@testable import CalCo
import Foundation
import Testing

final class RelativeDateTitleTests {
    @Test func namesThePastWeekAndDatesEverythingElse() {
        // A Friday, just after a year boundary.
        let today = LocalDiaryDate(year: 2027, month: 1, day: 1)
        let locale = Locale(identifier: "en_US")
        let cases: [(date: LocalDiaryDate, expected: String)] = [
            (today, "Today"),
            (LocalDiaryDate(year: 2026, month: 12, day: 31), "Yesterday"),
            (LocalDiaryDate(year: 2026, month: 12, day: 30), "Last Wednesday"),
            (LocalDiaryDate(year: 2026, month: 12, day: 25), "Last Friday"),
            (LocalDiaryDate(year: 2026, month: 12, day: 24), "Dec 24, 2026"),
            (LocalDiaryDate(year: 2027, month: 1, day: 2), "Jan 2, 2027"),
            (LocalDiaryDate(year: 2026, month: 13, day: 1), "2026-13-01"),
        ]
        for item in cases {
            #expect(item.date.relativeDisplayTitle(today: today, locale: locale) == item.expected)
        }
    }
}
