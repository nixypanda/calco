import CalCoCore
import SwiftUI

extension View {
    func diaryCardRow() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: Spacing.l, bottom: 0, trailing: Spacing.l))
            .listRowBackground(FamilyPalette.card)
            .listRowSeparator(.hidden)
    }
}

// MARK: - Diary views

/// The small uppercase label above a title (design-spec.md §4).
struct DiaryEyebrow: View {
    let text: String

    var body: some View {
        Text(text)
            .tracking(0.5)
            .textCase(.uppercase)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// Ringo's stage on the summary card: `plate`, radius 28 at 120+ and 20 below.
struct DiarySummaryPlate<Content: View>: View {
    let size: CGFloat
    private let content: Content

    init(size: CGFloat, @ViewBuilder content: () -> Content) {
        self.size = size
        self.content = content()
    }

    private var radius: CGFloat {
        size >= 120 ? CornerRadius.plateLarge : CornerRadius.plateSmall
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(FamilyPalette.plate)
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(.black.opacity(0.08), lineWidth: 0.5)
            content
        }
        .frame(width: size, height: size)
    }
}

extension MealSlot {
    var hasNightArt: Bool {
        self == .dinner || self == .lateNightSnack
    }
}

/// The meal slot artwork drawn behind a meal hero row.
struct DiaryMealArt: View {
    let slot: MealSlot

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

    var body: some View {
        GeometryReader { geometry in
            let containerWidth = geometry.size.width
            let containerHeight = geometry.size.height
            let overscan: CGFloat = 8
            let renderedHeight = max(containerHeight, containerWidth / imageAspect) + overscan
            let renderedWidth = renderedHeight * imageAspect
            let focusedLeading = containerWidth / 2 - focusX * renderedWidth
            let leadingOffset = min(0, max(focusedLeading, containerWidth - renderedWidth))
            let verticalOffset = (containerHeight - renderedHeight) / 2

            Image(decorative: assetName)
                .resizable()
                .scaledToFill()
                .frame(width: renderedWidth, height: renderedHeight)
                .offset(x: leadingOffset, y: verticalOffset)
                .frame(width: containerWidth, height: containerHeight, alignment: .topLeading)
                .clipped()
                .accessibilityHidden(true)
        }
        .accessibilityHidden(true)
    }
}

/// The meal art under the hero copy, fading into the card instead of the old
/// black scrim (design-spec.md §1).
struct DiaryMealArtBackground: View {
    let slot: MealSlot

    var body: some View {
        DiaryMealArt(slot: slot)
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: FamilyPalette.card.opacity(0), location: 0),
                        .init(color: FamilyPalette.card.opacity(0.85), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom,
                )
                .allowsHitTesting(false)
            }
    }
}

struct DiaryMealHeroText: View {
    var isPlaceholder = false
    let slot: MealSlot
    let title: String
    let calories: String
    let macros: String?
    let spokenMacros: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            AdaptiveLabeledRow(
                usesAccessibilityLayout,
                horizontal: {
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        titleText
                        Spacer(minLength: Spacing.s)
                        caloriesLabel
                    }
                },
                vertical: {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        titleText
                        caloriesLabel
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                },
            )
            if let macros {
                Text(macros)
                    .numeral(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityLabel(spokenMacros ?? macros)
                    .accessibilityIdentifier(
                        ifPresent: !isPlaceholder ? "diary.section.macros.\(slot.code)" : nil,
                    )
                    .accessibilityHidden(isPlaceholder)
            }
        }
        .padding(Spacing.l)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .bottomLeading)
        .redacted(reason: isPlaceholder ? .placeholder : [])
    }

    private var titleText: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHidden(isPlaceholder)
    }

    private var caloriesLabel: some View {
        Text(calories)
            .numeral(.subheadline, weight: .semibold)
            .foregroundStyle(.primary)
            .accessibilityHidden(isPlaceholder)
    }
}

/// A row that grows slightly while pressed, taps to `action` and opens `menu`
/// on a long press. `.contextMenu` would shrink the row as soon as a touch rests
/// on it, and a `Menu` hides its own label while open, so an invisible `Menu`
/// lies over the visible row.
struct ExpandingMenuRow<Label: View, MenuItems: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @ViewBuilder let menu: MenuItems

    @State private var isPressed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    private var showsPress: Bool {
        isPressed && isEnabled
    }

    var body: some View {
        label
            .background {
                if showsPress, reduceMotion {
                    RoundedRectangle(cornerRadius: CornerRadius.small)
                        .fill(Color.accentColor.opacity(0.12))
                        .padding(.horizontal, -Spacing.s)
                }
            }
            .scaleEffect(showsPress && !reduceMotion ? 1.02 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: Motion.standard), value: showsPress)
            .accessibilityHidden(true)
            .overlay {
                Menu {
                    menu
                } label: {
                    Color.clear.contentShape(Rectangle())
                } primaryAction: {
                    action()
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .menuOrder(.fixed)
                .buttonStyle(PressReportingButtonStyle(isPressed: $isPressed))
            }
    }
}

struct PressReportingButtonStyle: ButtonStyle {
    @Binding var isPressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in isPressed = pressed }
    }
}
