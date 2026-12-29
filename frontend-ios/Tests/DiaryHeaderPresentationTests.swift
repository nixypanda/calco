@testable import CalCo
import Foundation
import Testing

final class DiaryHeaderPresentationTests {
    private let enUS = Locale(identifier: "en_US")
    private let date = LocalDiaryDate(year: 2026, month: 12, day: 21)

    @Test func eyebrowDateIsShortAtCompactAndAccessibilityWidths() {
        #expect(
            DiaryHeaderPresentation.eyebrowDate(date, compact: true, locale: enUS) ==
                "Mon, Dec 21",
        )
        #expect(
            DiaryHeaderPresentation.eyebrowDate(date, compact: false, locale: enUS) ==
                "Monday, December 21",
        )
    }

    @Test func datesStayGregorianWhereTheRegionUsesAnotherCalendar() {
        let hijri = Locale(identifier: "en_US@calendar=islamic-umalqura")
        let buddhist = Locale(identifier: "en_US@calendar=buddhist")
        #expect(DiaryHeaderPresentation.eyebrowDate(date, compact: true, locale: hijri) == "Mon, Dec 21")
        #expect(date.shortDisplayTitle(locale: hijri) == date.shortDisplayTitle(locale: enUS))
        #expect(date.shortDisplayTitle(locale: buddhist) == date.shortDisplayTitle(locale: enUS))
        #expect(APIKeyTimestamp.displayString(from: "2026-11-19T10:00:00Z", locale: buddhist) == "Nov 19, 2026")
    }

    @Test func titleIsTodayOrTheShortDate() {
        #expect(
            DiaryHeaderPresentation.title(date, today: date, locale: enUS) ==
                "Today",
        )
        #expect(
            DiaryHeaderPresentation.title(
                LocalDiaryDate(year: 2026, month: 12, day: 18),
                today: date,
                locale: enUS,
            ) ==
                "Fri, Dec 18",
        )
    }

    @Test func invalidDateFallsBackToStoredText() {
        let invalid = LocalDiaryDate(year: 2026, month: 13, day: 40)
        #expect(
            DiaryHeaderPresentation.eyebrowDate(invalid, compact: true, locale: enUS) ==
                invalid.formatted,
        )
        #expect(
            DiaryHeaderPresentation.title(invalid, today: date, locale: enUS) ==
                invalid.formatted,
        )
    }
}
