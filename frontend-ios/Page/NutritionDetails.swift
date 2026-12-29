import CalCoCore
import SwiftUI

/// Grouped cards matching Diary's section cards: `card` on `paper` in both
/// appearances (design-spec.md §1, §5).
struct GroupedCardGroupBoxStyle: GroupBoxStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            configuration.label
            configuration.content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.l)
        .background(
            FamilyPalette.card,
            in: RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous),
        )
    }
}

struct NutritionDetails: View {
    let view: DetailsView
    let send: @MainActor (DetailsEvent) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var unitColumnWidth = 44

    var body: some View {
        ScrollView {
            Group {
                switch view.status {
                case .loading:
                    ContentState(kind: .loading(message: String(localized: "nutrition.loading")))
                        .padding(.vertical, Spacing.xxl)
                        .accessibilityIdentifier("nutrition.loading")
                case let .failed(problem):
                    LoadFailure(problem: problem, retryIdentifier: "nutrition.retry")
                        .padding(.vertical, Spacing.xxl)
                        .accessibilityIdentifier("nutrition.error")
                case .ready:
                    report
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal)
            .padding(.vertical, Spacing.m)
        }
        .navigationTitle(String(localized: "nutrition.title"))
        .accessibilityIdentifier("nutrition.details")
    }

    private var report: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            coverageBanner
            section(
                String(localized: "nutrition.overview"),
                nutrients: view.overview,
                empty: String(localized: "nutrition.overview.empty"),
                isOverview: true,
            )
            .accessibilityIdentifier("nutrition.overview")
            ForEach(view.sections, id: \.code) { part in
                section(
                    part.title,
                    nutrients: part.nutrients,
                    empty: String(localized: "nutrition.section.empty"),
                    isOverview: false,
                )
                .accessibilityIdentifier("nutrition.section.\(part.code)")
            }
            reference
        }
        .groupBoxStyle(GroupedCardGroupBoxStyle())
    }

    private var coverageBanner: some View {
        let isWarning = !view.notices.isEmpty
        return HStack(alignment: .top, spacing: Spacing.s) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isWarning ? Color("WarningFg") : FamilyPalette.accentInk)
                .accessibilityHidden(true)
            Text((isWarning ? view.notices : [view.included]).joined(separator: "\n"))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isWarning ? Color("WarningFg").opacity(0.12) : FamilyPalette.accentSoft,
            in: RoundedRectangle(cornerRadius: CornerRadius.control),
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("nutrition.coverage")
    }

    private func section(
        _ title: String, nutrients: [DetailsNutrientView], empty: String, isOverview: Bool,
    ) -> some View {
        GroupBox {
            if nutrients.isEmpty {
                Text(empty)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                table(nutrients, isOverview: isOverview)
            }
        } label: {
            Text(title)
                .font(.headline)
        }
    }

    private func table(_ nutrients: [DetailsNutrientView], isOverview: Bool) -> some View {
        Grid(alignment: .leading, horizontalSpacing: Spacing.s, verticalSpacing: Spacing.s) {
            ForEach(nutrients, id: \.code) { nutrient in
                amountRow(nutrient, isOverview: isOverview)
                    .font(.body)
                    .padding(.top, Spacing.xs)
                if isOverview {
                    if let coverage = nutrient.coverage {
                        GridRow {
                            Text(coverage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .gridCellColumns(3)
                                .accessibilityHidden(true)
                        }
                    }
                } else {
                    GridRow {
                        guidance(nutrient)
                            .gridCellColumns(3)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                }
                if nutrient.code != nutrients.last?.code {
                    GridRow {
                        Divider()
                            .gridCellColumns(3)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func amountRow(_ nutrient: DetailsNutrientView, isOverview: Bool) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            // Beside the name and unit columns, the amount gets too little
            // width and breaks between its digits.
            GridRow {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    name(nutrient, isOverview: isOverview)
                    Text(nutrient.amount)
                        .numeral(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                }
                .gridCellColumns(3)
            }
        } else {
            let unit = " " + nutrient.unit
            let hasUnit = nutrient.amount.hasSuffix(unit)
            GridRow(alignment: .firstTextBaseline) {
                name(nutrient, isOverview: isOverview)
                Text(hasUnit ? String(nutrient.amount.dropLast(unit.count)) : nutrient.amount)
                    .numeral(.body)
                    .fixedSize()
                    .gridColumnAlignment(.trailing)
                    .accessibilityHidden(true)
                Text(nutrient.unit)
                    .foregroundStyle(.secondary)
                    .frame(width: unitColumnWidth, alignment: .leading)
                    .gridColumnAlignment(.leading)
                    .accessibilityHidden(true)
            }
        }
    }

    private func name(_ nutrient: DetailsNutrientView, isOverview: Bool) -> some View {
        let spoken = [nutrient.label, nutrient.amount, isOverview ? nutrient.coverage : nil]
        return Text(nutrient.label)
            .font(.body.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken.compactMap(\.self).joined(separator: ", "))
            .accessibilityIdentifier("nutrition.\(isOverview ? "overview" : "amount").\(nutrient.code)")
    }

    private func guidance(_ nutrient: DetailsNutrientView) -> some View {
        DisclosureGroup(isExpanded: Binding(
            get: { nutrient.advice != nil },
            set: {
                if $0 != (nutrient.advice != nil) {
                    send(.toggleAdvice(nutrient.code))
                }
            },
        )) {
            Text(nutrient.advice ?? "")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.m)
                .background(
                    Color.secondary.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: CornerRadius.control),
                )
                .accessibilityIdentifier("nutrition.advice.\(nutrient.code)")
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if let progress = nutrient.progress {
                    ProgressView(value: min(max(progress, 0), 1))
                        .progressViewStyle(MacroBarStyle(color: nutrient.barColor, height: 8))
                        .accessibilityLabel("\(nutrient.label), \(String(localized: "nutrition.progress.label"))")
                        .accessibilityValue(
                            progress.formatted(.percent.precision(.fractionLength(2)))
                                + " " + String(localized: "nutrition.progress.ofReference"),
                        )
                        .accessibilityIdentifier("nutrition.progress.\(nutrient.code)")
                }
                Text(nutrient.summary)
                    .font(.caption)
                    .foregroundStyle(nutrient.guidanceColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, Spacing.xxs)
        }
        .accessibilityIdentifier("nutrition.nutrient.\(nutrient.code)")
    }

    private var reference: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: Spacing.m) {
                Text(view.reference)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let url = view.referenceUrl.flatMap(URL.init) {
                    Link(destination: url) {
                        Label(
                            String(localized: "nutrition.reference.source"),
                            systemImage: "arrow.up.right.square",
                        )
                    }
                    .accessibilityIdentifier("nutrition.reference.source")
                } else {
                    Text(String(localized: "nutrition.reference.sourceMissing"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(String(localized: "nutrition.aboutReferences"))
                .font(.headline)
        }
        .accessibilityIdentifier("nutrition.reference")
    }
}

private extension DetailsNutrientView {
    var barColor: Color {
        if isDanger {
            return Color("DangerFg")
        }
        switch code {
        case "PROTEIN_G": return Macro.protein.color
        case "CARBS_G": return Macro.carbs.color
        case "FAT_G": return Macro.fat.color
        default: break
        }
        if isGood {
            return Color("SuccessFg")
        }
        return FamilyPalette.level(ProgressLevel.level(value: (progress ?? 0) * 100, target: 100))
    }

    /// Never macro-tinted: a macro hue cannot carry caption text at 4.5:1.
    var guidanceColor: Color {
        isDanger ? Color("DangerFg") : isGood ? Color("SuccessFg") : .secondary
    }
}
