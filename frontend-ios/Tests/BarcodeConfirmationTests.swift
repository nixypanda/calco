@testable import CalCo
import Foundation
import Testing

final class BarcodeConfirmationTests {
    @Test func matchingDetectionsAcceptAtWindowBoundaryAndStopUntilReset() {
        var confirmation = BarcodeConfirmation()
        #expect(confirmation.observe("1234", at: .zero) == nil)
        #expect(confirmation.observe("1234", at: .milliseconds(1490)) == "1234")
        #expect(confirmation.observe("1234", at: .milliseconds(1491)) == nil)
        #expect(confirmation.observe("5678", at: .milliseconds(1500)) == nil)

        confirmation.reset()
        #expect(confirmation.observe("5678", at: .zero) == nil)
        #expect(confirmation.observe("5678", at: .milliseconds(100)) == "5678")

        var boundary = BarcodeConfirmation()
        #expect(boundary.observe("1234", at: .zero) == nil)
        #expect(boundary.observe("1234", at: .milliseconds(1500)) == "1234")
    }

    @Test func candidateResetsOnDifferentCodeExpiredWindowOrInvalidPayload() {
        var different = BarcodeConfirmation()
        #expect(different.observe("1234", at: .zero) == nil)
        #expect(different.observe("5678", at: .milliseconds(1000)) == nil)
        #expect(different.observe("5678", at: .milliseconds(2000)) == "5678")

        var expired = BarcodeConfirmation()
        #expect(expired.observe("1234", at: .zero) == nil)
        #expect(expired.observe("1234", at: .milliseconds(1501)) == nil)
        #expect(expired.observe("1234", at: .milliseconds(1600)) == "1234")

        for invalid in [" \n", "123", String(repeating: "1", count: 25), "１２３４", "12x34", "12 34"] {
            var confirmation = BarcodeConfirmation()
            #expect(confirmation.observe("1234", at: .zero) == nil)
            #expect(confirmation.observe(invalid, at: .milliseconds(1000)) == nil, Comment(rawValue: invalid))
            #expect(confirmation.observe(invalid, at: .milliseconds(1100)) == nil, Comment(rawValue: invalid))
            #expect(confirmation.observe("1234", at: .milliseconds(1200)) == "1234", Comment(rawValue: invalid))

            confirmation.reset()
            #expect(confirmation.observe("1234", at: .zero) == nil)
            #expect(confirmation.observe(invalid, at: .milliseconds(1000)) == nil, Comment(rawValue: invalid))
            #expect(confirmation.observe("1234", at: .milliseconds(1501)) == nil, Comment(rawValue: invalid))
            #expect(confirmation.observe("1234", at: .milliseconds(1600)) == "1234", Comment(rawValue: invalid))
        }
    }

    @Test func windowIsMeasuredFromPrecedingMatch() {
        var confirmation = BarcodeConfirmation(requiredMatches: 3)
        #expect(confirmation.observe("1234", at: .zero) == nil)
        #expect(confirmation.observe("1234", at: .milliseconds(1000)) == nil)
        #expect(confirmation.observe("1234", at: .milliseconds(2000)) == "1234")
    }

    @Test func confirmationTrimsWhitespaceAndPreservesLeadingZeros() {
        var confirmation = BarcodeConfirmation()
        #expect(confirmation.observe(" \t001234\n", at: .zero) == nil)
        #expect(confirmation.observe("001234", at: .milliseconds(100)) == "001234")
    }
}
