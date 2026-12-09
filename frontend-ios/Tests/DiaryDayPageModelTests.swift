@testable import CalCo
import XCTest

final class DiaryDayPageModelTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 8)
    private var history: LocalDiaryDate {
        today.addingDays(-1)
    }

    private func log(_ id: String, _ slot: MealSlot?, _ title: String, _ kcal: Double) -> DiaryLog {
        DiaryLog(
            id: id,
            mealSlot: slot,
            title: title,
            calories: kcal,
            proteinG: 1,
            carbsG: 2,
            fatG: 3,
        )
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

    private var day: DiaryDaySnapshot {
        DiaryDaySnapshot(
            date: history,
            logs: [logA, logB, logC, logU],
            goal: DiaryGoalTargets(
                calorieTarget: 2000,
                proteinTargetG: 150,
                carbsTargetG: 250,
                fatTargetG: 70,
            ),
            prefs: DiaryPrefs(enabledSlots: [.breakfast, .lunch]),
        )
    }

    private func sectionIDs(_ model: DiaryDayPageModel) -> [String] {
        model.sections.map(\.id)
    }

    private func sectionCounts(_ model: DiaryDayPageModel) -> [Int] {
        model.sections.map(\.logs.count)
    }

    /// B1
    func testBuildB1PreviewFromDayKeepsEnabledAndNonEmptySections() {
        let model = DiaryDayPageModel.build(date: history, mode: .preview, day: day, placeholderSlots: [])
        XCTAssertNotNil(model.day)
        XCTAssertEqual(sectionIDs(model), ["breakfast", "lunch", "dinner", "unslotted"])
        XCTAssertEqual(sectionCounts(model), [1, 1, 1, 1])
        XCTAssertFalse(sectionIDs(model).contains("snack"))
        XCTAssertFalse(sectionIDs(model).contains("late_night_snack"))
    }

    /// B2
    func testBuildB2UncachedUsesPlaceholderSlots() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: nil, placeholderSlots: [.breakfast, .dinner],
        )
        XCTAssertNil(model.day)
        XCTAssertEqual(sectionIDs(model), ["breakfast", "dinner"])
        XCTAssertEqual(model.sections.count, model.placeholderSlots.count)
        XCTAssertEqual(model.sections.count, 2)
        for section in model.sections {
            XCTAssertEqual(section.logs, [])
        }
    }

    /// B3
    func testBuildB3HiddenDinnerLogDropsDisabledDinnerSection() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [], hiddenLogIDs: ["log-c"],
        )
        XCTAssertEqual(sectionIDs(model), ["breakfast", "lunch", "unslotted"])
        XCTAssertFalse(model.sections.contains { $0.logs.contains { $0.id == "log-c" } })
    }

    /// B4
    func testBuildB4HiddenUnslottedLogDropsUnslottedSection() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [], hiddenLogIDs: ["log-u"],
        )
        XCTAssertEqual(sectionIDs(model), ["breakfast", "lunch", "dinner"])
    }

    /// B5
    func testBuildB5SavedOverrideWinsAndIsKept() {
        let savedA = DiaryLog(
            id: "log-a", mealSlot: .breakfast, title: "A saved", calories: 150,
            proteinG: 1, carbsG: 2, fatG: 3,
        )
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [],
            savedLogOverrides: ["log-a": savedA],
        )
        let breakfast = model.sections.first { $0.id == "breakfast" }
        XCTAssertEqual(breakfast?.logs, [savedA])
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: ["log-a": savedA], deletedIDs: [], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.savedLogOverrides, ["log-a": savedA])
    }

    /// B6
    func testBuildB6OverrideForUnfetchedLogIsPruned() {
        let ghost = log("ghost", .lunch, "G", 1)
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [],
            savedLogOverrides: ["ghost": ghost],
        )
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: ["ghost": ghost], deletedIDs: [], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.savedLogOverrides, [:])
        XCTAssertEqual(model.day?.logs, day.logs)
    }

    /// B7
    func testBuildB7OverrideEqualToServerRowIsConsumed() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [],
            savedLogOverrides: ["log-a": logA],
        )
        let breakfast = model.sections.first { $0.id == "breakfast" }
        XCTAssertEqual(breakfast?.logs, [logA])
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: ["log-a": logA], deletedIDs: [], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.savedLogOverrides, [:])
    }

    /// B8
    func testBuildB8TombstoneHidesLogButKeepsEnabledSection() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [], deletedIDs: ["log-b"],
        )
        let lunch = model.sections.first { $0.id == "lunch" }
        XCTAssertEqual(lunch?.logs, [])
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: [:], deletedIDs: ["log-b"], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.deletedIDs, ["log-b"])
    }

    /// B9
    func testBuildB9TombstoneForUnfetchedLogIsPruned() {
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: [:], deletedIDs: ["zombie"], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.deletedIDs, [])
    }

    /// B10
    func testBuildB10TombstoneWinsDisplayButKeepsOverride() {
        let savedA = DiaryLog(
            id: "log-a", mealSlot: .breakfast, title: "A saved", calories: 150,
            proteinG: 1, carbsG: 2, fatG: 3,
        )
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: day, placeholderSlots: [],
            savedLogOverrides: ["log-a": savedA], deletedIDs: ["log-a"],
        )
        XCTAssertFalse(model.sections.contains { $0.logs.contains { $0.id == "log-a" } })
        let reconciliation = DiaryDayReconciler.reconcile(
            day: day, savedLogOverrides: ["log-a": savedA], deletedIDs: ["log-a"], hiddenLogIDs: [],
        )
        XCTAssertEqual(reconciliation.savedLogOverrides, ["log-a": savedA])
    }

    /// B11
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

    /// B12
    func testBuildB12LogIdentifierIsLiveOnly() {
        let live = DiaryDayPageModel.build(date: history, mode: .live, day: day, placeholderSlots: [])
        let preview = DiaryDayPageModel.build(date: history, mode: .preview, day: day, placeholderSlots: [])
        XCTAssertEqual(live.logIdentifier(for: "log-a"), "diary.log.log-a")
        XCTAssertNil(preview.logIdentifier(for: "log-a"))
    }

    /// B13
    func testBuildB13GoalAndPrefsAreNotRewritten() {
        let model = DiaryDayPageModel.build(date: history, mode: .preview, day: day, placeholderSlots: [])
        XCTAssertEqual(model.day?.goal, day.goal)
        XCTAssertEqual(model.day?.prefs, day.prefs)
    }

    /// B14
    func testBuildB14AllPlaceholderSlotsInAllCasesOrder() {
        let model = DiaryDayPageModel.build(
            date: history, mode: .preview, day: nil, placeholderSlots: MealSlot.allCases,
        )
        XCTAssertEqual(model.sections.count, 5)
        XCTAssertEqual(sectionIDs(model), MealSlot.allCases.map(\.rawValue))
    }
}
