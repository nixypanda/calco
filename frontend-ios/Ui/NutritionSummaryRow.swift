import SwiftUI

struct NutritionSummaryRow<Badge: View>: View {
    let title: String
    let subtitle: String?
    let trailing: String?
    let emphasizeTrailing: Bool
    let alignment: VerticalAlignment
    private let badge: Badge

    init(
        title: String,
        subtitle: String? = nil,
        trailing: String? = nil,
        emphasizeTrailing: Bool = false,
        alignment: VerticalAlignment = .firstTextBaseline,
        @ViewBuilder badge: () -> Badge,
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
        self.emphasizeTrailing = emphasizeTrailing
        self.alignment = alignment
        self.badge = badge()
    }

    var body: some View {
        HStack(alignment: alignment, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                badge
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(emphasizeTrailing ? .subheadline.weight(.semibold) : .caption)
                    .foregroundStyle(emphasizeTrailing ? Color.primary : Color.secondary)
                    .monospacedDigit()
            }
        }
    }
}

extension NutritionSummaryRow where Badge == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        trailing: String? = nil,
        emphasizeTrailing: Bool = false,
        alignment: VerticalAlignment = .firstTextBaseline,
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            trailing: trailing,
            emphasizeTrailing: emphasizeTrailing,
            alignment: alignment,
            badge: { EmptyView() },
        )
    }
}
