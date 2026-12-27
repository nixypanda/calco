import SwiftUI

/// Ringo as a tab icon. A tab bar only draws images, so he is rendered to one.
@MainActor
enum RingoTabIcon {
    private struct Key: Hashable {
        let isDark: Bool
        let scale: CGFloat
    }

    private static var images: [Key: Image] = [:]

    static func image(colorScheme: ColorScheme, scale: CGFloat) -> Image {
        let key = Key(isDark: colorScheme == .dark, scale: scale)
        if let image = images[key] {
            return image
        }
        let renderer = ImageRenderer(
            content: RingoView(pose: .idle, size: 34, animated: false)
                .environment(\.colorScheme, colorScheme),
        )
        renderer.scale = scale
        guard let rendered = renderer.uiImage else { return Image(systemName: "sparkles") }
        let image = Image(uiImage: rendered.withRenderingMode(.alwaysOriginal))
        images[key] = image
        return image
    }
}
