@testable import CalCo
import XCTest

final class DiarySummaryPresentationTests: XCTestCase {
    private struct Row {
        let eaten: Double
        let text: String
        let fill: DiaryCaloriePresentation.Fill
        let body: RingoBody
        let stuffed: Bool
        let fraction: Double
    }

    private let rows: [Row] = [
        Row(eaten: 600, text: "1,400 kcal left", fill: .level(.far), body: .normal, stuffed: false, fraction: 0.3),
        Row(eaten: 1340, text: "660 kcal left", fill: .level(.mid), body: .normal, stuffed: false, fraction: 0.67),
        Row(eaten: 1880, text: "120 kcal left", fill: .level(.almost), body: .normal, stuffed: false, fraction: 0.94),
        Row(eaten: 2000, text: "On target", fill: .level(.met), body: .normal, stuffed: false, fraction: 1),
        Row(eaten: 2010, text: "On target", fill: .level(.met), body: .normal, stuffed: false, fraction: 1),
        Row(eaten: 2050, text: "On target", fill: .level(.met), body: .normal, stuffed: false, fraction: 1),
        Row(
            eaten: 2051,
            text: "1 kcal over",
            fill: .over(band: 1),
            body: .fat(0.001),
            stuffed: false,
            fraction: 1,
        ),
        Row(eaten: 2350, text: "300 kcal over", fill: .over(band: 1), body: .fat(0.3), stuffed: false, fraction: 1),
        Row(eaten: 2400, text: "350 kcal over", fill: .over(band: 1), body: .fat(0.35), stuffed: false, fraction: 1),
        Row(eaten: 2450, text: "400 kcal over", fill: .over(band: 2), body: .fat(0.4), stuffed: false, fraction: 1),
        Row(eaten: 2700, text: "650 kcal over", fill: .over(band: 2), body: .fat(0.65), stuffed: false, fraction: 1),
        Row(eaten: 2750, text: "700 kcal over", fill: .over(band: 2), body: .fat(0.7), stuffed: false, fraction: 1),
        Row(eaten: 2850, text: "800 kcal over", fill: .over(band: 3), body: .fat(0.8), stuffed: false, fraction: 1),
        Row(eaten: 2999, text: "949 kcal over", fill: .over(band: 3), body: .fat(0.949), stuffed: false, fraction: 1),
        Row(eaten: 3050, text: "1,000 kcal over", fill: .over(band: 3), body: .fat(1), stuffed: true, fraction: 1),
        Row(eaten: 3100, text: "1,050 kcal over", fill: .over(band: 3), body: .fat(1), stuffed: true, fraction: 1),
        Row(eaten: 3150, text: "1,100 kcal over", fill: .over(band: 3), body: .fat(1), stuffed: true, fraction: 1),
    ]

    func testCalorieStatusTable() {
        for row in rows {
            let presentation = DiaryCaloriePresentation(eaten: row.eaten, target: 2000)
            XCTAssertEqual(presentation.statusText, row.text, "eaten \(row.eaten)")
            XCTAssertEqual(presentation.fill, row.fill, "eaten \(row.eaten)")
            XCTAssertEqual(presentation.ringoBody, row.body, "eaten \(row.eaten)")
            XCTAssertEqual(presentation.isStuffed, row.stuffed, "eaten \(row.eaten)")
            XCTAssertEqual(presentation.barFraction, row.fraction, accuracy: 0.0001, "eaten \(row.eaten)")
        }
    }

    func testMissingTargetHidesTextAndBarAndKeepsRingoCalm() {
        for target in [0.0, -1, .infinity, .nan] {
            let presentation = DiaryCaloriePresentation(eaten: 1340, target: target)
            XCTAssertFalse(presentation.hasTarget, "target \(target)")
            XCTAssertNil(presentation.statusText, "target \(target)")
            XCTAssertEqual(presentation.barFraction, 0, "target \(target)")
            XCTAssertEqual(presentation.ringoBody, .normal, "target \(target)")
            XCTAssertFalse(presentation.isStuffed, "target \(target)")
            XCTAssertEqual(presentation.fill, .level(.far), "target \(target)")
        }
    }

    func testNonFiniteEatenNeverFillsTheBar() {
        let presentation = DiaryCaloriePresentation(eaten: .infinity, target: 2000)
        XCTAssertEqual(presentation.barFraction, 0)
        XCTAssertEqual(presentation.ringoBody, .normal)
    }

