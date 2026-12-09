import Foundation

struct DiaryDayReconciliation: Equatable, Sendable {
    let day: DiaryDaySnapshot
    let savedLogOverrides: [String: DiaryLog]
    let deletedIDs: Set<String>
}

enum DiaryDayReconciler {
    /// The one shared helper. DiaryEntries.diaryReceived passes
    /// hiddenLogIDs: [] and writes both returned maps back.
    static func reconcile(
        day: DiaryDaySnapshot,
        savedLogOverrides: [String: DiaryLog],
        deletedIDs: Set<String>,
        hiddenLogIDs: Set<String>,
    ) -> DiaryDayReconciliation {
        let fetchedIDs = Set(day.logs.map(\.id))
        var overrides = savedLogOverrides.filter { fetchedIDs.contains($0.key) }
        let tombstones = deletedIDs
        let stillStale = tombstones.intersection(fetchedIDs)
        let resolvedLogs = day.logs
            .filter { !tombstones.contains($0.id) && !hiddenLogIDs.contains($0.id) }
            .map { row -> DiaryLog in
                guard let saved = overrides[row.id] else { return row }
                if saved == row {
                    overrides.removeValue(forKey: row.id)
                    return row
                }
                return saved
            }
        return DiaryDayReconciliation(
            day: DiaryDaySnapshot(
                date: day.date,
                logs: resolvedLogs,
                goal: day.goal,
                prefs: day.prefs,
            ),
            savedLogOverrides: overrides,
            deletedIDs: stillStale,
        )
    }
}
