import SwiftUI

struct MacroSummary: View {
    let items: [(label: String, value: String, color: Color?)]
    var identifierPrefix: String?
    var identifierSuffixes: [String]?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        items: [(label: String, value: String, color: Color?)],
        identifierPrefix: String? = nil,
        identifierSuffixes: [String]? = nil,
    ) {
        self.items = items
        self.identifierPrefix = identifierPrefix
        self.identifierSuffixes = identifierSuffixes
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: Spacing.m) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    summaryItem(item, at: index)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 100), spacing: Spacing.l, alignment: .leading)],
                alignment: .leading,
                spacing: Spacing.m,
            ) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    summaryItem(item, at: index)
                }
            }
        }
    }

    private func summaryItem(
        _ item: (label: String, value: String, color: Color?),
        at index: Int,
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(spacing: Spacing.xs) {
                if let color = item.color {
                    Circle()
                        .fill(color)
                        .frame(width: 8, height: 8)
                }
                Text(item.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            Text(item.value)
                .numeral(.headline)
                .foregroundStyle(.primary)
                .accessibilityLabel("\(item.label), \(item.value)")
                .accessibilityIdentifier(ifPresent: itemIdentifier(at: index))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func itemIdentifier(at index: Int) -> String? {
        guard let identifierPrefix,
              let suffixes = identifierSuffixes,
              suffixes.indices.contains(index)
        else {
            return nil
        }
        return "\(identifierPrefix).\(suffixes[index])"
    }
}
