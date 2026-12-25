@testable import CalCo
import Testing

final class MacroSharesTests {
    @Test func sharesAreByCaloriesNotGrams() throws {
        let shares = try #require(MacroShares(protein: 9, carbs: 9, fat: 4))
        #expect(abs(shares.protein - 1.0 / 3) < 0.0001)
        #expect(abs(shares.carbs - 1.0 / 3) < 0.0001)
        #expect(abs(shares.fat - 1.0 / 3) < 0.0001)
    }

    @Test func unusableAmountsCountAsZero() {
        #expect(MacroShares(protein: 0, carbs: 0, fat: 0) == nil)
        #expect(MacroShares(protein: .nan, carbs: 10, fat: -5)
            == MacroShares(protein: 0, carbs: 10, fat: 0))
    }
}
