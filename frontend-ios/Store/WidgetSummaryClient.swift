import ComposableArchitecture
import Foundation

public struct WidgetSummaryClient: Sendable {
    public var refresh: @Sendable (_ today: LocalDiaryDate, _ generation: UInt64) async -> Void
    public var clear: @Sendable () async -> Void

    public init(
        refresh: @escaping @Sendable (_ today: LocalDiaryDate, _ generation: UInt64) async -> Void,
        clear: @escaping @Sendable () async -> Void,
    ) {
        self.refresh = refresh
        self.clear = clear
    }

    static func live(
        refresher: WidgetSummaryRefresher,
        fetch: @escaping @Sendable (LocalDiaryDate) async throws -> DiaryDaySnapshot,
        fetchWeek: @escaping @Sendable (LocalDiaryDate) async throws -> [DiaryDaySummary],
        isCurrentGeneration: @escaping @Sendable (UInt64) async -> Bool,
    ) -> WidgetSummaryClient {
        WidgetSummaryClient(
            refresh: { today, generation in
                await refresher.refresh(
                    today: today,
                    fetch: fetch,
                    fetchWeek: fetchWeek,
                    isCurrent: { await isCurrentGeneration(generation) },
                )
            },
            clear: { await refresher.clear() },
        )
    }
}

private enum WidgetSummaryClientKey: DependencyKey {
    static let liveValue = WidgetSummaryClient(
        refresh: { _, _ in },
        clear: {},
    )

    static let testValue = WidgetSummaryClient(
        refresh: { _, _ in },
        clear: {},
    )
}

public extension DependencyValues {
    var widgetSummaryClient: WidgetSummaryClient {
        get { self[WidgetSummaryClientKey.self] }
        set { self[WidgetSummaryClientKey.self] = newValue }
    }
}
