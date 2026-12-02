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
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    summaryItem(item, at: index)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 100), spacing: 16, alignment: .leading)],
                alignment: .leading,
                spacing: 12,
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
        VStack(alignment: .leading, spacing: 2) {
            Text(item.label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(item.value)
                .font(.headline)
                .foregroundStyle(item.color ?? .primary)
                .monospacedDigit()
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
