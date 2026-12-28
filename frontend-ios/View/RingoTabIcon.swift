import SwiftUI

/// Ringo's face as a tab icon. A tab bar only draws images, so he is rendered to one.
@MainActor
enum RingoTabIcon {
    private struct Key: Hashable {
        let isDark: Bool
        let scale: CGFloat
    }

    /// Fills the round button, so his ring is its rim.
    private static let iconSize: CGFloat = 54
    /// Below 28 Ringo is only his ring and face (ringo-spec §5).
    private static let faceOnlySize: CGFloat = 27

    private static var images: [Key: Image] = [:]

    static func image(colorScheme: ColorScheme, scale: CGFloat) -> Image {
        let key = Key(isDark: colorScheme == .dark, scale: scale)
        if let image = images[key] {
            return image
        }
        let renderer = ImageRenderer(
            content: face.environment(\.colorScheme, colorScheme),
        )
        renderer.scale = scale
        guard let rendered = renderer.uiImage else { return Image(systemName: "sparkles") }
        let image = Image(uiImage: rendered.withRenderingMode(.alwaysOriginal))
        images[key] = image
        return image
    }

    /// Cropped to the ring, so the canvas margin doesn't shrink him in the bar.
    private static var face: some View {
        let ringShare = (RingoMetrics.ringDiameter + RingoMetrics.ringWidth) / RingoMetrics.canvas
        let canvas = iconSize / ringShare
        return RingoView(pose: .idle, size: faceOnlySize, animated: false)
            .scaleEffect(canvas / faceOnlySize)
            .offset(y: (UnitPoint.center.y - RingoMetrics.ringCenter.y) * canvas)
            .frame(width: iconSize, height: iconSize)
            .clipShape(Circle())
    }
}
