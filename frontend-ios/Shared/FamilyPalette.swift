import SwiftUI
import UIKit

/// The Co family design tokens (design-spec.md §1–§3) as code constants.
///
/// Asset colorsets would be the preferred mechanism, but
/// `Resources/Assets.xcassets` is excluded from the `CalCoWidget` target in
/// `project.pbxproj`, so the extension could not resolve them. `UIColor`'s
/// dynamic provider resolves per appearance in both targets instead.
enum FamilyPalette {
    static let paper = dynamic(light: 0xF4F2ED, dark: 0x121614)
    static let card = dynamic(light: 0xFFFFFF, dark: 0x1C221F)

    /// Ringo's stage. Stays light in both appearances.
    static let plate = dynamic(light: 0xFBFAF6, dark: 0xF8F6F1)

    static let inset = dynamic(light: 0xF0EEE8, dark: 0x232A26)
    static let track = dynamic(light: 0xE6E3DC, dark: 0x2F3833)
    static let divider = dynamic(light: 0xE3E0D8, dark: 0x2B332E)

    /// Text inks (design-spec.md §1). On the always-light `plate`, content
    /// pins the light appearance so these resolve to the light values.
    static let text = dynamic(light: 0x1B1F1D, dark: 0xF0EEE8)
    static let text2 = dynamic(light: 0x4A504C, dark: 0xC4C9C4)
    static let muted = dynamic(light: 0x626862, dark: 0xA6ADA6)

    static let accentInk = dynamic(light: 0x106A63, dark: 0x6FDDD2)
    static let accentSoft = dynamic(light: 0xE0F4F1, dark: 0x173A37)
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x121614)
    static let overText = dynamic(light: 0x8F4A12, dark: 0xF5B27A)

    /// The modal backdrop, identical in both appearances.
    static let scrim = Color.black.opacity(0.28)

    /// The CalCo calm ramp fill for a progress level.
    static func level(_ level: ProgressLevel) -> Color {
        switch level {
        case .far: dynamic(light: 0xA9DED7, dark: 0x2C5753)
        case .mid: dynamic(light: 0x6CD6CB, dark: 0x3B8C84)
        case .almost: dynamic(light: 0x3BC2B5, dark: 0x46B9AE)
        case .met: dynamic(light: 0x1E9F95, dark: 0x5FD9CD)
        }
    }

    /// The apricot over fill for a band, clamped to 1...3. The same in both
    /// appearances.
    static func over(band: Int) -> Color {
        switch band {
        case ...1: Color(rgb: 0xF2A65E)
        case 2: Color(rgb: 0xEA8E4E)
        default: Color(rgb: 0xDD7845)
        }
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

extension Color {
    /// A solid sRGB colour from a 24-bit hex value.
    init(rgb: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255,
            opacity: opacity,
        )
    }
}

private extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1,
        )
    }
}
