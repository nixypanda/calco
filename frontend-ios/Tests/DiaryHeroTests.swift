@testable import CalCo
import XCTest

final class DiaryHeroTests: XCTestCase {
    private func log(protein: Double, carbs: Double, fat: Double) -> DiaryLog {
        DiaryLog(
            id: UUID().uuidString,
            title: "Row",
            calories: 100,
            proteinG: protein,
            carbsG: carbs,
            fatG: fat,
        )
    }

    func testMacroLineSumsThenRoundsWholeGrams() {
        let logs = [
            log(protein: 0.4, carbs: 0.4, fat: 0.4),
            log(protein: 0.4, carbs: 0.4, fat: 0.4),
        ]
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs),
            String(
                format: String(localized: "diary.section.macros"),
                "1", "1", "1",
            ),
            "The line must round the section sum once, not each row.",
        )
    }

    func testMacroLineHidesWhenAllRoundedGramsAreZero() {
        let logs = [log(protein: 0.4, carbs: 0.2, fat: 0.1)]
        XCTAssertNil(DiarySectionMacros.line(for: logs),
                     "Sub-0.5 g totals must not render a 0 g line.")
    }

    func testMacroLineHidesWhenAnyMacroIsNonFinite() {
        for value in [Double.infinity, .nan, -.infinity] {
            XCTAssertNil(
                DiarySectionMacros.line(for: [log(protein: value, carbs: 20, fat: 1)]),
                "A non-finite macro must hide the whole line: \(value)",
            )
        }
    }

    func testMacroLineHidesForEmptySection() {
        XCTAssertNil(DiarySectionMacros.line(for: []))
    }

    func testMacroLineMatchesTheFixtureBreakfastTotals() {
        // Two 100 g fixture rows: 1 g / 20 g / 0.5 g each.
        let logs = [
            log(protein: 1, carbs: 20, fat: 0.5),
            log(protein: 1, carbs: 20, fat: 0.5),
        ]
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs),
            String(format: String(localized: "diary.section.macros"), "2", "40", "1"),
        )
    }
}