    func testMacroFractionsClampAndTreatMissingTargetsAsZero() {
        XCTAssertEqual(DiaryCaloriePresentation.macroFraction(60, target: 120), 0.5)
        XCTAssertEqual(DiaryCaloriePresentation.macroFraction(180, target: 120), 1)
        XCTAssertEqual(DiaryCaloriePresentation.macroFraction(-10, target: 120), 0)
        XCTAssertEqual(DiaryCaloriePresentation.macroFraction(60, target: 0), 0)
        XCTAssertEqual(DiaryCaloriePresentation.macroFraction(.nan, target: 120), 0)
        XCTAssertEqual(DiaryCaloriePresentation.macroFraction(60, target: .infinity), 0)
    }

    func testAccessibilityLabelReadsCaloriesAndMacros() {
        let goal = DiaryGoalTargets(
            calorieTarget: 2000,
            proteinTargetG: 120,
            carbsTargetG: 230,
            fatTargetG: 67,
        )
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 1340, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ),
            "1,340 of 2,000 kilocalories, 660 left. "
                + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams.",
        )
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 2000, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ),
            "2,000 of 2,000 kilocalories, on target. "
                + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams.",
        )
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 2350, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ),
            "2,350 of 2,000 kilocalories, 300 over. "
                + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams.",
        )
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 2400, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ),
            "2,400 of 2,000 kilocalories, 350 over. "
                + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams.",
        )
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 3100, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ),
            "3,100 of 2,000 kilocalories, 1,050 over. "
                + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams.",
        )
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 3150, target: 2000, protein: 108, carbs: 142, fat: 22, goal: goal,
            ),
            "3,150 of 2,000 kilocalories, 1,100 over. "
                + "Protein 108 of 120 grams. Carbs 142 of 230 grams. Fat 22 of 67 grams.",
        )
    }

    func testNumberRoundsToWholeGroupedValues() {
        XCTAssertEqual(DiarySummaryPresentation.number(107.6), "108")
        XCTAssertEqual(DiarySummaryPresentation.number(0.4), "0")
        XCTAssertEqual(DiarySummaryPresentation.number(1099.5), "1,100")
        XCTAssertEqual(DiarySummaryPresentation.number(.nan), "0")
        XCTAssertEqual(DiarySummaryPresentation.number(.infinity), "0")
    }

    func testNegativeEatenClampsTheBar() {
        let presentation = DiaryCaloriePresentation(eaten: -100, target: 2000)
        XCTAssertEqual(presentation.barFraction, 0)
    }

    func testRemainingAccessibilityLabelUsesOverKcal() {
        let cases: [(eaten: Double, expected: String)] = [
            (1340, "660 kcal left"),
            (2000, "0 On target"),
            (2010, "0 On target"),
            (2350, "300 kcal over"),
            (3100, "1,050 kcal over"),
        ]
        for entry in cases {
            let presentation = DiaryCaloriePresentation(eaten: entry.eaten, target: 2000)
            XCTAssertEqual(
                DiarySummaryPresentation.remainingAccessibilityLabel(presentation),
                entry.expected,
                "eaten \(entry.eaten)",
            )
        }
        let noTarget = DiaryCaloriePresentation(eaten: 1340, target: 0)
        XCTAssertEqual(DiarySummaryPresentation.remainingAccessibilityLabel(noTarget), "")
    }

    func testAccessibilityLabelWithoutCalorieOrMacroTargets() {
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 1340,
                target: 0,
                protein: 108,
                carbs: 142,
                fat: 22,
                goal: DiaryGoalTargets(),
            ),
            "1,340 kilocalories. Protein 108 grams. Carbs 142 grams. Fat 22 grams.",
        )
    }

    func testAccessibilityLabelTreatsNonFiniteMacrosAsZero() {
        XCTAssertEqual(
            DiarySummaryPresentation.accessibilityLabel(
                eaten: 1340,
                target: 2000,
                protein: .nan,
                carbs: .infinity,
                fat: 22,
                goal: DiaryGoalTargets(proteinTargetG: 120, carbsTargetG: 230, fatTargetG: 67),
            ),
            "1,340 of 2,000 kilocalories, 660 left. "
                + "Protein 0 of 120 grams. Carbs 0 of 230 grams. Fat 22 of 67 grams.",
        )
    }
}
