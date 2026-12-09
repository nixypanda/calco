@testable import CalCo
import XCTest

@MainActor
final class DiaryLatestTests: XCTestCase {
    private let generation: UInt64 = 42
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let otherDate = LocalDiaryDate(year: 2026, month: 11, day: 15)

    private func log(id: String, date: LocalDiaryDate) -> FoodLog {
        FoodLog(
            id: id, logDate: date, mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
    }

    private func diaryLog() -> DiaryLog {
        DiaryLog(
            id: "log-1", mealSlot: .breakfast, title: "Oats",
            quantity: NutritionQuantity(amount: "100", unit: "g"), notes: nil,
        )
    }

    private func refreshCount(_ plan: DiaryMutationFanoutPlan) -> Int {
        plan.actions.filter { action in
            if case .diary(.refresh) = action {
                return true
            }
            return false
        }.count
    }

    /// Every mutation source invalidates latest suggestions; only a mutation
    /// touching the visible date also refreshes it (exactly once).
    func testMutationFanoutInvalidatesLatestAndRefreshesOnlyVisibleDate() throws {
        let cases: [(delivery: DiaryMutationDelivery, affected: [LocalDiaryDate], refreshes: Bool)] = [
            (
                DiaryMutationDelivery(
                    generation: generation,
                    logs: [log(id: "log-1", date: otherDate), log(id: "log-2", date: date)],
                ),
                [otherDate, date], true,
            ),
            (
                DiaryMutationDelivery(
                    generation: generation,
                    logs: [log(id: "log-nonvisible", date: otherDate)],
                ),
                [otherDate], false,
            ),
            (
                DiaryMutationDelivery(
                    generation: generation,
                    editor: .saved(
                        originalID: "log-1", date: date, log: diaryLog(),
                        notice: DiaryMutationNotice(kind: .saved, title: "Oats"),
                    ),
                ),
                [date], true,
            ),
            (
                DiaryMutationDelivery(
                    generation: generation,
                    editor: .saved(
                        originalID: "log-1", date: otherDate, log: diaryLog(),
                        notice: DiaryMutationNotice(kind: .saved, title: "Oats"),
                    ),
                ),
                [otherDate], false,
            ),
            (
                DiaryMutationDelivery(
                    generation: generation,
                    editor: .deleted(
                        id: "log-1", date: otherDate,
                        notice: DiaryMutationNotice(kind: .deleted, title: "Oats"),
                    ),
                ),
                [otherDate], false,
            ),
        ]
        for entry in cases {
            let plan = try XCTUnwrap(DiaryMutationFanoutPlan.make(
                delivery: entry.delivery, visibleDate: date, sessionGeneration: generation,
            ))
            XCTAssertTrue(plan.invalidatesLatestSuggestions)
            XCTAssertEqual(plan.refreshesVisibleDate, entry.refreshes)
            XCTAssertEqual(plan.affectedDates, entry.affected)
            XCTAssertEqual(refreshCount(plan), entry.refreshes ? 1 : 0)
        }
    }
}
