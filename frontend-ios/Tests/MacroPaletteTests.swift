@testable import CalCo
import SwiftUI
import UIKit
import XCTest

final class MacroPaletteTests: XCTestCase {
    func testMacroCases() {
        XCTAssertEqual(WidgetMacro.allCases, [.protein, .carbs, .fat])
        XCTAssertEqual(WidgetMacro.allCases.map(\.rawValue), ["protein", "carbs", "fat"])
    }

    func testMacroColorsAreOpaqueAndFixedAcrossAppearances() {
        let expected: [(WidgetMacro, UInt32)] = [
            (.protein, 0xFF6B8E),
            (.carbs, 0x8CD867),
            (.fat, 0xFFD447),
        ]
        for (macro, hex) in expected {
            for style in [UIUserInterfaceStyle.light, .dark] {
                PaletteTestSupport.assertColor(MacroPalette.color(macro), expected: hex, in: style)
            }
        }
    }
}
