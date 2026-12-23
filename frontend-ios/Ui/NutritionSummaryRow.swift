import SwiftUI

struct NutritionSummaryRow<Badge: View>: View {
    let title: String
    let subtitle: String?
    let trailing: String?
    let trailingDetail: String?
    let trailingProgress: Bool
    let emphasizeTrailing: Bool
    let alignment: VerticalAlignment
    private let badge: Badge

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        title: String,
        subtitle: String? = nil,
        trailing: String? = nil,
        trailingDetail: String? = nil,
        trailingProgress: Bool = false,
        emphasizeTrailing: Bool = false,
        alignment: VerticalAlignment = .firstTextBaseline,
        @ViewBuilder badge: () -> Badge,
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
        self.trailingDetail = trailingDetail
        self.trailingProgress = trailingProgress
        self.emphasizeTrailing = emphasizeTrailing
        self.alignment = alignment
        self.badge = badge()
    }

    var body: some View {
        if stacksTrailing {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                titleColumn
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Spacer(minLength: Spacing.s)
                    trailingColumn
                }
            }
        } else {
            HStack(alignment: alignment, spacing: Spacing.s) {
                titleColumn
                Spacer(minLength: Spacing.s)
                trailingColumn
            }
        }
    }

    /// Beside the title, a number at an accessibility size gets too little
    /// width and breaks between its digits.
    private var stacksTrailing: Bool {
        dynamicTypeSize.isAccessibilitySize && (trailing != nil || trailingDetail != nil)
    }

    private var titleColumn: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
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
    }

    private var trailingColumn: some View {
        VStack(alignment: .trailing, spacing: Spacing.xxs) {
            if trailingProgress {
                ProgressView().controlSize(.small)
            } else if let trailing {
                Text(trailing)
                    .numeral(
                        emphasizeTrailing ? .subheadline : .caption,
                        weight: emphasizeTrailing ? .semibold : .regular,
                    )
                    .foregroundStyle(emphasizeTrailing ? Color.primary : Color.secondary)
            }
            if let trailingDetail {
                Text(trailingDetail)
                    .numeral(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
        }
        .frame(maxWidth: stacksTrailing ? .infinity : nil,
               alignment: .trailing)
    }
}

extension NutritionSummaryRow where Badge == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        trailing: String? = nil,
        trailingDetail: String? = nil,
        trailingProgress: Bool = false,
        emphasizeTrailing: Bool = false,
        alignment: VerticalAlignment = .firstTextBaseline,
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            trailing: trailing,
            trailingDetail: trailingDetail,
            trailingProgress: trailingProgress,
            emphasizeTrailing: emphasizeTrailing,
            alignment: alignment,
            badge: { EmptyView() },
        )
    }
}
