@testable import CalCo
import XCTest

final class DiaryMealHeaderTests: XCTestCase {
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

    func testDominantMacroUsesCalorieShareWithProteinCarbsFatTieBreak() {
        XCTAssertEqual(DiaryMealPresentation.dominantMacro(protein: 20, carbs: 20, fat: 0), .protein)
        XCTAssertEqual(DiaryMealPresentation.dominantMacro(protein: 0, carbs: 30, fat: 9), .carbs)
        XCTAssertEqual(DiaryMealPresentation.dominantMacro(protein: 20, carbs: 0, fat: 10), .fat)
        XCTAssertNil(DiaryMealPresentation.dominantMacro(protein: 0, carbs: 0, fat: 0))
    }

    func testDominantMacroIgnoresNonFiniteAndNegativeValues() {
        XCTAssertEqual(DiaryMealPresentation.dominantMacro(protein: .nan, carbs: 10, fat: 0), .carbs)
        XCTAssertEqual(DiaryMealPresentation.dominantMacro(protein: -5, carbs: 0, fat: 1), .fat)
        XCTAssertNil(DiaryMealPresentation.dominantMacro(protein: .nan, carbs: -1, fat: .infinity))
    }

    func testCompactMacroLineUsesShortLabels() {
        let logs = [log(protein: 22, carbs: 58, fat: 9)]
        XCTAssertEqual(
            DiaryMealPresentation.macroLine(for: logs, compact: true),
            String(format: String(localized: "diary.section.macros.compact"), "22", "58", "9"),
        )
        XCTAssertEqual(
            DiaryMealPresentation.macroLine(for: logs, compact: true),
            "P 22 g · C 58 g · F 9 g",
        )
    }

    func testRegularMacroLineKeepsTheSharedFullLabel() {
        let logs = [log(protein: 22, carbs: 58, fat: 9)]
        XCTAssertEqual(
            DiaryMealPresentation.macroLine(for: logs, compact: false),
            DiarySectionMacros.line(for: logs),
        )
    }

    func testPercentMacroLineUsesTheGoal() {
        let logs = [log(protein: 22, carbs: 58, fat: 9)]
        let goal = DiaryGoalTargets(proteinTargetG: 120, carbsTargetG: 230, fatTargetG: 67)
        XCTAssertEqual(
            DiaryMealPresentation.macroLine(for: logs, mode: .percent, goal: goal, compact: true),
            String(format: String(localized: "diary.section.macros.compact.percent"), "18%", "25%", "13%"),
        )
    }

    func testMacroLineHidesForEmptyZeroOrNonFinite() {
        XCTAssertNil(DiaryMealPresentation.macroLine(for: [], compact: true))
        XCTAssertNil(DiaryMealPresentation.macroLine(
            for: [log(protein: 0.4, carbs: 0.2, fat: 0.1)],
            compact: true,
        ))
        XCTAssertNil(DiaryMealPresentation.macroLine(
            for: [log(protein: .infinity, carbs: 20, fat: 1)],
            compact: true,
        ))
        XCTAssertNil(DiaryMealPresentation.macroLine(
            for: [log(protein: .nan, carbs: 20, fat: 1)],
            compact: false,
        ))
    }
}
