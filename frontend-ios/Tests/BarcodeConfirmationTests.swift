@testable import CalCo
import XCTest

final class BarcodeConfirmationTests: XCTestCase {
    func testMatchingDetectionsAcceptAtWindowBoundaryAndStopUntilReset() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(1490)), "1234")
        XCTAssertNil(confirmation.observe("1234", at: .milliseconds(1491)))
        XCTAssertNil(confirmation.observe("5678", at: .milliseconds(1500)))

        confirmation.reset()
        XCTAssertNil(confirmation.observe("5678", at: .zero))
        XCTAssertEqual(confirmation.observe("5678", at: .milliseconds(100)), "5678")

        var boundary = BarcodeConfirmation()
        XCTAssertNil(boundary.observe("1234", at: .zero))
        XCTAssertEqual(boundary.observe("1234", at: .milliseconds(1500)), "1234")
    }

    func testCandidateResetsOnDifferentCodeExpiredWindowOrInvalidPayload() {
        var different = BarcodeConfirmation()
        XCTAssertNil(different.observe("1234", at: .zero))
        XCTAssertNil(different.observe("5678", at: .milliseconds(1000)))
        XCTAssertEqual(different.observe("5678", at: .milliseconds(2000)), "5678")

        var expired = BarcodeConfirmation()
        XCTAssertNil(expired.observe("1234", at: .zero))
        XCTAssertNil(expired.observe("1234", at: .milliseconds(1501)))
        XCTAssertEqual(expired.observe("1234", at: .milliseconds(1600)), "1234")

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

    func testWindowIsMeasuredFromPrecedingMatch() {
        var confirmation = BarcodeConfirmation(requiredMatches: 3)
        XCTAssertNil(confirmation.observe("1234", at: .zero))
        XCTAssertNil(confirmation.observe("1234", at: .milliseconds(1000)))
        XCTAssertEqual(confirmation.observe("1234", at: .milliseconds(2000)), "1234")
    }

    func testConfirmationTrimsWhitespaceAndPreservesLeadingZeros() {
        var confirmation = BarcodeConfirmation()
        XCTAssertNil(confirmation.observe(" \t001234\n", at: .zero))
        XCTAssertEqual(confirmation.observe("001234", at: .milliseconds(100)), "001234")
    }
}
