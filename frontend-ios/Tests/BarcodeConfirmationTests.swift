@testable import CalCo
import XCTest

final class BarcodeConfirmationTests: XCTestCase {
    func testTwoMatchingDetectionsWithinWindowAcceptCodeOnce() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(1490)), "1234")
        XCTAssertNil(confirmation.observe("1234", at: .milliseconds(1491)))
    }

    func testExactWindowBoundaryAcceptsMatch() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(1500)), "1234")
    }

    func testDifferentCodeResetsCandidate() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertNil(confirmation.observe("5678", at: .milliseconds(1000)))
        XCTAssertEqual(confirmation.observe("5678", at: .milliseconds(2000)), "5678")
    }

    func testExpiredWindowRequiresTwoFreshMatches() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertNil(confirmation.observe("1234", at: .milliseconds(1501)))
        XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(1600)), "1234")
    }

    func testWindowIsMeasuredFromPrecedingMatch() {
        var confirmation = BarcodeConfirmation(requiredMatches: 3)
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertNil(confirmation.observe("1234", at: .milliseconds(1000)))
        XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(2000)), "1234")
    }

    func testAcceptanceStopsSessionUntilReset() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(100)), "1234")
        XCTAssertNil(confirmation.observe("5678", at: .milliseconds(200)))
        XCTAssertNil(confirmation.observe("5678", at: .milliseconds(300)))

        confirmation.reset()
        XCTAssertNil(confirmation.observe("5678", at: .zero))
        XCTAssertEqual(confirmation.observe("5678", at: .milliseconds(100)), "5678")
    }

    func testInvalidPayloadsDoNotReplaceOrRefreshCandidate() {
        for invalid in [" \n", "123", String(repeating: "1", count: 25), "１２３４", "12x34", "12 34"] {
            var confirmation = BarcodeConfirmation()
            XCTAssertNil(confirmation.observe("1234", at: .zero))
            XCTAssertNil(confirmation.observe(invalid, at: .milliseconds(1000)), invalid)
            XCTAssertNil(confirmation.observe(invalid, at: .milliseconds(1100)), invalid)
            XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(1200)), "1234", invalid)

            confirmation.reset()
            XCTAssertNil(confirmation.observe("1234", at: .zero))
            XCTAssertNil(confirmation.observe(invalid, at: .milliseconds(1000)), invalid)
            XCTAssertNil(confirmation.observe("1234", at: .milliseconds(1501)), invalid)
            XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(1600)), "1234", invalid)
        }
    }

    func testConfirmationTrimsWhitespaceAndPreservesLeadingZeros() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe(" \t001234\n", at: .zero))
        XCTAssertEqual(confirmation.observe("001234", at: .milliseconds(100)), "001234")
    }
}
