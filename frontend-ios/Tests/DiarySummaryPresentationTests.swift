@testable import CalCo
import Foundation
import Testing

final class DiarySummaryPresentationTests {
    private struct Row {
        let eaten: Double
        let text: String
        let fill: DiaryCaloriePresentation.Fill
        let body: RingoBody
        let fraction: Double
    }

    private let rows: [Row] = [
        Row(eaten: 600, text: "1,400 kcal left", fill: .level(.far), body: .normal, fraction: 0.3),
        Row(eaten: 1340, text: "660 kcal left", fill: .level(.mid), body: .normal, fraction: 0.67),
        Row(eaten: 1880, text: "120 kcal left", fill: .level(.almost), body: .normal, fraction: 0.94),
        Row(eaten: 2000, text: "On target", fill: .level(.met), body: .normal, fraction: 1),
        Row(eaten: 2010, text: "On target", fill: .level(.met), body: .normal, fraction: 1),
        Row(eaten: 2050, text: "On target", fill: .level(.met), body: .normal, fraction: 1),
        Row(
            eaten: 2051,
            text: "1 kcal over",
            fill: .over(band: 1),
            body: .fat(0.001),
            fraction: 1,
        ),
        Row(eaten: 2350, text: "300 kcal over", fill: .over(band: 1), body: .fat(0.3), fraction: 1),
        Row(eaten: 2400, text: "350 kcal over", fill: .over(band: 1), body: .fat(0.35), fraction: 1),
        Row(eaten: 2450, text: "400 kcal over", fill: .over(band: 2), body: .fat(0.4), fraction: 1),
        Row(eaten: 2700, text: "650 kcal over", fill: .over(band: 2), body: .fat(0.65), fraction: 1),
        Row(eaten: 2750, text: "700 kcal over", fill: .over(band: 2), body: .fat(0.7), fraction: 1),
        Row(eaten: 2850, text: "800 kcal over", fill: .over(band: 3), body: .fat(0.8), fraction: 1),
        Row(eaten: 2999, text: "949 kcal over", fill: .over(band: 3), body: .fat(0.949), fraction: 1),
        Row(eaten: 3050, text: "1,000 kcal over", fill: .over(band: 3), body: .fat(1), fraction: 1),
        Row(eaten: 3100, text: "1,050 kcal over", fill: .over(band: 3), body: .fat(1), fraction: 1),
        Row(eaten: 3150, text: "1,100 kcal over", fill: .over(band: 3), body: .fat(1), fraction: 1),
    ]

    @Test func calorieStatusTable() {
        for row in rows {
            let presentation = DiaryCaloriePresentation(eaten: row.eaten, target: 2000)
            #expect(presentation.statusText == row.text, "eaten \(row.eaten)")
            #expect(presentation.fill == row.fill, "eaten \(row.eaten)")
            #expect(presentation.ringoBody == row.body, "eaten \(row.eaten)")
            #expect(abs(presentation.barFraction - row.fraction) <= 0.0001, "eaten \(row.eaten)")
        }
    }

    @Test func missingTargetHidesTextAndBarAndKeepsRingoCalm() {
        for target in [0.0, -1, .infinity, .nan] {
            let presentation = DiaryCaloriePresentation(eaten: 1340, target: target)
            #expect(!presentation.hasTarget, "target \(target)")
            #expect(presentation.statusText == nil, "target \(target)")
            #expect(presentation.barFraction == 0, "target \(target)")
            #expect(presentation.ringoBody == .normal, "target \(target)")
            #expect(presentation.fill == .level(.far), "target \(target)")
        }
    }

