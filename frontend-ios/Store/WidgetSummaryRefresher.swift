import Foundation
import UIKit
import WidgetKit

actor WidgetSummaryRefresher {
    static let shared = WidgetSummaryRefresher(
        store: WidgetSummaryStore(appGroup: WidgetSummaryStore.appGroupFromInfoPlist()),
        reload: { WidgetCenter.shared.reloadTimelines(ofKind: CalCoWidgetKind.daySummary) },
    )

    private let store: WidgetSummaryStore?
    private let reload: @Sendable () -> Void
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let beginBackgroundTask: @Sendable () async -> @Sendable () -> Void

    private var inFlight: Task<Void, Never>?
    private var token: UInt64 = 0

    init(
        store: WidgetSummaryStore?,
        reload: @escaping @Sendable () -> Void,
        now: @escaping @Sendable () -> Date = { Date() },
        log: @escaping @Sendable (String) -> Void = { NSLog("%@", "[CalCo][Widget] \($0)") },
        beginBackgroundTask: @escaping @Sendable () async -> @Sendable () -> Void = {
            let box = BackgroundTaskBox()
            await MainActor.run {
                let taskID = UIApplication.shared.beginBackgroundTask(
                    withName: "dev.calco.widget.refresh",
                    expirationHandler: {
                        Task { @MainActor in box.end() }
                    },
                )
                box.setTaskID(taskID)
            }
            return {
                Task { @MainActor in box.end() }
            }
        },
    ) {
        self.store = store
        self.reload = reload
        self.now = now
        self.log = log
        self.beginBackgroundTask = beginBackgroundTask
    }

    func refresh(
        today: LocalDiaryDate,
        fetch: @escaping @Sendable (LocalDiaryDate) async throws -> DiaryDaySnapshot,
        fetchWeek: @escaping @Sendable (LocalDiaryDate) async throws -> [DiaryDaySummary],
        isCurrent: @escaping @Sendable () async -> Bool,
    ) async {
        token &+= 1
        let operationToken = token
        guard let store else {
            log("refresh skipped: widget summary store unavailable")
            return
        }
        inFlight?.cancel()
        let task = Task {
            await perform(
                today: today,
                fetch: fetch,
                fetchWeek: fetchWeek,
                isCurrent: isCurrent,
                token: operationToken,
                store: store,
            )
        }
        inFlight = task
        await task.value
    }

    func clear() async {
        token &+= 1
        inFlight?.cancel()
        inFlight = nil
        guard let store else {
            log("clear skipped: widget summary store unavailable")
            return
        }
        if store.clear() {
            reload()
        }
    }

    private func perform(
        today: LocalDiaryDate,
        fetch: @escaping @Sendable (LocalDiaryDate) async throws -> DiaryDaySnapshot,
        fetchWeek: @escaping @Sendable (LocalDiaryDate) async throws -> [DiaryDaySummary],
        isCurrent: @escaping @Sendable () async -> Bool,
        token operationToken: UInt64,
        store: WidgetSummaryStore,
    ) async {
        let endBackgroundTask = await beginBackgroundTask()
        defer { endBackgroundTask() }

        // `clear()` runs on this actor, so nothing may suspend between this check and a write.
        func mayWrite() async -> Bool {
            let isCurrent = await isCurrent()
            return isCurrent && !Task.isCancelled && operationToken == token
        }

        func save(_ snapshot: DiaryDaySnapshot, pastDays: [WidgetDaySummary.Day]) {
            if store.save(WidgetDaySummary(snapshot: snapshot, pastDays: pastDays, generatedAt: now())) {
                reload()
            }
        }

        do {
            async let pendingWeek = optionalWeek(today: today, fetchWeek: fetchWeek)
            let snapshot = try await fetch(today)
            guard await mayWrite() else { return }
            // Today's numbers must not wait for the past days, which may be slow or fail.
            save(snapshot, pastDays: store.load()?.knownDays ?? [])

            guard let week = try await pendingWeek, await mayWrite() else { return }
            save(snapshot, pastDays: week.map(WidgetDaySummary.Day.init))
        } catch {
            if isUnauthorizedDiaryError(error) {
                guard await mayWrite() else { return }
                if store.clear() {
                    reload()
                }
            } else if !isCancelledDiaryError(error) {
                log("refresh failed: \(error)")
            }
        }
    }

    /// Nil when only the past days failed.
    private func optionalWeek(
        today: LocalDiaryDate,
        fetchWeek: @Sendable (LocalDiaryDate) async throws -> [DiaryDaySummary],
    ) async throws -> [DiaryDaySummary]? {
        do {
            return try await fetchWeek(today)
        } catch where !isUnauthorizedDiaryError(error) && !isCancelledDiaryError(error) {
            log("past days not refreshed: \(error)")
            return nil
        }
    }
}

/// Tracks one background-task identifier so the expiration handler and the
/// normal end closure cannot both end the same task: `end()` claims the
/// ended flag under the lock first, and only the claimer ends the task.
/// `end()` must be called on the main actor.
private final class BackgroundTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    func setTaskID(_ taskID: UIBackgroundTaskIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        self.taskID = taskID
    }

    @MainActor
    func end() {
        lock.lock()
        var claimed: UIBackgroundTaskIdentifier = .invalid
        if !ended, taskID != .invalid {
            ended = true
            claimed = taskID
        }
        lock.unlock()
        guard claimed != .invalid else { return }
        UIApplication.shared.endBackgroundTask(claimed)
    }
}
