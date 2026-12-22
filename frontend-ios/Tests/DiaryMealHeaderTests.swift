@testable import CalCo
import Foundation
import Testing

final class DiaryMealHeaderTests {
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

    @Test func dominantMacroUsesCalorieShareWithProteinCarbsFatTieBreak() {
        #expect(DiaryMealPresentation.dominantMacro(protein: 20, carbs: 20, fat: 0) == .protein)
        #expect(DiaryMealPresentation.dominantMacro(protein: 0, carbs: 30, fat: 9) == .carbs)
        #expect(DiaryMealPresentation.dominantMacro(protein: 20, carbs: 0, fat: 10) == .fat)
        #expect(DiaryMealPresentation.dominantMacro(protein: 0, carbs: 0, fat: 0) == nil)
    }

    @Test func dominantMacroIgnoresNonFiniteAndNegativeValues() {
        #expect(DiaryMealPresentation.dominantMacro(protein: .nan, carbs: 10, fat: 0) == .carbs)
        #expect(DiaryMealPresentation.dominantMacro(protein: -5, carbs: 0, fat: 1) == .fat)
        #expect(DiaryMealPresentation.dominantMacro(protein: .nan, carbs: -1, fat: .infinity) == nil)
    }

    @Test func compactMacroLineUsesShortLabels() {
        let logs = [log(protein: 22, carbs: 58, fat: 9)]
        #expect(
            DiaryMealPresentation.macroLine(for: logs, compact: true) ==
                String(format: String(localized: "diary.section.macros.compact"), "22", "58", "9"),
        )
        #expect(
            DiaryMealPresentation.macroLine(for: logs, compact: true) ==
                "P 22 g · C 58 g · F 9 g",
        )
    }

    @Test func regularMacroLineKeepsTheSharedFullLabel() {
        let logs = [log(protein: 22, carbs: 58, fat: 9)]
        #expect(
            DiaryMealPresentation.macroLine(for: logs, compact: false) ==
                DiarySectionMacros.line(for: logs),
        )
    }

    @Test func percentMacroLineUsesTheGoal() {
        let logs = [log(protein: 22, carbs: 58, fat: 9)]
        let goal = DiaryGoalTargets(proteinTargetG: 120, carbsTargetG: 230, fatTargetG: 67)
        #expect(
            DiaryMealPresentation.macroLine(for: logs, mode: .percent, goal: goal, compact: true) ==
                String(format: String(localized: "diary.section.macros.compact.percent"), "18%", "25%", "13%"),
        )
    }

    @Test func macroLineHidesForEmptyZeroOrNonFinite() {
        #expect(DiaryMealPresentation.macroLine(for: [], compact: true) == nil)
        #expect(DiaryMealPresentation.macroLine(
            for: [log(protein: 0.4, carbs: 0.2, fat: 0.1)],
            compact: true,
        ) == nil)
        #expect(DiaryMealPresentation.macroLine(
            for: [log(protein: .infinity, carbs: 20, fat: 1)],
            compact: true,
        ) == nil)
        #expect(DiaryMealPresentation.macroLine(
            for: [log(protein: .nan, carbs: 20, fat: 1)],
            compact: false,
        ) == nil)
    }
}
