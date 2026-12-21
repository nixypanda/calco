import SwiftUI
import UIKit
import XCTest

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
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        assertColor(color, expected: light, in: .light, file: file, line: line)
        assertColor(color, expected: dark, in: .dark, file: file, line: line)
    }

    static func assertColor(
        _ color: Color,
        expected hex: UInt32,
        in style: UIUserInterfaceStyle,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        assertColor(resolvedUIColor(color, in: style), expected: hex, file: file, line: line)
    }

    static func assertColor(
        _ actual: Color,
        equals expected: Color,
        in style: UIUserInterfaceStyle,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        let lhs = rgba(actual, in: style)
        let rhs = rgba(expected, in: style)
        let accuracy = 1.0 / 255
        XCTAssertEqual(lhs.red, rhs.red, accuracy: accuracy, "red", file: file, line: line)
        XCTAssertEqual(lhs.green, rhs.green, accuracy: accuracy, "green", file: file, line: line)
        XCTAssertEqual(lhs.blue, rhs.blue, accuracy: accuracy, "blue", file: file, line: line)
        XCTAssertEqual(lhs.alpha, rhs.alpha, accuracy: accuracy, "alpha", file: file, line: line)
    }

    static func assertColor(
        _ color: UIColor,
        expected hex: UInt32,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) {
        let actual = rgba(color)
        let expected = components(hex)
        let accuracy = 1.0 / 255
        XCTAssertEqual(actual.red, expected.red, accuracy: accuracy, "red \(hex)", file: file, line: line)
        XCTAssertEqual(actual.green, expected.green, accuracy: accuracy, "green \(hex)", file: file, line: line)
        XCTAssertEqual(actual.blue, expected.blue, accuracy: accuracy, "blue \(hex)", file: file, line: line)
        XCTAssertEqual(actual.alpha, 1, accuracy: accuracy, "alpha \(hex)", file: file, line: line)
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
