import SwiftUI

/// Measures a single child at its one-line intrinsic width for `ViewThatFits`,
/// then places it at the full proposed width so flexible spacers still expand.
/// Callers therefore do not have to pin individual labels with `fixedSize`.
private struct IntrinsicWidthFit: Layout {
    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache _: inout (),
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let fitted = child.sizeThatFits(proposal)
        let intrinsic = child.sizeThatFits(.unspecified)
        return CGSize(width: max(fitted.width, intrinsic.width), height: fitted.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal _: ProposedViewSize,
        subviews: Subviews,
        cache _: inout (),
    ) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            proposal: ProposedViewSize(bounds.size),
        )
    }
}

struct AdaptiveLabeledRow<Horizontal: View, Vertical: View>: View {
    let accessibilityLayout: Bool
    let horizontal: Horizontal
    let vertical: Vertical

    init(
        _ accessibilityLayout: Bool,
        @ViewBuilder horizontal: () -> Horizontal,
        @ViewBuilder vertical: () -> Vertical,
    ) {
        self.accessibilityLayout = accessibilityLayout
        self.horizontal = horizontal()
        self.vertical = vertical()
    }

    var body: some View {
        if accessibilityLayout {
            vertical
        } else {
            ViewThatFits(in: .horizontal) {
                IntrinsicWidthFit {
                    horizontal
                }
                vertical
            }
        }
    }
}
