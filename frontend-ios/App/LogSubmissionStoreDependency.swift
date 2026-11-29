import ComposableArchitecture
import Foundation

/// Dependency seam for the FROZEN journal. No new writer or cache authority:
/// the value is the existing shared store, overridable in tests.
public extension DependencyValues {
    var logSubmissionStore: LogSubmissionStore {
        get { self[LogSubmissionStoreKey.self] }
        set { self[LogSubmissionStoreKey.self] = newValue }
    }
}

private enum LogSubmissionStoreKey: DependencyKey {
    /// Resolve actor-owned state on access, never in a nonisolated static initializer.
    static var liveValue: LogSubmissionStore {
        MainActor.assumeIsolated { .shared }
    }

    static var testValue: LogSubmissionStore {
        liveValue
    }
}
