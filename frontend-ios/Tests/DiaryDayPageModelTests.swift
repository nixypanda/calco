@testable import CalCo
import XCTest

final class DiaryDayPageModelTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 8)
    private var history: LocalDiaryDate {
        today.addingDays(-1)
    }

    private func log(_ id: String, _ slot: MealSlot?, _ title: String, _ kcal: Double) -> DiaryLog {
        DiaryLog(id: id, mealSlot: slot, title: title, calories: kcal, proteinG: 1, carbsG: 2, fatG: 3)
    }

    private var logA: DiaryLog {
        log("log-a", .breakfast, "A", 100)
    }

    private var logB: DiaryLog {
        log("log-b", .lunch, "B", 200)
    }

    private var logC: DiaryLog {
        log("log-c", .dinner, "C", 300)
    }

    private var logU: DiaryLog {
        log("log-u", nil, "U", 50)
    }

    private var savedA: DiaryLog {
        DiaryLog(id: "log-a", mealSlot: .breakfast, title: "A saved", calories: 150, proteinG: 1, carbsG: 2, fatG: 3)
    }

    private var day: DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: history,
            logs: [logA, logB, logC, logU],
            goal: DiaryGoalTargets(calorieTarget: 2000, proteinTargetG: 150, carbsTargetG: 250, fatTargetG: 70),
            prefs: DiaryPrefs(enabledSlots: [.breakfast, .lunch]),
        )
    }

    private func sectionIDs(_ model: DiaryDayPageModel) -> [String] {
        model.sections.map(\.id)
    }

    func testBuildB1PreviewKeepsEnabledAndNonEmptySections() {
        let model = DiaryDayPageModel.build(date: history, mode: .preview, day: day, placeholderSlots: [])
        XCTAssertNotNil(model.day)
        // Dinner/unslotted survive via their logs even though prefs disable them;
        // empty snack/late-night sections are dropped.
        XCTAssertEqual(sectionIDs(model), ["breakfast", "lunch", "dinner", "unslotted"])
        XCTAssertEqual(model.sections.map(\.logs.count), [1, 1, 1, 1])
    }

    func testBuildB2UncachedUsesPlaceholderSlots() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: nil, placeholderSlots: [.breakfast, .dinner],
        )
        XCTAssertNil(model.day)
        XCTAssertEqual(sectionIDs(model), ["breakfast", "dinner"])
        for section in model.sections {
            XCTAssertEqual(section.logs, [])
        }
    }

    func testBuildB3HiddenLogDropsItsEmptySection() {
        let cases: [(String, [String])] = [
            ("log-c", ["breakfast", "lunch", "unslotted"]),
            ("log-u", ["breakfast", "lunch", "dinner"]),
        ]
        for (hiddenID, expected) in cases {
            let model = DiaryDayPageModel.build(
                date: history, mode: .preview, day: day, placeholderSlots: [], hiddenLogIDs: [hiddenID],
            )
            XCTAssertEqual(sectionIDs(model), expected)
        }
    }

    func testBuildB5SavedOverrideWinsAndIsKept() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [],
            savedLogOverrides: ["log-a": savedA],
        )
        XCTAssertEqual(model.sections.first { $0.id == "breakfast" }?.logs, [savedA])
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: ["log-a": savedA], deletedIDs: [], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.savedLogOverrides, ["log-a": savedA])
    }

    func testReconcilePrunesUnfetchedAndConsumedOverridesAndTombstones() {
        let ghost = log("ghost", .lunch, "G", 1)
        let cases: [([String: DiaryLog], Set<String>, [String: DiaryLog], Set<String>)] = [
            // Override for a log the server did not return is pruned.
            (["ghost": ghost], [], [:], []),
            // Override identical to the server row is consumed.
            (["log-a": logA], [], [:], []),
            // Tombstone for a log the server did not return is pruned.
            ([:], ["zombie"], [:], []),
        ]
        for (overrides, deleted, expectedOverrides, expectedDeleted) in cases {
            let model = DiaryDayPageModel.build(
                date: history, mode: .preview, day: day, placeholderSlots: [],
                savedLogOverrides: overrides, deletedIDs: deleted,
            )
            XCTAssertEqual(model.day?.logs, day.logs)
            let reconciliation = DiaryDayReconciler.reconcile(
                day: day, savedLogOverrides: overrides, deletedIDs: deleted, hiddenLogIDs: [],
            )
            XCTAssertEqual(reconciliation.savedLogOverrides, expectedOverrides)
            XCTAssertEqual(reconciliation.deletedIDs, expectedDeleted)
        }
    }

    func testBuildB8TombstoneHidesLogKeepsEnabledSectionAndOverride() {
        // Tombstoning the only lunch log keeps the enabled (now empty) section,
        // and the tombstone itself survives reconciliation.
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [], deletedIDs: ["log-b"],
        )
        XCTAssertEqual(model.sections.first { $0.id == "lunch" }?.logs, [])
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: [:], deletedIDs: ["log-b"], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.deletedIDs, ["log-b"])

        // A tombstone wins display over a saved override, but the override is kept.
        let overridden = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [],
            savedLogOverrides: ["log-a": savedA], deletedIDs: ["log-a"],
        )
        XCTAssertFalse(overridden.sections.contains { $0.logs.contains { $0.id == "log-a" } })
        let kept = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: ["log-a": savedA], deletedIDs: ["log-a"], hiddenLogIDs: [],
        )
        XCTAssertEqual(kept.savedLogOverrides, ["log-a": savedA])
    }

    func testBuildB11MismatchedSnapshotDateIsUncached() {
        let mismatched = DiaryDaySnapshot(date: today, logs: [logA])
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: mismatched, placeholderSlots: [.breakfast, .lunch],
        )
        XCTAssertNil(model.day)
        XCTAssertEqual(
            model.sections,
            [.init(id: "breakfast", slot: .breakfast, logs: []), .init(id: "lunch", slot: .lunch, logs: [])],
        )
    }
}
