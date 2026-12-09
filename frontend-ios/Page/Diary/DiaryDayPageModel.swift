import Foundation

/// Value description of one Diary page used by both the live List and the
/// neighbour preview, so the two renderers cannot drift.
struct DiaryDayPageModel: Equatable, Sendable {
    enum Mode: Equatable, Sendable { case live, preview }

    let date: LocalDiaryDate
    let mode: Mode
    /// nil = uncached page: render the placeholder stack.
    let day: DiaryDaySnapshot?
    let placeholderSlots: [MealSlot]
    let sections: [DiarySection]

    static func build(
        date: LocalDiaryDate,
        mode: Mode,
        day: DiaryDaySnapshot?,
        placeholderSlots: [MealSlot],
        hiddenLogIDs: Set<String> = [],
        savedLogOverrides: [String: DiaryLog] = [:],
        deletedIDs: Set<String> = [],
    ) -> DiaryDayPageModel {
        guard let day, day.date == date else {
            return DiaryDayPageModel(
                date: date,
                mode: mode,
                day: nil,
                placeholderSlots: placeholderSlots,
                sections: placeholderSlots.map { DiarySection(id: $0.rawValue, slot: $0, logs: []) },
            )
        }
        let reconciled = DiaryDayReconciler.reconcile(
            day: day,
            savedLogOverrides: savedLogOverrides,
            deletedIDs: deletedIDs,
            hiddenLogIDs: hiddenLogIDs,
        )
        var sections: [DiarySection] = []
        for slot in MealSlot.allCases {
            let slotLogs = reconciled.day.logs.filter { $0.mealSlot == slot }
            if reconciled.day.prefs.isEnabled(slot) || !slotLogs.isEmpty {
                sections.append(DiarySection(id: slot.rawValue, slot: slot, logs: slotLogs))
            }
        }
        let unslotted = reconciled.day.logs.filter { $0.mealSlot == nil }
        if !unslotted.isEmpty {
            sections.append(DiarySection(id: "unslotted", slot: nil, logs: unslotted))
        }
        return DiaryDayPageModel(
            date: date,
            mode: mode,
            day: reconciled.day,
            placeholderSlots: placeholderSlots,
            sections: sections,
        )
    }

    /// nil for preview rows, so a preview can never emit a diary.* row id.
    func logIdentifier(for logID: String) -> String? {
        mode == .live ? "diary.log.\(logID)" : nil
    }
}
