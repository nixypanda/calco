import SwiftUI

extension WidgetMacro {
    var name: String {
        switch self {
        case .protein: String(localized: "diary.macro.protein")
        case .carbs: String(localized: "diary.macro.carbs")
        case .fat: String(localized: "diary.macro.fat")
        }
    }
}

struct MacroDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }
}

/// The protein, carbs and fat split as one bar. It has no numbers of its own,
/// so assistive technology reads the legend beside it instead.
struct MacroSplitBar: View {
    /// Protein, carbs and fat as fractions of the calories. Empty when unknown.
    let shares: [Double]

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ForEach(Array(zip(WidgetMacro.allCases, shares)), id: \.0) { macro, share in
                    MacroPalette.color(macro).frame(width: proxy.size.width * share)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 24)
        .background(FamilyPalette.track)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}
