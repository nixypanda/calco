import SwiftUI

/// Centers system content at a maximum width on regular-width traits only.
/// The matching system background fills the whole pane behind the capped
/// content so margins never show the window color around grouped or plain
/// surfaces. Compact-width layouts (iPhone, narrow Slide Over) are untouched.
struct AdaptiveContentWidth: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let maxWidth: CGFloat?
    let background: Color

    func body(content: Content) -> some View {
        if let maxWidth, horizontalSizeClass == .regular {
            content
                .frame(maxWidth: maxWidth, alignment: .center)
                .frame(maxWidth: .infinity, alignment: .center)
                .background(background)
        } else {
            content
        }
    }
}

extension View {
    func adaptiveContentWidth(
        _ maxWidth: CGFloat?,
        background: Color = Color(uiColor: .systemGroupedBackground),
    ) -> some View {
        modifier(AdaptiveContentWidth(maxWidth: maxWidth, background: background))
    }
}
