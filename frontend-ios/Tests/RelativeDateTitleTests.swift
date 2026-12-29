@testable import CalCo
import Foundation
import Testing

final class RelativeDateTitleTests {
    @Test func namesThePastWeekAndDatesEverythingElse() throws {
        // A Friday, just after a year boundary.
        let today = try #require(DiaryDayText.date("2027-01-01"))
        let cases = [
            ("2027-01-01", "Today"),
            ("2026-12-31", "Yesterday"),
            ("2026-12-30", "Last Wednesday"),
            ("2026-12-25", "Last Friday"),
            ("not a day", "not a day"),
        ]
        for (day, expected) in cases {
            #expect(DiaryDayText.relative(day, today: today) == expected)
        }
        for dated in ["2026-12-24", "2027-01-02"] {
            #expect(DiaryDayText.relative(dated, today: today).contains(dated.prefix(4)))
        }
    }
}
