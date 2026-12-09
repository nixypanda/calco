import ComposableArchitecture
import Foundation

/// Launch-environment switch for neighbour diary-day prefetching.
///
/// Manual QA and production keep the default (on); UI-test app launches set
/// `CALCO_DIARY_PREFETCH=0` so exact GET counts stay deterministic.
public struct DiaryPrefetch: Sendable {
    public static let environmentKey = "CALCO_DIARY_PREFETCH"

    public var isEnabled: Bool

    public init(isEnabled: Bool) {
        self.isEnabled = isEnabled
    }

    /// Exactly "0" disables; absent, "1", "true", anything else keeps the default on.
    public static func isEnabled(environment: [String: String]) -> Bool {
        environment[environmentKey] != "0"
    }
}

public extension DependencyValues {
    var diaryPrefetch: DiaryPrefetch {
        get { self[DiaryPrefetchKey.self] }
        set { self[DiaryPrefetchKey.self] = newValue }
    }
}

private enum DiaryPrefetchKey: DependencyKey {
    /// Unconditional ProcessInfo read: not behind #if CALCO_E2E, so the switch
    /// works in Debug, Release and hosted unit tests.
    static let liveValue = DiaryPrefetch(
        isEnabled: DiaryPrefetch.isEnabled(environment: ProcessInfo.processInfo.environment),
    )
    static let testValue = DiaryPrefetch(isEnabled: false)
}