    @Test func ringoPoseReadsTheDaysOwnDateCaloriesAndProtein() {
        let today = LocalDiaryDate(year: 2026, month: 12, day: 22)
        let yesterday = LocalDiaryDate(year: 2026, month: 12, day: 21)
        func day(_ date: LocalDiaryDate, _ calories: Double, protein: Double, carbs: Double) -> DiaryDaySnapshot {
            DiaryDaySnapshot(
                date: date,
                logs: [DiaryLog(id: "a", title: "A", calories: calories, proteinG: protein, carbsG: carbs)],
                goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 120, carbsTargetG: 200, fatTargetG: 60),
            )
        }
        #expect(day(today, 600, protein: 0, carbs: 0).ringoPose(today: today) == .hungry)
        #expect(day(yesterday, 600, protein: 0, carbs: 0).ringoPose(today: today) == .idle)
        #expect(day(today, 1500, protein: 120, carbs: 0).ringoPose(today: today) == .strong)
        #expect(day(today, 1500, protein: 50, carbs: 200).ringoPose(today: today) == .eating)
    }

    @Test func nonFiniteEatenNeverFillsTheBar() {
        let presentation = DiaryCaloriePresentation(eaten: .infinity, target: 2000)
        #expect(presentation.barFraction == 0)
        #expect(presentation.ringoBody == .normal)
    }

    @Test func macroFractionsClampAndTreatMissingTargetsAsZero() {
        #expect(DiaryCaloriePresentation.macroFraction(60, target: 120) == 0.5)
        #expect(DiaryCaloriePresentation.macroFraction(180, target: 120) == 1)
        #expect(DiaryCaloriePresentation.macroFraction(-10, target: 120) == 0)
        #expect(DiaryCaloriePresentation.macroFraction(60, target: 0) == 0)
        #expect(DiaryCaloriePresentation.macroFraction(.nan, target: 120) == 0)
        #expect(DiaryCaloriePresentation.macroFraction(60, target: .infinity) == 0)
    }

    @Test func accessibilityLabelReadsCaloriesAndMacros() {
        let goal = DiaryGoalTargets(
            calorieTarget: 2000,
            proteinTargetG: 120,
            carbsTargetG: 230,
            fatTargetG: 67,
        )
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 1340, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ) ==
                ("1,340 of 2,000 kilocalories, 660 left. "
                    + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams."),
        )
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 2000, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ) ==
                ("2,000 of 2,000 kilocalories, on target. "
                    + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams."),
        )
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 2350, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ) ==
                ("2,350 of 2,000 kilocalories, 300 over. "
                    + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams."),
        )
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 2400, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ) ==
                ("2,400 of 2,000 kilocalories, 350 over. "
                    + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams."),
        )
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 3100, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ) ==
                ("3,100 of 2,000 kilocalories, 1,050 over. "
                    + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams."),
        )
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 3150, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ) ==
                ("3,150 of 2,000 kilocalories, 1,100 over. "
                    + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams."),
        )
    }

    @Test func numberRoundsToWholeGroupedValues() {
        #expect(DiarySummaryPresentation.number(107.6) == "108")
        #expect(DiarySummaryPresentation.number(0.4) == "0")
        #expect(DiarySummaryPresentation.number(1099.5) == "1,100")
        #expect(DiarySummaryPresentation.number(.nan) == "0")
        #expect(DiarySummaryPresentation.number(.infinity) == "0")
    }

    @Test func negativeEatenClampsTheBar() {
        let presentation = DiaryCaloriePresentation(eaten: -100, target: 2000)
        #expect(presentation.barFraction == 0)
    }

    @Test func remainingAccessibilityLabelUsesOverKcal() {
        let cases: [(eaten: Double, expected: String)] = [
            (1340, "660 kcal left"),
            (2000, "0 On target"),
            (2010, "0 On target"),
            (2350, "300 kcal over"),
            (3100, "1,050 kcal over"),
        ]
        for entry in cases {
            let presentation = DiaryCaloriePresentation(eaten: entry.eaten, target: 2000)
            #expect(
                DiarySummaryPresentation.remainingAccessibilityLabel(presentation) ==
                    entry.expected,
                "eaten \(entry.eaten)",
            )
        }
        let noTarget = DiaryCaloriePresentation(eaten: 1340, target: 0)
        #expect(DiarySummaryPresentation.remainingAccessibilityLabel(noTarget) == "")
    }

    @Test func accessibilityLabelWithoutCalorieOrMacroTargets() {
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 1340,
                target: 0,
                protein: 108,
                carbs: 142,
                fat: 22,
                goal: DiaryGoalTargets(),
            ) ==
                "1,340 kilocalories. Protein 108 grams. Carbs 142 grams. Fat 22 grams.",
        )
    }

    @Test func accessibilityLabelTreatsNonFiniteMacrosAsZero() {
        #expect(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 1340,
                target: 2000,
                protein: .nan,
                carbs: .infinity,
                fat: 22,
                goal: DiaryGoalTargets(proteinTargetG: 120, carbsTargetG: 230, fatTargetG: 67),
            ) ==
                ("1,340 of 2,000 kilocalories, 660 left. "
                    + "Protein 0 of 120 grams. Carbs 0 of 230 grams. Fat 22 of 67 grams."),
        )
    }

    @Test func groupedAmountSurvivesHugeAndNonFiniteValues() {
        #expect(DiaryValueFormat.groupedAmount(1234.6) == "1,235")
        #expect(DiaryValueFormat.groupedAmount(-0.4) == "0")
        #expect(DiaryValueFormat.groupedAmount(5.2e19) == "52000000000000000000")
        #expect(DiaryValueFormat.groupedAmount(5.2e22) == "52000000000000000000000")
        #expect(DiaryValueFormat.groupedAmount(.nan) == "—")
        #expect(DiaryValueFormat.groupedAmount(.infinity) == "—")
    }
}
