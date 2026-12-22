@testable import CalCo
import Foundation
import Testing

final class DisplayNumberFormatTests {
    private let locale = Locale(identifier: "en_US_POSIX")

    @Test func decimalFormattingRoundsToTwoPlaces() throws {
        #expect(DisplayNumberFormat.decimal("33.333333") == "33.33")
        #expect(DisplayNumberFormat.decimal("28.349523") == "28.35")
        #expect(DisplayNumberFormat.decimal("2.567") == "2.57")
        #expect(DisplayNumberFormat.decimal("0.000001") == "0")
        #expect(DisplayNumberFormat.decimal("2.50") == "2.5")
        #expect(
            try (DisplayNumberFormat.decimal(#require(Decimal(string: "123456789.123456", locale: locale)))) ==
                "123456789.12",
        )
        #expect(DisplayNumberFormat.decimal(" 33.333333 ") == "33.33")
    }

    @Test func decimalFormattingFixedPadsToTwoPlaces() {
        #expect(DisplayNumberFormat.decimal("2.5", fixed: true) == "2.50")
        #expect(DisplayNumberFormat.decimal("2", fixed: true) == "2.00")
        #expect(DisplayNumberFormat.decimal(Decimal(0), fixed: true) == "0.00")
        #expect(DisplayNumberFormat.decimal("0.000001", fixed: true) == "0.00")
    }

    @Test func decimalFormattingUnparseableRendersEmDash() {
        #expect(DisplayNumberFormat.decimal("abc") == "—")
        #expect(DisplayNumberFormat.decimal("") == "—")
        #expect(DisplayNumberFormat.decimal("1.2.3") == "—")
        #expect(DisplayNumberFormat.decimal("1e3") == "—")
        #expect(DisplayNumberFormat.decimal(Double.nan) == "—")
        #expect(DisplayNumberFormat.decimal(Double.infinity) == "—")
        #expect(DisplayNumberFormat.decimal(-Double.infinity) == "—")
        #expect(DisplayNumberFormat.decimal(Decimal.nan) == "—")
    }

    @Test func decimalFormattingNegativesAreFormattedSafely() throws {
        // Negative contract (shared with web Lib.Number): sign-magnitude
        // rounding to 2dp, never raw passthrough or garbage digits.
        #expect(DisplayNumberFormat.decimal("-1.234") == "-1.23")
        #expect(try (DisplayNumberFormat.decimal(#require(Decimal(string: "-2.567", locale: locale)))) == "-2.57")
        #expect(DisplayNumberFormat.decimal(-1.234) == "-1.23")
        #expect(DisplayNumberFormat.decimal("-0.004") == "0")
        #expect(DisplayNumberFormat.decimal("-0.004", fixed: true) == "0.00")
    }

    @Test func focusAwareAmountTextShowsRawWhenFocusedAndTwoDecimalsWhenUnfocused() {
        for raw in ["33.333333", "28.349523", "abc", "-1.234", ""] {
            #expect(
                FocusAwareAmountText.display(raw, isFocused: true) == raw,
                "focused editing must show the stored string verbatim",
            )
        }
        #expect(FocusAwareAmountText.display("33.333333", isFocused: false) == "33.33")
        #expect(FocusAwareAmountText.display("28.349523", isFocused: false) == "28.35")
        #expect(FocusAwareAmountText.display("2.50", isFocused: false) == "2.5")
        #expect(FocusAwareAmountText.display("0.000001", isFocused: false) == "0")
        #expect(FocusAwareAmountText.display("-1.234", isFocused: false) == "-1.23")
        #expect(FocusAwareAmountText.display("abc", isFocused: false) == "abc")
        #expect(FocusAwareAmountText.display("", isFocused: false) == "")
        #expect(normalizedLogAmountText("-1.234") == "-1.23")
        #expect(normalizedLogAmountText("abc") == "abc")
    }

    @Test func focusAwareShouldStoreIgnoresBlurSyncArtifactButAcceptsTyping() {
        // Unfocused blur re-syncs the formatted display through the setter
        // even when the user changed nothing; storing it would lose wire
        // precision.
        #expect(
            !FocusAwareAmountText.shouldStore(
                incoming: "33.33", current: "33.333333", isFocused: false,
            ),
        )
        #expect(
            !FocusAwareAmountText.shouldStore(
                incoming: "33.333333", current: "33.333333", isFocused: false,
            ),
        )
        #expect(
            !FocusAwareAmountText.shouldStore(
                incoming: "33.333333", current: "33.333333", isFocused: true,
            ),
        )
        // While focused, edits landing exactly on the formatted form are
        // genuine: backspacing 33.333 -> 33.33, or pasting 33.33 over
        // 33.333333, must store the new value.
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "33.33", current: "33.333", isFocused: true,
            ),
        )
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "33.33", current: "33.333333", isFocused: true,
            ),
        )
        // Other genuine focused edits.
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "", current: "33.333333", isFocused: true,
            ),
        )
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "33.3", current: "33.333333", isFocused: true,
            ),
        )
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "33.335", current: "33.333333", isFocused: true,
            ),
        )
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "200", current: "33.333333", isFocused: true,
            ),
        )
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "28.35", current: "28.3", isFocused: true,
            ),
        )
        // Unparseable text is never equal to the formatted display of a
        // different stored value, so typed garbage still reaches validation.
        #expect(
            FocusAwareAmountText.shouldStore(
                incoming: "abc", current: "33.333333", isFocused: true,
            ),
        )
        #expect(
            !FocusAwareAmountText.shouldStore(
                incoming: "abc", current: "abc", isFocused: true,
            ),
        )
    }
}
