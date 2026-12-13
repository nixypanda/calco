@testable import CalCo
import ComposableArchitecture
import Foundation

enum WidgetEvent: Equatable, Sendable {
    case refresh(LocalDiaryDate, UInt64)
    case clear
}

enum WidgetTestSupport {
    static let fixedGeneratedAt = Date(timeIntervalSince1970: 1_700_000_000)

    static var today: LocalDiaryDate {
        DiaryDeleteTestFixture.today
    }

    static var history: LocalDiaryDate {
        DiaryDeleteTestFixture.history
    }

    static var generation: UInt64 {
        DiaryDeleteTestFixture.generation
    }

    static var account: String {
        DiaryDeleteTestFixture.account
    }

    static func recorder() -> (events: LockIsolated<[WidgetEvent]>, client: WidgetSummaryClient) {
        let events = LockIsolated<[WidgetEvent]>([])
        let client = WidgetSummaryClient(
            refresh: { date, generation in events.withValue { $0.append(.refresh(date, generation)) } },
            clear: { events.withValue { $0.append(.clear) } },
        )
        return (events, client)
    }

    static func makeSuite() -> (name: String, defaults: UserDefaults) {
        let name = "WidgetTests.\(UUID().uuidString)"
        return (name, UserDefaults(suiteName: name)!)
    }

    static func removeSuite(_ name: String) {
        UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
    }

    static func summary(
        version: Int = WidgetDaySummary.schemaVersion,
        date: String = DiaryDeleteTestFixture.today.formatted,
        generatedAt: Date = fixedGeneratedAt,
        eaten: WidgetDaySummary.Macros,
        target: WidgetDaySummary.Macros,
    ) -> WidgetDaySummary {
        WidgetDaySummary(version: version, date: date, generatedAt: generatedAt, eaten: eaten, target: target)
    }

    static func canonicalSummary(
        version: Int = WidgetDaySummary.schemaVersion,
        date: String = DiaryDeleteTestFixture.today.formatted,
        generatedAt: Date = fixedGeneratedAt,
    ) -> WidgetDaySummary {
        summary(
            version: version,
            date: date,
            generatedAt: generatedAt,
            eaten: WidgetDaySummary.Macros(kcal: 1560, proteinG: 92, carbsG: 150, fatG: 48),
            target: WidgetDaySummary.Macros(kcal: 2200, proteinG: 140, carbsG: 250, fatG: 70),
        )
    }

    static func foodLog(id: String = "log-1", date: LocalDiaryDate) -> FoodLog {
        FoodLog(
            id: id,
            logDate: date,
            mealSlot: .breakfast,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            quantity: NutritionQuantity(amount: "100", unit: "g"),
        )
    }

    static func sessionClient(handled: LockIsolated<[UInt64?]>? = nil) -> SessionClient {
        SessionClient(
            restore: { .signedOut(.signedOut) },
            start: { .signedOut(.signedOut) },
            signIn: { _, _, _ in .failed(.invalidCredentials) },
            signOut: { .completed },
            returnToLogin: {},
            handleUnauthorized: { generation, _ in
                handled?.withValue { $0.append(generation) }
                return false
            },
            dismissUnsupportedAccount: {},
            snapshot: { SessionSnapshot(phase: .idle, generation: 0) },
            events: { AsyncStream { $0.finish() } },
        )
    }

    static var stubDiaryClient: DiaryEntries.Client {
        DiaryEntries.Client(fetchDay: { date, _ in DiaryDaySnapshot(date: date) })
    }

    static var stubSearchHistoryClient: SearchHistoryClient {
        SearchHistoryClient(
            recentItems: { _, _, _ in [] },
            categorySuggestions: { _, _ in [] },
        )
    }

    static func date(from diaryDate: LocalDiaryDate) -> Date {
        Calendar.current.date(from: DateComponents(
            year: diaryDate.year, month: diaryDate.month, day: diaryDate.day,
        ))!
    }
}
