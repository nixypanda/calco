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
        isCurrent: @escaping @Sendable () async -> Bool,
    ) async {
        token &+= 1
        let operationToken = token
        guard let store else {
            log("refresh skipped: widget summary store unavailable")
            return
        }
        inFlight?.cancel()
        let reload = reload
        let now = now
        let log = log
        let beginBackgroundTask = beginBackgroundTask
        let isTokenCurrent: @Sendable (UInt64) async -> Bool = { [self] candidate in
            await self.isTokenCurrent(candidate)
        }
        let task = Task {
            await Self.perform(
                today: today,
                fetch: fetch,
                isCurrent: isCurrent,
                token: operationToken,
                isTokenCurrent: isTokenCurrent,
                store: store,
                reload: reload,
                now: now,
                log: log,
                beginBackgroundTask: beginBackgroundTask,
            )
        }
        inFlight = task
        await task.value
    }

    private func isTokenCurrent(_ candidate: UInt64) -> Bool {
        candidate == token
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

    static func perform(
        today: LocalDiaryDate,
        fetch: @escaping @Sendable (LocalDiaryDate) async throws -> DiaryDaySnapshot,
        isCurrent: @escaping @Sendable () async -> Bool,
        token: UInt64,
        isTokenCurrent: @escaping @Sendable (UInt64) async -> Bool,
        store: WidgetSummaryStore,
        reload: @escaping @Sendable () -> Void,
        now: @escaping @Sendable () -> Date,
        log: @escaping @Sendable (String) -> Void,
        beginBackgroundTask: @escaping @Sendable () async -> @Sendable () -> Void,
    ) async {
        let endBackgroundTask = await beginBackgroundTask()
        defer { endBackgroundTask() }

        let snapshot: DiaryDaySnapshot
        do {
            snapshot = try await fetch(today)
        } catch {
            if isUnauthorizedDiaryError(error) {
                guard !Task.isCancelled, await isTokenCurrent(token), await isCurrent() else { return }
                guard !Task.isCancelled, await isTokenCurrent(token) else { return }
                if store.clear() {
                    reload()
                }
            } else if !isCancelledDiaryError(error) {
                log("refresh failed: \(error)")
            }
            return
        }

        guard !Task.isCancelled, await isTokenCurrent(token) else { return }
        guard await isCurrent() else { return }
        guard !Task.isCancelled, await isTokenCurrent(token) else { return }
        let summary = WidgetDaySummary(snapshot: snapshot, generatedAt: now())
        if store.save(summary) {
            reload()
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
