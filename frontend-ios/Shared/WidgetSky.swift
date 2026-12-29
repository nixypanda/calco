import SwiftUI

/// The widget's background, which follows Ringo's mood (`../co-design/ringo-spec.md`).
enum WidgetSky: Equatable, Sendable {
    case dusk, lagoon, apricot

    init(layout: WidgetDayLayout) {
        guard case .over = CalorieStatus.calorieStatus(eaten: layout.eatenKcal, target: layout.targetKcal) else {
            self = .lagoon
            return
        }
        self = layout.ringoPose == .stuffed ? .dusk : .apricot
    }

    var color: Color {
        switch self {
        case .dusk: FamilyPalette.dynamic(light: 0xD9DFEC, dark: 0x1E2540)
        case .lagoon: FamilyPalette.dynamic(light: 0xC9E8EC, dark: 0x10343C)
        case .apricot: FamilyPalette.dynamic(light: 0xFFE0C4, dark: 0x40240F)
        }
    }

    /// Ringo's empty ring. The usual dark track disappears against a coloured sky.
    var ringTrack: Color {
        FamilyPalette.dynamic(light: 0xE6E3DC, dark: darkTrack)
    }

    /// The calorie bar's empty part, which sits on the sky itself.
    func barTrack(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(rgb: darkTrack) : .white.opacity(0.75)
    }

    private var darkTrack: UInt32 {
        switch self {
        case .dusk: 0x3F445A
        case .lagoon: 0x31545C
        case .apricot: 0x614632
        }
    }

    static let moon = FamilyPalette.dynamic(light: 0x5A6A9C, dark: 0xC9D2EE)

    /// One colour for every day: today's progress already has its own on Ringo.
    static let bar = FamilyPalette.dynamic(light: 0x157F77, dark: 0x5FD9CD)
    static let barLabel = FamilyPalette.dynamic(light: 0xFFFFFF, dark: 0x000000)
}
