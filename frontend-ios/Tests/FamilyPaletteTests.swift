@testable import CalCo
import Foundation
import SwiftUI
import Testing
import UIKit

@MainActor
final class FamilyPaletteTests {
    @Test func neutralTokens() {
        PaletteTestSupport.assertColor(FamilyPalette.paper, light: 0xF4F2ED, dark: 0x121614)
        PaletteTestSupport.assertColor(FamilyPalette.card, light: 0xFFFFFF, dark: 0x1C221F)
        PaletteTestSupport.assertColor(FamilyPalette.plate, light: 0xFBFAF6, dark: 0x232A26)
        PaletteTestSupport.assertColor(FamilyPalette.inset, light: 0xF0EEE8, dark: 0x232A26)
        PaletteTestSupport.assertColor(FamilyPalette.divider, light: 0xE3E0D8, dark: 0x2B332E)
        PaletteTestSupport.assertColor(FamilyPalette.track, light: 0xE6E3DC, dark: 0x2F3833)
        PaletteTestSupport.assertColor(FamilyPalette.text, light: 0x1B1F1D, dark: 0xF0EEE8)
        PaletteTestSupport.assertColor(FamilyPalette.text2, light: 0x4A504C, dark: 0xC4C9C4)
        PaletteTestSupport.assertColor(FamilyPalette.muted, light: 0x626862, dark: 0xA6ADA6)
    }

