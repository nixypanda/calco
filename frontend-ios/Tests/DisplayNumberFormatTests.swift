@testable import CalCo
import XCTest

final class DisplayNumberFormatTests: XCTestCase {
    private let locale = Locale(identifier: "en_US_POSIX")

    func testDecimalFormattingRoundsToTwoPlaces() throws {
        XCTAssertEqual(DisplayNumberFormat.decimal("33.333333"), "33.33")
        XCTAssertEqual(DisplayNumberFormat.decimal("28.349523"), "28.35")
        XCTAssertEqual(DisplayNumberFormat.decimal("2.567"), "2.57")
        XCTAssertEqual(DisplayNumberFormat.decimal("0.000001"), "0")
        XCTAssertEqual(DisplayNumberFormat.decimal("2.50"), "2.5")
        XCTAssertEqual(
            try DisplayNumberFormat.decimal(XCTUnwrap(Decimal(string: "123456789.123456", locale: locale))),
            "123456789.12",
        )
        XCTAssertEqual(DisplayNumberFormat.decimal(" 33.333333 "), "33.33")
    }

    func testDecimalFormattingFixedPadsToTwoPlaces() {
        XCTAssertEqual(DisplayNumberFormat.decimal("2.5", fixed: true), "2.50")
        XCTAssertEqual(DisplayNumberFormat.decimal("2", fixed: true), "2.00")
        XCTAssertEqual(DisplayNumberFormat.decimal(Decimal(0), fixed: true), "0.00")
        XCTAssertEqual(DisplayNumberFormat.decimal("0.000001", fixed: true), "0.00")
    }

    func testDecimalFormattingUnparseableRendersEmDash() {
        XCTAssertEqual(DisplayNumberFormat.decimal("abc"), "—")
        XCTAssertEqual(DisplayNumberFormat.decimal(""), "—")
        XCTAssertEqual(DisplayNumberFormat.decimal("1.2.3"), "—")
        XCTAssertEqual(DisplayNumberFormat.decimal("1e3"), "—")
        XCTAssertEqual(DisplayNumberFormat.decimal(Double.nan), "—")
        XCTAssertEqual(DisplayNumberFormat.decimal(Double.infinity), "—")
        XCTAssertEqual(DisplayNumberFormat.decimal(-Double.infinity), "—")
        XCTAssertEqual(DisplayNumberFormat.decimal(Decimal.nan), "—")
    }

    func testDecimalFormattingNegativesAreFormattedSafely() throws {
        // Negative contract (shared with web Lib.Number): sign-magnitude
        // rounding to 2dp, never raw passthrough or garbage digits.
        XCTAssertEqual(DisplayNumberFormat.decimal("-1.234"), "-1.23")
        XCTAssertEqual(try DisplayNumberFormat.decimal(XCTUnwrap(Decimal(string: "-2.567", locale: locale))), "-2.57")
        XCTAssertEqual(DisplayNumberFormat.decimal(-1.234), "-1.23")
        XCTAssertEqual(DisplayNumberFormat.decimal("-0.004"), "0")
        XCTAssertEqual(DisplayNumberFormat.decimal("-0.004", fixed: true), "0.00")
    }

    func testFocusAwareAmountTextShowsRawWhenFocusedAndTwoDecimalsWhenUnfocused() {
        for raw in ["33.333333", "28.349523", "abc", "-1.234", ""] {
            XCTAssertEqual(
                FocusAwareAmountText.display(raw, isFocused: true), raw,
                "focused editing must show the stored string verbatim",
            )
        }
        XCTAssertEqual(FocusAwareAmountText.display("33.333333", isFocused: false), "33.33")
        XCTAssertEqual(FocusAwareAmountText.display("28.349523", isFocused: false), "28.35")
        XCTAssertEqual(FocusAwareAmountText.display("2.50", isFocused: false), "2.5")
        XCTAssertEqual(FocusAwareAmountText.display("0.000001", isFocused: false), "0")
        XCTAssertEqual(FocusAwareAmountText.display("-1.234", isFocused: false), "-1.23")
        XCTAssertEqual(FocusAwareAmountText.display("abc", isFocused: false), "abc")
        XCTAssertEqual(FocusAwareAmountText.display("", isFocused: false), "")
        XCTAssertEqual(normalizedLogAmountText("-1.234"), "-1.23")
        XCTAssertEqual(normalizedLogAmountText("abc"), "abc")
    }

    func testFocusAwareShouldStoreIgnoresBlurSyncArtifactButAcceptsTyping() {
        // Unfocused blur re-syncs the formatted display through the setter
        // even when the user changed nothing; storing it would lose wire
        // precision.
        XCTAssertFalse(
            FocusAwareAmountText.shouldStore(
                incoming: "33.33", current: "33.333333", isFocused: false,
            ),
        )
        XCTAssertFalse(
            FocusAwareAmountText.shouldStore(
                incoming: "33.333333", current: "33.333333", isFocused: false,
            ),
        )
        XCTAssertFalse(
            FocusAwareAmountText.shouldStore(
                incoming: "33.333333", current: "33.333333", isFocused: true,
            ),
        )
        // While focused, edits landing exactly on the formatted form are
        // genuine: backspacing 33.333 -> 33.33, or pasting 33.33 over
        // 33.333333, must store the new value.
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "33.33", current: "33.333", isFocused: true,
            ),
        )
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "33.33", current: "33.333333", isFocused: true,
            ),
        )
        // Other genuine focused edits.
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "", current: "33.333333", isFocused: true,
            ),
        )
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "33.3", current: "33.333333", isFocused: true,
            ),
        )
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "33.335", current: "33.333333", isFocused: true,
            ),
        )
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "200", current: "33.333333", isFocused: true,
            ),
        )
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "28.35", current: "28.3", isFocused: true,
            ),
        )
        // Unparseable text is never equal to the formatted display of a
        // different stored value, so typed garbage still reaches validation.
        XCTAssertTrue(
            FocusAwareAmountText.shouldStore(
                incoming: "abc", current: "33.333333", isFocused: true,
            ),
        )
        XCTAssertFalse(
            FocusAwareAmountText.shouldStore(
                incoming: "abc", current: "abc", isFocused: true,
            ),
        )
    }
}
