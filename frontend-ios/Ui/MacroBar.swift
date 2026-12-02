import SwiftUI

/// A capsule progress bar for calorie and macro progress.
struct MacroBarStyle: ProgressViewStyle {
    let color: Color
    var height: CGFloat = 7

    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { proxy in
            let clamped = min(max(configuration.fractionCompleted ?? 0, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * clamped)
            }
        }
        .frame(height: height)
    }
}
