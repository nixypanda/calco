@testable import CalCo
import XCTest

final class DiaryHeroTests: XCTestCase {
    private var fixtureGoal: DiaryGoalTargets {
        DiaryGoalTargets(proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 70)
    }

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

    private func percentLine(protein: String, carbs: String, fat: String) -> String {
        String(format: String(localized: "diary.section.macros.percent"), protein, carbs, fat)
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

    func testPercentMacroLineUsesSectionGramsOverDailyTargets() {
        let logs = [log(protein: 75, carbs: 125, fat: 35)]
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs, mode: .percent, goal: fixtureGoal),
            percentLine(protein: "50%", carbs: "50%", fat: "50%"),
            "75/150, 125/250, and 35/70 must render as 50% each.",
        )
    }

    func testPercentMacroLineRoundsToNearestWholePercent() {
        // 1.6%, 1.56%, and 1.57% must round up to 2%, not floor or truncate.
        let logs = [log(protein: 2.4, carbs: 3.9, fat: 1.1)]
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs, mode: .percent, goal: fixtureGoal),
            percentLine(protein: "2%", carbs: "2%", fat: "2%"),
            "Sub-2% fractions above one half must round to 2%.",
        )
    }

    func testPercentMacroLineClampsOverTargetValuesToHundredPercent() {
        let logs = [log(protein: 300, carbs: 500, fat: 140)]
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs, mode: .percent, goal: fixtureGoal),
            percentLine(protein: "100%", carbs: "100%", fat: "100%"),
            "Over-target macros must clamp to 100%.",
        )
    }

    func testPercentMacroLineRendersDashesWithoutGoal() {
        let logs = [log(protein: 75, carbs: 125, fat: 35)]
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs, mode: .percent),
            percentLine(protein: "—", carbs: "—", fat: "—"),
            "A section without a goal must render a dash for every macro.",
        )
    }

    func testPercentMacroLineRendersDashForZeroTarget() {
        let logs = [log(protein: 75, carbs: 125, fat: 35)]
        let goal = DiaryGoalTargets(proteinTargetG: 0, carbsTargetG: 250, fatTargetG: 70)
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs, mode: .percent, goal: goal),
            percentLine(protein: "—", carbs: "50%", fat: "50%"),
            "A zero target must render a dash only for that macro.",
        )
    }

    func testPercentMacroLineRendersDashForInvalidTarget() {
        let logs = [log(protein: 75, carbs: 125, fat: 35)]
        for proteinTarget in [-1.0, .infinity, .nan] {
            let goal = DiaryGoalTargets(
                proteinTargetG: proteinTarget,
                carbsTargetG: 250,
                fatTargetG: 70,
            )
            XCTAssertEqual(
                DiarySectionMacros.line(for: logs, mode: .percent, goal: goal),
                percentLine(protein: "—", carbs: "50%", fat: "50%"),
                "A negative, infinite, or NaN protein target must render a dash: \(proteinTarget)",
            )
        }
    }

    func testPercentMacroLineMatchesTheFixtureBreakfastTotals() {
        // Two 100 g fixture rows: 1 g / 20 g / 0.5 g each.
        let logs = [
            log(protein: 1, carbs: 20, fat: 0.5),
            log(protein: 1, carbs: 20, fat: 0.5),
        ]
        XCTAssertEqual(
            DiarySectionMacros.line(for: logs, mode: .percent, goal: fixtureGoal),
            percentLine(protein: "1%", carbs: "16%", fat: "1%"),
            "2/150, 40/250, and 1/70 must render as 1%, 16%, and 1%.",
        )
    }

    func testPercentMacroLineHidesWhenAllRoundedGramsAreZero() {
        let logs = [log(protein: 0.4, carbs: 0.2, fat: 0.1)]
        XCTAssertNil(
            DiarySectionMacros.line(for: logs, mode: .percent, goal: fixtureGoal),
            "Sub-0.5 g totals must not render a percent line.",
        )
    }

    func testPercentMacroLineHidesWhenAnyMacroIsNonFinite() {
        for value in [Double.infinity, .nan, -.infinity] {
            XCTAssertNil(
                DiarySectionMacros.line(
                    for: [log(protein: value, carbs: 20, fat: 1)],
                    mode: .percent,
                    goal: fixtureGoal,
                ),
                "A non-finite macro must hide the whole percent line: \(value)",
            )
        }
    }

    func testPercentMacroLineHidesForEmptySection() {
        XCTAssertNil(
            DiarySectionMacros.line(for: [], mode: .percent, goal: fixtureGoal),
        )
    }
}
