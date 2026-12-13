@testable import CalCo
import XCTest

final class WidgetSummaryStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: WidgetSummaryStore!

    override func setUp() {
        super.setUp()
        let suite = WidgetTestSupport.makeSuite()
        suiteName = suite.name
        defaults = suite.defaults
        store = WidgetSummaryStore(defaults: suite.defaults)
    }

    override func tearDown() {
        if let suiteName {
            WidgetTestSupport.removeSuite(suiteName)
        }
        suiteName = nil
        defaults = nil
        store = nil
        super.tearDown()
    }

    private func reopenedStore() -> WidgetSummaryStore {
        WidgetSummaryStore(defaults: UserDefaults(suiteName: suiteName)!)
    }

    private func putRaw(_ string: String) {
        defaults.set(Data(string.utf8), forKey: WidgetSummaryStore.key)
    }

    func testRoundTripAcrossInstances() {
        let summary = WidgetTestSupport.canonicalSummary()
        XCTAssertTrue(store.save(summary))
        XCTAssertEqual(reopenedStore().load(), summary)
        XCTAssertEqual(store.load(), summary)
    }

    func testSaveNewReturnsTrue() {
        XCTAssertTrue(store.save(WidgetTestSupport.canonicalSummary()))
        XCTAssertNotNil(store.load())
    }

    func testSaveIdenticalReturnsFalse() {
        let summary = WidgetTestSupport.canonicalSummary()
        XCTAssertTrue(store.save(summary))
        XCTAssertFalse(store.save(summary))
        XCTAssertEqual(store.load(), summary)
    }

    func testSaveSameTotalsNewerGeneratedAtReturnsFalseAndKeepsStoredGeneratedAt() {
        let first = WidgetTestSupport.canonicalSummary(
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
        )
        let refreshed = WidgetTestSupport.canonicalSummary(
            generatedAt: WidgetTestSupport.fixedGeneratedAt.addingTimeInterval(3600),
        )
        XCTAssertTrue(store.save(first))
        XCTAssertFalse(store.save(refreshed), "Change detection must ignore generatedAt")
        XCTAssertEqual(
            store.load()?.generatedAt,
            WidgetTestSupport.fixedGeneratedAt,
            "A no-op save must not rewrite the stored generatedAt",
        )
        XCTAssertEqual(store.load(), first)
    }

    func testSaveChangedTotalsReturnsTrue() {
        XCTAssertTrue(store.save(WidgetTestSupport.canonicalSummary()))
        var changed = WidgetTestSupport.canonicalSummary()
        changed = WidgetDaySummary(
            version: changed.version,
            date: changed.date,
            generatedAt: changed.generatedAt.addingTimeInterval(60),
            eaten: WidgetDaySummary.Macros(kcal: 1700, proteinG: 92, carbsG: 150, fatG: 48),
            target: changed.target,
        )
        XCTAssertTrue(store.save(changed))
        XCTAssertEqual(store.load(), changed)
    }

    func testLoadEmptyReturnsNil() {
        XCTAssertNil(store.load())
    }

    func testClearReturnsTrueThenLoadsNil() {
        XCTAssertTrue(store.save(WidgetTestSupport.canonicalSummary()))
        XCTAssertTrue(store.clear())
        XCTAssertNil(store.load())
        XCTAssertNil(reopenedStore().load())
    }

    func testClearEmptyReturnsFalse() {
        XCTAssertFalse(store.clear())
        XCTAssertFalse(reopenedStore().clear())
    }

    func testClearCorruptReturnsTrue() {
        putRaw("not-json")
        XCTAssertTrue(store.clear())
        XCTAssertNil(store.load())
        XCTAssertFalse(store.clear())
    }

    func testCorruptJSONLoadsNilThenSaveWorks() {
        let summary = WidgetTestSupport.canonicalSummary()
        for raw in ["not-json", "{}", "[1,2,3]"] {
            putRaw(raw)
            XCTAssertNil(store.load(), "corrupt payload: \(raw)")
            XCTAssertTrue(store.save(summary), "save after corrupt payload: \(raw)")
            XCTAssertEqual(store.load(), summary)
            XCTAssertTrue(store.clear())
        }
    }

    func testSaveSanitizesNegativeAndNonFiniteValues() {
        let dirty = WidgetDaySummary(
            version: WidgetDaySummary.schemaVersion,
            date: DiaryDeleteTestFixture.today.formatted,
            generatedAt: WidgetTestSupport.fixedGeneratedAt,
            eaten: WidgetDaySummary.Macros(kcal: -5, proteinG: .nan, carbsG: 150, fatG: 48),
            target: WidgetTestSupport.canonicalSummary().target,
        )

        XCTAssertTrue(store.save(dirty))
        XCTAssertEqual(
            store.load()?.eaten,
            WidgetDaySummary.Macros(kcal: 0, proteinG: 0, carbsG: 150, fatG: 48),
        )
        XCTAssertEqual(store.load()?.target, WidgetTestSupport.canonicalSummary().target)
    }

    func testSaveDateChangeReturnsTrue() {
        let first = WidgetTestSupport.canonicalSummary()
        let moved = WidgetTestSupport.canonicalSummary(
            date: DiaryDeleteTestFixture.history.formatted,
        )

        XCTAssertTrue(store.save(first))
        XCTAssertTrue(store.save(moved), "Same totals on a different date are a change")
        XCTAssertEqual(store.load(), moved)
    }

    func testNilAppGroupInitReturnsNil() {
        XCTAssertNil(WidgetSummaryStore(appGroup: nil))
    }

    func testVersionTwoJSONLoadsNil() throws {
        let versionTwo = WidgetTestSupport.canonicalSummary(version: 2)
        let data = try JSONEncoder().encode(versionTwo)
        defaults.set(data, forKey: WidgetSummaryStore.key)
        XCTAssertNil(store.load(), "The store must filter non-current schema versions")
    }
}
