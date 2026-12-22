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

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if let accessibilityScope {
            table(scope: accessibilityScope)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(accessibilityScope)
        } else {
            table(scope: nil)
        }
    }

    @ViewBuilder
    private func table(scope: String?) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: Spacing.m) {
                ForEach(rows) { row in
                    if let scope {
                        stackedCells(row, prefix: "\(scope).\(row.id)")
                    } else {
                        stackedCells(row, prefix: nil)
                            .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            grid(scope: scope)
        }
    }

    private func grid(scope: String?) -> some View {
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
            name(row, prefix: prefix)
            amount(row, prefix: prefix)
                .gridColumnAlignment(.trailing)
            unit(row, prefix: prefix)
                .gridColumnAlignment(.leading)
        }
    }

    /// Three columns leave no room for the name at accessibility sizes.
    private func stackedCells(_ row: NutritionTableRow, prefix: String?) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            name(row, prefix: prefix)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                    amount(row, prefix: prefix)
                    unit(row, prefix: prefix)
                }
                VStack(alignment: .leading, spacing: 0) {
                    amount(row, prefix: prefix)
                    unit(row, prefix: prefix)
                }
            }
        }
    }

    private func name(_ row: NutritionTableRow, prefix: String?) -> some View {
        identified(Text(row.name), by: prefix.map { "\($0).name" })
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func amount(_ row: NutritionTableRow, prefix: String?) -> some View {
        identified(
            Text(DisplayNumberFormat.decimal(row.amount, fixed: true)).numeral(numeralStyle),
            by: prefix.map { "\($0).amount" },
        )
        .fixedSize()
        .foregroundStyle(.secondary)
    }

    private func unit(_ row: NutritionTableRow, prefix: String?) -> some View {
        identified(Text(row.unit), by: prefix.map { "\($0).unit" })
            .fixedSize()
            .foregroundStyle(.secondary)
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
