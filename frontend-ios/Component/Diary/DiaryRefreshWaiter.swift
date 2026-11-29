import Foundation
import Synchronization

/// Coordinates how long a user-initiated diary pull-to-refresh stays visible.
///
/// SwiftUI can cancel a `.refreshable` caller task while the refresh is still
/// active. Awaiting `StoreTask.finish()` from that task would propagate the
/// cancellation into the authoritative read, so the caller discards the store
/// task and waits here instead. This toolchain's `AsyncStream` ends iteration
/// on caller cancellation, so the wait uses a checked continuation, which
/// stays suspended until the read settles. Only the plain `UUID` identity
/// travels through the reducer action; the exclusive continuation never
/// enters reducer state. Settlement removes the waiter exactly once and does
/// not cancel the read.
public final class DiaryRefreshWaiter: Sendable {
    public static let shared = DiaryRefreshWaiter()

    private enum Waiter {
        case pending
        case waiting(CheckedContinuation<Void, Never>)

        func resumeIfWaiting() {
            if case let .waiting(continuation) = self {
                continuation.resume()
            }
        }
    }

    private let state = Mutex<[UUID: Waiter]>([:])

    private init() {}

    /// Registers `id` before the pull action is sent so a fast completion
    /// cannot be missed. Any surviving waiter under the same identity is
    /// released before replacement, so no continuation is stranded or resumed
    /// twice.
    public func register(id: UUID) {
        state.withLock { waiters in
            waiters.removeValue(forKey: id)?.resumeIfWaiting()
            waiters[id] = .pending
        }
    }

    /// Installs the observer's continuation, or resumes it immediately when
    /// the read already settled before the observer began waiting.
    public func install(id: UUID, continuation: CheckedContinuation<Void, Never>) {
        let resumeNow = state.withLock { waiters -> Bool in
            guard let waiter = waiters[id] else { return true }
            waiters[id] = .waiting(continuation)
            return false
        }
        if resumeNow {
            continuation.resume()
        }
    }

    /// Suspends until `settle(id:)` is called. Checked continuations do not
    /// react to caller cancellation, which keeps the indicator tied to the
    /// read for as long as `.refreshable` remains active.
    public func wait(id: UUID) async {
        await withCheckedContinuation { continuation in
            install(id: id, continuation: continuation)
        }
    }

    /// Releases `id` and resumes its observer, if any. Idempotent and safe for
    /// an unknown id. Called by the read effect on success, failure and
    /// cancellation; the read's own lifecycle is never changed here.
    public func settle(id: UUID) {
        let waiter = state.withLock { $0.removeValue(forKey: id) }
        waiter?.resumeIfWaiting()
    }

    /// Observer-side teardown when the waiting task ends. Only the
    /// registration is released; the read keeps running and is never
    /// cancelled. Safe to call after `settle` (it is then a no-op).
    public func abandon(id: UUID) {
        settle(id: id)
    }
}
