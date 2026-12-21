@testable import CalCo
import SwiftUI
import XCTest

final class NutritionDetailsReportPaletteTests: XCTestCase {
    private func nutrient(_ json: String) throws -> NutritionDetailsNutrient {
        try JSONDecoder().decode(
            NutritionDetailsNutrient.self,
            from: Data(json.utf8),
        )
    }

    private func nutrient(
        code: String = "FIBER_G",
        known: String = "40",
        reference: String = "100",
        guidance: String = "adequacy",
        coverage: String = "complete",
        status: String = "below_reference",
    ) throws -> NutritionDetailsNutrient {
        try nutrient("""
        {
          "code": "\(code)",
          "name": "Nutrient",
          "section": "vitamins_minerals",
          "known_amount": "\(known)",
          "unit": "mg",
          "reference_amount": "\(reference)",
          "guidance_kind": "\(guidance)",
          "items_with_data": 1,
          "coverage": "\(coverage)",
          "status": "\(status)"
        }
        """)
    }

    func testDangerToneWinsForAnOverLimitMaximum() throws {
        let item = try nutrient(
            guidance: "maximum",
            status: "over_limit",
        )
        XCTAssertEqual(item.progressTone, .danger)
        XCTAssertEqual(item.guidanceTone, .danger)
    }

    func testMacroIdentityOnlyTintsTheProgressBar() throws {
        let item = try nutrient(code: "PROTEIN_G")
        XCTAssertEqual(item.progressTone, .macro(.protein))
        XCTAssertEqual(item.guidanceTone, .secondary)
    }

    func testCompleteAdequacyAndWithinLimitAreSuccess() throws {
        for status in ["met_reference", "within_limit"] {
            let item = try nutrient(status: status)
            XCTAssertEqual(item.progressTone, .success)
            XCTAssertEqual(item.guidanceTone, .success)
        }
    }

    func testProgressFallsBackToTheCalmLevelRamp() throws {
        let expected: [(String, String, ProgressLevel)] = [
            ("40", "100", .far),
            ("50", "100", .mid),
            ("90", "100", .almost),
            ("100", "100", .met),
        ]
        for (known, reference, level) in expected {
            let item = try nutrient(known: known, reference: reference)
            XCTAssertEqual(item.progressTone, .level(level), "\(known)/\(reference)")
            XCTAssertEqual(item.guidanceTone, .secondary)
        }
    }

    func testPartialCoverageKeepsGuidanceNeutral() throws {
        let item = try nutrient(coverage: "partial", status: "partial_data")
        XCTAssertEqual(item.progressTone, .level(.far))
        XCTAssertEqual(item.guidanceTone, .secondary)
    }

    func testToneColoursResolveToTheDesignTokens() {
        PaletteTestSupport.assertColor(
            NutritionDetailsStatusTone.danger.color,
            light: 0xBE2832,
            dark: 0xFF8A98,
        )
        PaletteTestSupport.assertColor(
            NutritionDetailsStatusTone.success.color,
            light: 0x326E3C,
            dark: 0xAFF5C3,
        )
        PaletteTestSupport.assertColor(
            NutritionDetailsStatusTone.macro(.protein).color,
            expected: 0xFF6B8E,
            in: .light,
        )
        PaletteTestSupport.assertColor(
            NutritionDetailsStatusTone.level(.met).color,
            light: 0x1E9F95,
            dark: 0x5FD9CD,
        )
        PaletteTestSupport.assertColor(
            NutritionDetailsStatusTone.secondary.color,
            equals: .secondary,
            in: .light,
        )
    }
}
