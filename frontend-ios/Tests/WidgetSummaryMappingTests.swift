@testable import CalCo
import Foundation
import Testing

final class WidgetSummaryMappingTests {
    private var canonicalGoal: DiaryGoalTargets {
        DiaryGoalTargets(calorieTarget: 2200, proteinTargetG: 140, carbsTargetG: 250, fatTargetG: 70)
    }

    private func log(
        _ id: String,
        kcal: Double,
        protein: Double,
        carbs: Double,
        fat: Double,
    ) -> DiaryLog {
        DiaryLog(
            id: id,
            mealSlot: .breakfast,
            title: "Log \(id)",
            calories: kcal,
            proteinG: protein,
            carbsG: carbs,
            fatG: fat,
        )
    }

    @Test func sumsTwoLogsMapsGoalAndMetadata() {
        let snapshot = DiaryDaySnapshot(
            date: DiaryDeleteTestFixture.today,
            logs: [
                log("a", kcal: 500, protein: 20, carbs: 50, fat: 10),
                log("b", kcal: 1060, protein: 72, carbs: 100, fat: 38),
            ],
            goal: canonicalGoal,
        )

        let summary = WidgetDaySummary(
            snapshot: snapshot,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )

        #expect(
            summary.eaten ==
                WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
        )
        #expect(
            summary.target ==
                WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
        )
        #expect(summary.date == DiaryDeleteTestFixture.today.formatted)
        #expect(summary.version == WidgetDaySummary.schemaVersion)
        #expect(summary.generatedAt == WidgetTestSupport.fixedGeneratedAt)
    }

    @Test func emptyLogsProduceZeroEaten() {
        let snapshot = DiaryDaySnapshot(
            date: DiaryDeleteTestFixture.today,
            logs: [],
            goal: canonicalGoal,
        )

        let summary = WidgetDaySummary(
            snapshot: snapshot,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )

        #expect(
            summary.eaten ==
                WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
        )
        #expect(summary.target.kcal == 2200)
    }

    @Test func zeroGoalsPreserved() {
        let snapshot = DiaryDaySnapshot(
            date: DiaryDeleteTestFixture.today,
            logs: [log("a", kcal: 600, protein: 30, carbs: 60, fat: 20)],
            goal: DiaryGoalTargets(),
        )

        let summary = WidgetDaySummary(
            snapshot: snapshot,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )

        #expect(
            summary.target ==
                WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 0, fatG: 0),
        )
    }

    @Test func sanitizationClampsInvalidFieldsPerFieldAndKeepsValidFields() {
        // The bad log has one valid field (protein 10): per-field sanitization
        // keeps it, so protein totals 30 + 10 = 40 while the invalid kcal,
        // carbs and fat contribute 0. A drop-the-whole-log implementation
        // would produce protein 30 instead.
        let bad = log("bad", kcal: -100, protein: 10, carbs: -5, fat: .infinity)
        let normal = log("normal", kcal: 600, protein: 30, carbs: 60, fat: 20)
        let snapshot = DiaryDaySnapshot(
            date: DiaryDeleteTestFixture.today,
            logs: [bad, normal],
            goal: canonicalGoal,
        )

        let summary = WidgetDaySummary(
            snapshot: snapshot,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )

        #expect(
            summary.eaten ==
                WidgetDaySummary.Macros(kcal: 600, proteinG: 40, carbsG: 60, fatG: 20),
        )
    }

    @Test func goalSanitizationClampsPerField() {
        let snapshot = DiaryDaySnapshot(
            date: DiaryDeleteTestFixture.today,
            logs: [log("a", kcal: 600, protein: 30, carbs: 60, fat: 20)],
            goal: DiaryGoalTargets(
                calorieTarget: -2200,
                proteinTargetG: .infinity,
                carbsTargetG: 250,
                fatTargetG: 70,
            ),
        )

        let summary = WidgetDaySummary(
            snapshot: snapshot,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )

        #expect(
            summary.target ==
                WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 250, fatG: 70),
        )
    }

    @Test func snapshotDateIsUsedNotCallerToday() {
        let snapshot = DiaryDaySnapshot(
            date: DiaryDeleteTestFixture.history,
            logs: [log("a", kcal: 600, protein: 30, carbs: 60, fat: 20)],
            goal: canonicalGoal,
        )

        let summary = WidgetDaySummary(
            snapshot: snapshot,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )

        #expect(summary.date == DiaryDeleteTestFixture.history.formatted)
        #expect(summary.date != DiaryDeleteTestFixture.today.formatted)
    }
}
