import Foundation
import SwiftUI
import Testing
import UIKit

/// Shared colour-resolution helpers for the palette tests.
enum PaletteTestSupport {
    static func resolvedUIColor(_ color: Color, in style: UIUserInterfaceStyle) -> UIColor {
        UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
    }

    static func rgba(
        _ color: Color,
        in style: UIUserInterfaceStyle,
    ) -> (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        rgba(resolvedUIColor(color, in: style))
    }

    static func rgba(_ color: UIColor) -> (red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red, green, blue, alpha)
    }

    static func components(_ hex: UInt32) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        (
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
        )
    }

    static func assertColor(
        _ color: Color,
        light: UInt32,
        dark: UInt32,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        assertColor(color, expected: light, in: .light, sourceLocation: sourceLocation)
        assertColor(color, expected: dark, in: .dark, sourceLocation: sourceLocation)
    }

    static func assertColor(
        _ color: Color,
        expected hex: UInt32,
        in style: UIUserInterfaceStyle,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        assertColor(resolvedUIColor(color, in: style), expected: hex, sourceLocation: sourceLocation)
    }

    static func assertColor(
        _ actual: Color,
        equals expected: Color,
        in style: UIUserInterfaceStyle,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        let lhs = rgba(actual, in: style)
        let rhs = rgba(expected, in: style)
        let accuracy = 1.0 / 255
        #expect(abs(lhs.red - rhs.red) <= accuracy, "red", sourceLocation: sourceLocation)
        #expect(abs(lhs.green - rhs.green) <= accuracy, "green", sourceLocation: sourceLocation)
        #expect(abs(lhs.blue - rhs.blue) <= accuracy, "blue", sourceLocation: sourceLocation)
        #expect(abs(lhs.alpha - rhs.alpha) <= accuracy, "alpha", sourceLocation: sourceLocation)
    }

    static func assertColor(
        _ color: UIColor,
        expected hex: UInt32,
        sourceLocation: SourceLocation = #_sourceLocation,
    ) {
        let actual = rgba(color)
        let expected = components(hex)
        let accuracy = 1.0 / 255
        #expect(abs(actual.red - expected.red) <= accuracy, "red \(hex)", sourceLocation: sourceLocation)
        #expect(abs(actual.green - expected.green) <= accuracy, "green \(hex)", sourceLocation: sourceLocation)
        #expect(abs(actual.blue - expected.blue) <= accuracy, "blue \(hex)", sourceLocation: sourceLocation)
        #expect(abs(actual.alpha - 1) <= accuracy, "alpha \(hex)", sourceLocation: sourceLocation)
    }

    static func relativeLuminance(_ color: UIColor) -> CGFloat {
        let components = rgba(color)
        func linear(_ component: CGFloat) -> CGFloat {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(components.red)
            + 0.7152 * linear(components.green)
            + 0.0722 * linear(components.blue)
    }

    static func contrastRatio(_ first: UIColor, _ second: UIColor) -> CGFloat {
        let firstLuminance = relativeLuminance(first)
        let secondLuminance = relativeLuminance(second)
        let lighter = max(firstLuminance, secondLuminance)
        let darker = min(firstLuminance, secondLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }
}
