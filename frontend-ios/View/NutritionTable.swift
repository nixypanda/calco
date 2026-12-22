import SwiftUI

struct NutritionTableRow: Identifiable {
    let id: String
    let name: String
    let amount: String
    let unit: String
}

struct NutritionTable: View {
    let rows: [NutritionTableRow]
    var accessibilityScope: String?
    /// The text style for amount cells; hosts that render the table small
    /// (for example an assistant draft) pass their own.
    var numeralStyle: Font.TextStyle = .body

    var body: some View {
        if let accessibilityScope {
            table(scope: accessibilityScope)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(accessibilityScope)
        } else {
            table(scope: nil)
        }
    }

    private func table(scope: String?) -> some View {
        Grid(alignment: .leading, horizontalSpacing: Spacing.m, verticalSpacing: Spacing.s) {
            ForEach(rows) { row in
                if let scope {
                    cells(row, prefix: "\(scope).\(row.id)")
                } else {
                    cells(row, prefix: nil)
                        .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cells(_ row: NutritionTableRow, prefix: String?) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            identified(Text(row.name), by: prefix.map { "\($0).name" })
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            identified(
                Text(DisplayNumberFormat.decimal(row.amount, fixed: true)).numeral(numeralStyle),
                by: prefix.map { "\($0).amount" },
            )
            .fixedSize()
            .gridColumnAlignment(.trailing)
            .foregroundStyle(.secondary)
            identified(Text(row.unit), by: prefix.map { "\($0).unit" })
                .fixedSize()
                .gridColumnAlignment(.leading)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func identified(_ content: some View, by identifier: String?) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}
