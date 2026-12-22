@testable import CalCo
import Foundation
import SwiftUI
import Testing

@MainActor
final class NutritionDetailsReportPaletteTests {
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

    @Test func dangerToneWinsForAnOverLimitMaximum() throws {
        let item = try nutrient(
            guidance: "maximum",
            status: "over_limit",
        )
        #expect(item.progressTone == .danger)
        #expect(item.guidanceTone == .danger)
    }

    @Test func macroIdentityOnlyTintsTheProgressBar() throws {
        let item = try nutrient(code: "PROTEIN_G")
        #expect(item.progressTone == .macro(.protein))
        #expect(item.guidanceTone == .secondary)
    }

    @Test func completeAdequacyAndWithinLimitAreSuccess() throws {
        for status in ["met_reference", "within_limit"] {
            let item = try nutrient(status: status)
            #expect(item.progressTone == .success)
            #expect(item.guidanceTone == .success)
        }
    }

    @Test func progressFallsBackToTheCalmLevelRamp() throws {
        let expected: [(String, String, ProgressLevel)] = [
            ("40", "100", .far),
            ("50", "100", .mid),
            ("90", "100", .almost),
            ("100", "100", .met),
        ]
        for (known, reference, level) in expected {
            let item = try nutrient(known: known, reference: reference)
            #expect(item.progressTone == .level(level), "\(known)/\(reference)")
            #expect(item.guidanceTone == .secondary)
        }
    }

    @Test func partialCoverageKeepsGuidanceNeutral() throws {
        let item = try nutrient(coverage: "partial", status: "partial_data")
        #expect(item.progressTone == .level(.far))
        #expect(item.guidanceTone == .secondary)
    }

    @Test func toneColoursResolveToTheDesignTokens() {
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