    @Test func plateTextInksMeetWCAGAA() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let plate = PaletteTestSupport.resolvedUIColor(FamilyPalette.plate, in: style)
            for ink in [FamilyPalette.text, FamilyPalette.text2, FamilyPalette.muted, FamilyPalette.overText] {
                let ratio = PaletteTestSupport.contrastRatio(
                    PaletteTestSupport.resolvedUIColor(ink, in: style),
                    plate,
                )
                #expect(ratio >= 4.5, "contrast \(ratio)")
            }
        }
    }

    @Test func ringoPropColours() {
        PaletteTestSupport.assertColor(RingoPalette.question, light: 0x137A72, dark: 0x4FD1C5)
        PaletteTestSupport.assertColor(RingoPalette.zzz, light: 0x5A6A9C, dark: 0x9DACDB)
        PaletteTestSupport.assertColor(RingoPalette.dumbbellBar, light: 0x7C8794, dark: 0xA9B3C0)
        PaletteTestSupport.assertColor(RingoPalette.dumbbellWeight, light: 0x4A5160, dark: 0x8A94A6)
        PaletteTestSupport.assertColor(RingoPalette.plug, light: 0x5B6375, dark: 0x8E98AD)
        PaletteTestSupport.assertColor(RingoPalette.plugCable, light: 0x4A5160, dark: 0x7C879B)
    }

    @Test func ringoPropsStayVisibleOnEverySurface() {
        let props = [
            RingoPalette.question, RingoPalette.zzz, RingoPalette.dumbbellBar,
            RingoPalette.dumbbellWeight, RingoPalette.plug, RingoPalette.plugCable,
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for surface in [FamilyPalette.plate, FamilyPalette.card, FamilyPalette.paper] {
                for prop in props {
                    let ratio = PaletteTestSupport.contrastRatio(
                        PaletteTestSupport.resolvedUIColor(prop, in: style),
                        PaletteTestSupport.resolvedUIColor(surface, in: style),
                    )
                    #expect(ratio >= 3, "contrast \(ratio)")
                }
            }
        }
    }

    @Test func identityTokens() {
        PaletteTestSupport.assertColor(FamilyPalette.accentInk, light: 0x106A63, dark: 0x6FDDD2)
        PaletteTestSupport.assertColor(FamilyPalette.accentSoft, light: 0xE0F4F1, dark: 0x173A37)
        PaletteTestSupport.assertColor(FamilyPalette.onAccent, light: 0xFFFFFF, dark: 0x121614)
    }

    @Test func levelTokens() {
        let expected: [(ProgressLevel, UInt32, UInt32)] = [
            (.far, 0xA9DED7, 0x39736D),
            (.mid, 0x6CD6CB, 0x3B8C84),
            (.almost, 0x3BC2B5, 0x46B9AE),
            (.met, 0x1E9F95, 0x5FD9CD),
        ]
        for (level, light, dark) in expected {
            PaletteTestSupport.assertColor(FamilyPalette.level(level), light: light, dark: dark)
        }
    }

    @Test func overTokensClampBandsAndStayTheSameInBothModes() {
        let expected: [(Int, UInt32)] = [
            (0, 0xF2A65E),
            (1, 0xF2A65E),
            (2, 0xEA8E4E),
            (3, 0xDD7845),
            (4, 0xDD7845),
        ]
        for (band, hex) in expected {
            for style in [UIUserInterfaceStyle.light, .dark] {
                PaletteTestSupport.assertColor(FamilyPalette.over(band: band), expected: hex, in: style)
            }
        }
        PaletteTestSupport.assertColor(FamilyPalette.overText, light: 0x8F4A12, dark: 0xF5B27A)
    }

    @Test func scrimIsBlackAtTwentyEightPercentInBothModes() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let rgba = PaletteTestSupport.rgba(FamilyPalette.scrim, in: style)
            #expect(abs(rgba.red - 0) <= 1.0 / 255)
            #expect(abs(rgba.green - 0) <= 1.0 / 255)
            #expect(abs(rgba.blue - 0) <= 1.0 / 255)
            #expect(abs(rgba.alpha - 0.28) <= 1.0 / 255)
        }
    }

    @Test func statusAssetColours() throws {
        let expected: [(String, UInt32, UInt32)] = [
            ("DangerFg", 0xBE2832, 0xFF8A98),
            ("WarningFg", 0x7A4F00, 0xF5C878),
            ("SuccessFg", 0x326E3C, 0xAFF5C3),
        ]
        for (name, light, dark) in expected {
            let color = try #require(UIColor(named: name), Comment(rawValue: name))
            for (style, hex) in [(UIUserInterfaceStyle.light, light), (.dark, dark)] {
                PaletteTestSupport.assertColor(
                    color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style)),
                    expected: hex,
                )
            }
        }
    }

    @Test func statusTokensMeetWCAGAAOnCardAndPaper() throws {
        for name in ["DangerFg", "WarningFg", "SuccessFg"] {
            let asset = try #require(UIColor(named: name), Comment(rawValue: name))
            for style in [UIUserInterfaceStyle.light, .dark] {
                let foreground = asset.resolvedColor(
                    with: UITraitCollection(userInterfaceStyle: style),
                )
                for surface in [FamilyPalette.card, FamilyPalette.paper] {
                    let ratio = PaletteTestSupport.contrastRatio(
                        foreground,
                        PaletteTestSupport.resolvedUIColor(surface, in: style),
                    )
                    #expect(
                        ratio >=
                            4.5,
                        "\(name) on a surface in \(style): \(ratio)",
                    )
                }
            }
        }
    }

    @Test func accentAssetIsLagoon() throws {
        let accent = try #require(UIColor(named: "AccentColor"))
        let expected: [(UIUserInterfaceStyle, UInt32)] = [(.light, 0x137A72), (.dark, 0x4FD1C5)]
        for (style, hex) in expected {
            PaletteTestSupport.assertColor(
                accent.resolvedColor(with: UITraitCollection(userInterfaceStyle: style)),
                expected: hex,
            )
        }
    }

    @Test func accentContrastMeetsWCAGAA() throws {
        let accentAsset = try #require(UIColor(named: "AccentColor"))
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let accent = accentAsset.resolvedColor(with: traits)
            let onAccent = PaletteTestSupport.resolvedUIColor(FamilyPalette.onAccent, in: style)
            let accentInk = PaletteTestSupport.resolvedUIColor(FamilyPalette.accentInk, in: style)
            let card = PaletteTestSupport.resolvedUIColor(FamilyPalette.card, in: style)
            #expect(
                PaletteTestSupport.contrastRatio(onAccent, accent) >=
                    4.5,
                "onAccent on accent in \(style)",
            )
            #expect(
                PaletteTestSupport.contrastRatio(accentInk, card) >=
                    4.5,
                "accentInk on card in \(style)",
            )
        }
    }
}
