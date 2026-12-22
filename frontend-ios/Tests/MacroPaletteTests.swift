@testable import CalCo
import Foundation
import SwiftUI
import Testing
import UIKit

@MainActor
final class MacroPaletteTests {
    @Test func macroCases() {
        #expect(WidgetMacro.allCases == [.protein, .carbs, .fat])
        #expect(WidgetMacro.allCases.map(\.rawValue) == ["protein", "carbs", "fat"])
    }

    @Test func macroColorsAreOpaqueAndFixedAcrossAppearances() {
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
