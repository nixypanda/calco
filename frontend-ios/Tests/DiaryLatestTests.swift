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

    func testMutationInvalidatesAllDatesAndRefreshesVisibleOnce() throws {
        let delivery = DiaryMutationDelivery(
            generation: generation,
            drafts: [],
            logs: [log(id: "log-1", date: otherDate), log(id: "log-2", date: date)],
        )
        let plan = try XCTUnwrap(DiaryMutationFanoutPlan.make(
            delivery: delivery,
            visibleDate: date,
            sessionGeneration: generation,
        ))

        XCTAssertEqual(delivery.affectedDates, [otherDate, date])
        XCTAssertTrue(plan.invalidatesLatestSuggestions)
        XCTAssertTrue(plan.refreshesVisibleDate)
        XCTAssertEqual(plan.actions.filter { action in
            if case .diary(.refresh) = action {
                return true
            }
            return false
        }.count, 1)
    }

    func testNonVisibleMutationInvalidatesWithoutFetch() throws {
        let delivery = DiaryMutationDelivery(
            generation: generation,
            logs: [log(id: "log-nonvisible", date: otherDate)],
        )
        let plan = try XCTUnwrap(DiaryMutationFanoutPlan.make(
            delivery: delivery, visibleDate: date, sessionGeneration: generation,
        ))

        XCTAssertEqual(delivery.affectedDates, [otherDate])
        XCTAssertEqual(delivery.logs.map(\.id), ["log-nonvisible"])
        XCTAssertTrue(plan.invalidatesLatestSuggestions)
        XCTAssertFalse(plan.refreshesVisibleDate)
        XCTAssertFalse(plan.actions.contains { action in
            if case .diary(.refresh) = action {
                return true
            }
            return false
        })
    }

    private func diaryLog(id: String = "log-1") -> DiaryLog {
        DiaryLog(
            id: id,
            mealSlot: .breakfast,
            title: "Oats",
            quantity: NutritionQuantity(amount: "100", unit: "g"),
            notes: nil,
        )
    }

    func testEditorSaveVisibleInvalidatesLatestAndRefreshesOnce() throws {
        let delivery = DiaryMutationDelivery(
            generation: generation,
            editor: .saved(
                originalID: "log-1",
                date: date,
                log: diaryLog(),
                notice: DiaryMutationNotice(kind: .saved, title: "Oats"),
            ),
        )
        let plan = try XCTUnwrap(DiaryMutationFanoutPlan.make(
            delivery: delivery, visibleDate: date, sessionGeneration: generation,
        ))

        XCTAssertTrue(plan.invalidatesLatestSuggestions)
        XCTAssertTrue(plan.refreshesVisibleDate)
        XCTAssertEqual(plan.actions.filter { action in
            if case .diary(.refresh) = action {
                return true
            }
            return false
        }.count, 1)
    }

    func testEditorSaveNonVisibleInvalidatesLatestWithoutFetch() throws {
        let delivery = DiaryMutationDelivery(
            generation: generation,
            editor: .saved(
                originalID: "log-1",
                date: otherDate,
                log: diaryLog(),
                notice: DiaryMutationNotice(kind: .saved, title: "Oats"),
            ),
        )
        let plan = try XCTUnwrap(DiaryMutationFanoutPlan.make(
            delivery: delivery, visibleDate: date, sessionGeneration: generation,
        ))

        XCTAssertTrue(plan.invalidatesLatestSuggestions)
        XCTAssertFalse(plan.refreshesVisibleDate)
        XCTAssertFalse(plan.actions.contains { action in
            if case .diary(.refresh) = action {
                return true
            }
            return false
        })
        XCTAssertEqual(plan.affectedDates, [otherDate])
    }

    func testEditorDeleteNonVisibleInvalidatesLatestWithoutFetch() throws {
        let delivery = DiaryMutationDelivery(
            generation: generation,
            editor: .deleted(
                id: "log-1",
                date: otherDate,
                notice: DiaryMutationNotice(kind: .deleted, title: "Oats"),
            ),
        )
        let plan = try XCTUnwrap(DiaryMutationFanoutPlan.make(
            delivery: delivery, visibleDate: date, sessionGeneration: generation,
        ))

        XCTAssertTrue(plan.invalidatesLatestSuggestions)
        XCTAssertFalse(plan.refreshesVisibleDate)
        XCTAssertFalse(plan.actions.contains { action in
            if case .diary(.refresh) = action {
                return true
            }
            return false
        })
        XCTAssertEqual(plan.affectedDates, [otherDate])
    }
}
