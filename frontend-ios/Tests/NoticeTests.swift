@testable import CalCo
import Foundation
import SwiftUI
import Testing
import UIKit

@MainActor
final class NoticeTests {
    private func icon(_ tone: Notice.Tone) -> Color {
        Notice(message: "Message", tone: tone).iconColor
    }

    @Test func statusTonesUseTheStatusTokens() {
        PaletteTestSupport.assertColor(icon(.success), light: 0x326E3C, dark: 0xAFF5C3)
        PaletteTestSupport.assertColor(icon(.warning), light: 0x7A4F00, dark: 0xF5C878)
        PaletteTestSupport.assertColor(icon(.error), light: 0xBE2832, dark: 0xFF8A98)
    }

    @Test func infoToneStaysSecondarySoItCarriesNoStatusMeaning() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            PaletteTestSupport.assertColor(icon(.info), equals: .secondary, in: style)
        }
    }
}
