import SwiftUI

func macroColor(_ kind: DiaryMacroKind) -> Color {
    switch kind {
    case .protein: .pink
    case .carbs: .blue
    case .fat: .yellow
    }
}

struct BriefCapsuleProgressStyle: ProgressViewStyle {
    let fraction: Double
    let color: Color
    let height: CGFloat

    func makeBody(configuration _: Configuration) -> some View {
        GeometryReader { proxy in
            let clamped = min(max(fraction, 0), 1)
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

struct MealArtHeader: View {
    let slot: MealSlot
    let title: String
    let calories: Double

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    private var assetName: String {
        switch slot {
        case .breakfast: "breakfast"
        case .lunch: "lunch"
        case .dinner: "dinner"
        case .snack: "snacks"
        case .lateNightSnack: "late-night-snack"
        }
    }

    private var imageAspect: CGFloat {
        switch slot {
        case .breakfast: 3432.0 / 364.0
        case .lunch: 3432.0 / 382.0
        case .dinner: 3432.0 / 380.0
        case .snack: 3434.0 / 374.0
        case .lateNightSnack: 3432.0 / 382.0
        }
    }

    private var focusX: CGFloat {
        switch slot {
        case .breakfast: 0.13
        case .lunch: 0.50
        case .dinner: 0.47
        case .snack: 0.82
        case .lateNightSnack: 0.73
        }
    }

    private var caloriesText: String {
        "\(DiaryValueFormat.amount(calories)) kcal"
    }

    var body: some View {
        AdaptiveLabeledRow(
            usesAccessibilityLayout,
            horizontal: {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Spacer(minLength: 8)
                    Text(caloriesText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                }
            },
            vertical: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(caloriesText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            },
        )
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: 80)
        .background {
            artBackground
        }
        .clipped()
    }

    private var artBackground: some View {
        GeometryReader { geo in
            let containerWidth = geo.size.width
            let containerHeight = geo.size.height
            let renderedWidth = max(containerWidth, containerHeight * imageAspect)
            let renderedHeight = renderedWidth / imageAspect
            // Bring the web focus point toward the horizontal centre, then pin
            // the leading edge into [containerWidth - renderedWidth, 0] so the
            // art always spans the full width with no uncovered band.
            let focusedLeading = containerWidth / 2 - focusX * renderedWidth
            let leadingOffset = min(0, max(focusedLeading, containerWidth - renderedWidth))
            let verticalOffset = (containerHeight - renderedHeight) / 2

            Image(assetName)
                .resizable()
                .scaledToFill()
                .frame(width: renderedWidth, height: renderedHeight)
                .offset(x: leadingOffset, y: verticalOffset)
                .frame(width: containerWidth, height: containerHeight, alignment: .topLeading)
                .clipped()
                .overlay {
                    // The white text can land over bright sky, so the scrim needs an opacity floor across the text
                    // band.
                    LinearGradient(
                        colors: [.black.opacity(0.55), .black.opacity(0.35)],
                        startPoint: .bottom,
                        endPoint: .top,
                    )
                    .allowsHitTesting(false)
                }
        }
    }
}
