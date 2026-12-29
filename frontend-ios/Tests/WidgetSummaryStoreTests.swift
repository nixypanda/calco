@testable import CalCo
import Foundation
import Testing

final class WidgetSummaryStoreTests {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: WidgetSummaryStore!

    init() {
        let suite = WidgetTestSupport.makeSuite()
        suiteName = suite.name
        defaults = suite.defaults
        store = WidgetSummaryStore(defaults: suite.defaults)
    }

    deinit {
        if let suiteName {
            WidgetTestSupport.removeSuite(suiteName)
        }
        suiteName = nil
        defaults = nil
        store = nil
    }

    private func reopenedStore() -> WidgetSummaryStore {
        WidgetSummaryStore(defaults: UserDefaults(suiteName: suiteName)!)
    }

    private func putRaw(_ string: String) {
        defaults.set(Data(string.utf8), forKey: WidgetSummaryStore.key)
    }

    @Test func roundTripAcrossInstances() {
        let summary = WidgetTestSupport.canonicalSummary()
        #expect(store.save(summary))
        #expect(reopenedStore().load() == summary)
        #expect(store.load() == summary)
    }

    @Test func snapshotSavedBeforePastDaysExistedStillLoads() throws {
        var json = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(WidgetTestSupport.canonicalSummary()),
        ) as? [String: Any])
        json["pastDays"] = nil
        try defaults.set(JSONSerialization.data(withJSONObject: json), forKey: WidgetSummaryStore.key)
        #expect(store.load() == WidgetTestSupport.canonicalSummary())
    }

    @Test func changedPastDaysAreSaved() {
        let summary = WidgetTestSupport.canonicalSummary()
        #expect(store.save(summary))
        #expect(store.save(WidgetDaySummary(
            version: summary.version,
            date: summary.date,
            generatedAt: summary.generatedAt,
            eaten: summary.eaten,
            target: summary.target,
            pastDays: [WidgetDaySummary.Day(date: "2026-12-02", kcal: 1900)],
        )))
    }

    @Test func saveNewReturnsTrue() {
        #expect(store.save(WidgetTestSupport.canonicalSummary()))
        #expect(store.load() != nil)
    }

    @Test func saveIdenticalReturnsFalse() {
        let summary = WidgetTestSupport.canonicalSummary()
        #expect(store.save(summary))
        #expect(!store.save(summary))
        #expect(store.load() == summary)
    }

    @Test func saveSameTotalsNewerGeneratedAtReturnsFalseAndKeepsStoredGeneratedAt() {
        let first = WidgetTestSupport.canonicalSummary(
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )
        let refreshed = WidgetTestSupport.canonicalSummary(
            generatedAt: WidgetTestSupport.fixedGeneratedAt.addingTimeInterval(3600),
        )
        #expect(store.save(first))
        #expect(!store.save(refreshed), "Change detection must ignore generatedAt")
        #expect(
            store.load()?.generatedAt ==
                WidgetTestSupport.fixedGeneratedAt,
            "A no-op save must not rewrite the stored generatedAt",
        )
        #expect(store.load() == first)
    }

    @Test func saveChangedTotalsReturnsTrue() {
        #expect(store.save(WidgetTestSupport.canonicalSummary()))
        var changed = WidgetTestSupport.canonicalSummary()
        changed = WidgetDaySummary(
            version: changed.version,
            date: changed.date,
            generatedAt: changed.generatedAt.addingTimeInterval(60),
            eaten: WidgetDaySummary.Macros(kcal: 1700, proteinG: 92, carbsG: 150, fatG: 48),
            target: changed.target,
        )
        #expect(store.save(changed))
        #expect(store.load() == changed)
    }

    @Test func loadEmptyReturnsNil() {
        #expect(store.load() == nil)
    }

    @Test func clearReturnsTrueThenLoadsNil() {
        #expect(store.save(WidgetTestSupport.canonicalSummary()))
        #expect(store.clear())
        #expect(store.load() == nil)
        #expect(reopenedStore().load() == nil)
    }

    @Test func clearEmptyReturnsFalse() {
        #expect(!store.clear())
        #expect(!reopenedStore().clear())
    }

    @Test func clearCorruptReturnsTrue() {
        putRaw("not-json")
        #expect(store.clear())
        #expect(store.load() == nil)
        #expect(!store.clear())
    }

    @Test func corruptJSONLoadsNilThenSaveWorks() {
        let summary = WidgetTestSupport.canonicalSummary()
        for raw in ["not-json", "{}", "[1,2,3]"] {
            putRaw(raw)
            #expect(store.load() == nil, "corrupt payload: \(raw)")
            #expect(store.save(summary), "save after corrupt payload: \(raw)")
            #expect(store.load() == summary)
            #expect(store.clear())
        }
    }

    @Test func saveSanitizesNegativeAndNonFiniteValues() {
        let dirty = WidgetDaySummary(
            version: WidgetDaySummary.schemaVersion,
            date: DiaryDeleteTestFixture.today.formatted,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
            eaten: WidgetDaySummary.Macros(kcal: -5, proteinG: .nan, carbsG: 150, fatG: 48),
            target: WidgetTestSupport.canonicalSummary().target,
        )

        #expect(store.save(dirty))
        #expect(
            store.load()?.eaten ==
                WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 150, fatG: 48),
        )
        #expect(store.load()?.target == WidgetTestSupport.canonicalSummary().target)
    }

    @Test func saveDateChangeReturnsTrue() {
        let first = WidgetTestSupport.canonicalSummary()
        let moved = WidgetTestSupport.canonicalSummary(
            date: DiaryDeleteTestFixture.history.formatted,
        )

        #expect(store.save(first))
        #expect(store.save(moved), "Same totals on a different date are a change")
        #expect(store.load() == moved)
    }

    @Test func nilAppGroupInitReturnsNil() {
        #expect(WidgetSummaryStore(appGroup: nil) == nil)
    }

    @Test func versionTwoJSONLoadsNil() throws {
        let versionTwo = WidgetTestSupport.canonicalSummary(version: 2)
        let data = try JSONEncoder().encode(versionTwo)
        defaults.set(data, forKey: WidgetSummaryStore.key)
        #expect(store.load() == nil, "The store must filter non-current schema versions")
    }
}
