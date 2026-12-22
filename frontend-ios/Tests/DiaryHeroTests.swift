@testable import CalCo
import Foundation
import Testing

final class DiaryHeroTests {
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

    private func gramsLine(_ protein: String, _ carbs: String, _ fat: String) -> String {
        String(format: String(localized: "diary.section.macros"), protein, carbs, fat)
    }

    private func percentLine(protein: String, carbs: String, fat: String) -> String {
        String(format: String(localized: "diary.section.macros.percent"), protein, carbs, fat)
    }

    @Test func macroKindMapsNutrientCodesToDiaryIdentity() {
        #expect(macroKind(forNutrientCode: "PROTEIN_G") == .protein)
        #expect(macroKind(forNutrientCode: "carbs_g") == .carbs)
        #expect(macroKind(forNutrientCode: "FAT_G") == .fat)
        #expect(macroKind(forNutrientCode: "FIBER_G") == nil)
        #expect(macroKind(forNutrientCode: "ENERGY_KCAL") == nil)
    }

    @Test func macroLineSumsThenRoundsWholeGrams() {
        // 0.4 g + 0.4 g must sum before rounding (per-row rounding would give 0 g).
        let halves = [log(protein: 0.4, carbs: 0.4, fat: 0.4), log(protein: 0.4, carbs: 0.4, fat: 0.4)]
        #expect(DiarySectionMacros.line(for: halves) == gramsLine("1", "1", "1"))
        // Two 100 g fixture rows: 1 g / 20 g / 0.5 g each.
        let fixture = [log(protein: 1, carbs: 20, fat: 0.5), log(protein: 1, carbs: 20, fat: 0.5)]
        #expect(DiarySectionMacros.line(for: fixture) == gramsLine("2", "40", "1"))
    }

    @Test func macroLineHidesForEmptyZeroOrNonFinite() {
        let hidden: [[DiaryLog]] = [
            [],
            [log(protein: 0.4, carbs: 0.2, fat: 0.1)],
            [log(protein: .infinity, carbs: 20, fat: 1)],
            [log(protein: .nan, carbs: 20, fat: 1)],
            [log(protein: -.infinity, carbs: 20, fat: 1)],
        ]
        for logs in hidden {
            #expect(DiarySectionMacros.line(for: logs) == nil)
            #expect(DiarySectionMacros.line(for: logs, mode: .percent, goal: fixtureGoal) == nil)
        }
    }

    @Test func percentMacroLineComputesRoundsAndClamps() {
        let fixture = [log(protein: 1, carbs: 20, fat: 0.5), log(protein: 1, carbs: 20, fat: 0.5)]
        let cases: [([DiaryLog], String, String, String)] = [
            // 75/150, 125/250, 35/70.
            ([log(protein: 75, carbs: 125, fat: 35)], "50%", "50%", "50%"),
            // 1.6%, 1.56%, 1.57% round to nearest, not down.
            ([log(protein: 2.4, carbs: 3.9, fat: 1.1)], "2%", "2%", "2%"),
            // Over-target clamps to 100%.
            ([log(protein: 300, carbs: 500, fat: 140)], "100%", "100%", "100%"),
            // Fixture totals: 2/150, 40/250, 1/70.
            (fixture, "1%", "16%", "1%"),
        ]
        for (logs, protein, carbs, fat) in cases {
            #expect(
                DiarySectionMacros.line(for: logs, mode: .percent, goal: fixtureGoal) ==
                    percentLine(protein: protein, carbs: carbs, fat: fat),
            )
        }
    }

    @Test func percentMacroLineDashesForMissingOrInvalidTargets() {
        let logs = [log(protein: 75, carbs: 125, fat: 35)]
        #expect(
            DiarySectionMacros.line(for: logs, mode: .percent) ==
                percentLine(protein: "—", carbs: "—", fat: "—"),
        )
        for proteinTarget in [0.0, -1, .infinity, .nan] {
            let goal = DiaryGoalTargets(proteinTargetG: proteinTarget, carbsTargetG: 250, fatTargetG: 70)
            #expect(
                DiarySectionMacros.line(for: logs, mode: .percent, goal: goal) ==
                    percentLine(protein: "—", carbs: "50%", fat: "50%"),
                "An invalid protein target must dash only that macro: \(proteinTarget)",
            )
        }
    }
}
