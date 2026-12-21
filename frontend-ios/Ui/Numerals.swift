import SwiftUI

extension View {
    /// A rounded, fixed-width numeral in a system text style.
    func numeral(_ style: Font.TextStyle, weight: Font.Weight = .regular) -> some View {
        font(.system(style, design: .rounded).weight(weight))
            .monospacedDigit()
    }
}

/// A hero metric numeral: 52 pt at the default size, scaled with the
/// large-title Dynamic Type curve.
struct HeroNumeral: View {
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 52
    private let text: String
    private let weight: Font.Weight

    init(_ text: String, weight: Font.Weight = .bold) {
        self.text = text
        self.weight = weight
    }

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: weight, design: .rounded))
            .monospacedDigit()
    }
}

/// A secondary metric numeral: 28 pt at the default size, scaled with the
/// title Dynamic Type curve.
struct SecondaryNumeral: View {
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 28
    private let text: String
    private let weight: Font.Weight

    init(_ text: String, weight: Font.Weight = .bold) {
        self.text = text
        self.weight = weight
    }

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: weight, design: .rounded))
            .monospacedDigit()
    }
}
