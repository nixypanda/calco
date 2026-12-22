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

struct NutritionDetailsReportContent: View {
    let report: NutritionDetailsReport
    let expandedCodes: Set<String>
    let onToggle: (String) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var unitColumnWidth = 44

    init(
        report: NutritionDetailsReport,
        expandedCodes: Set<String>,
        onToggle: @escaping (String) -> Void,
    ) {
        self.report = report
        self.expandedCodes = expandedCodes
        self.onToggle = onToggle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            coverageBanner(report.coverageNotice)
            overviewSection(report)
            ForEach(
                NutritionDetailsSection.allCases.filter { $0 != .overview },
                id: \.self,
            ) { section in
                nutrientSection(section, report: report)
            }
            referenceSection(report.reference)
        }
        .groupBoxStyle(GroupedCardGroupBoxStyle())
    }

    private func coverageBanner(_ notice: NutritionDetailsCoverageNotice) -> some View {
        let isWarning = notice.severity == .warning
        return HStack(alignment: .top, spacing: Spacing.s) {
            Image(
                systemName: isWarning
                    ? "exclamationmark.triangle.fill"
                    : "info.circle.fill",
            )
            .foregroundStyle(isWarning ? Color("WarningFg") : FamilyPalette.accentInk)
            .accessibilityHidden(true)

            Text(NutritionDetailsCopy.coverageNotice(notice.notice))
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

    private func overviewSection(_ report: NutritionDetailsReport) -> some View {
        let overview = report.nutrients(in: .overview)
        return GroupBox {
            if overview.isEmpty {
                emptySectionText(NutritionDetailsCopy.overviewEmpty)
            } else {
                nutrientTable(overview, overview: true)
            }
        } label: {
            Text(NutritionDetailsCopy.overviewTitle)
                .font(.headline)
        }
        .accessibilityIdentifier("nutrition.overview")
    }

    private func overviewAccessibilityLabel(
        _ nutrient: NutritionDetailsNutrient,
        caption: String?,
    ) -> String {
        let amount = NutritionDetailsCopy.accessibilityAmountDisplay(
            nutrient.overviewAmountDisplay,
        )
        guard let caption else { return "\(nutrient.name), \(amount)" }
        return "\(nutrient.name), \(amount), \(caption)"
    }

    private func nutrientSection(
        _ section: NutritionDetailsSection,
        report: NutritionDetailsReport,
    ) -> some View {
        let nutrients = report.nutrients(in: section)
        return GroupBox {
            if nutrients.isEmpty {
                emptySectionText(NutritionDetailsCopy.sectionEmpty)
            } else {
                nutrientTable(nutrients)
            }
        } label: {
            Text(NutritionDetailsCopy.sectionTitle(section))
                .font(.headline)
        }
        .accessibilityIdentifier("nutrition.section.\(section.rawValue)")
    }

    private func emptySectionText(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func nutrientTable(
        _ nutrients: [NutritionDetailsNutrient],
        overview: Bool = false,
    ) -> some View {
        Grid(alignment: .leading, horizontalSpacing: Spacing.s, verticalSpacing: Spacing.s) {
            ForEach(nutrients, id: \.code) { nutrient in
                let display = overview ? nutrient.overviewAmountDisplay : nutrient.amountDisplay
                amountRow(nutrient, display: display, overview: overview)
                    .font(.body)
                    .padding(.top, Spacing.xs)

                if overview {
                    if let caption = NutritionDetailsCopy.overviewCaption(for: nutrient.coverage) {
                        GridRow {
                            Text(caption)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .gridCellColumns(3)
                                .accessibilityHidden(true)
                        }
                    }
                } else {
                    GridRow {
                        nutrientRow(nutrient)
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
    private func amountRow(
        _ nutrient: NutritionDetailsNutrient,
        display: NutritionDetailsAmountDisplay,
        overview: Bool,
    ) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            // Beside the name and unit columns, the amount gets too little
            // width and breaks between its digits.
            GridRow {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    labelledName(nutrient, display: display, overview: overview)
                    Text(NutritionDetailsCopy.amountDisplay(display))
                        .numeral(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                }
                .gridCellColumns(3)
            }
        } else {
            GridRow(alignment: .firstTextBaseline) {
                labelledName(nutrient, display: display, overview: overview)
                Text(NutritionDetailsCopy.amountDisplay(display, includeUnit: false))
                    .numeral(.body)
                    .multilineTextAlignment(.trailing)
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

    private func labelledName(
        _ nutrient: NutritionDetailsNutrient,
        display: NutritionDetailsAmountDisplay,
        overview: Bool,
    ) -> some View {
        nutrientName(nutrient)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                overview
                    ? overviewAccessibilityLabel(
                        nutrient,
                        caption: NutritionDetailsCopy.overviewCaption(for: nutrient.coverage),
                    )
                    : "\(nutrient.name), "
                    + NutritionDetailsCopy.accessibilityAmountDisplay(display),
            )
            .accessibilityIdentifier(
                overview
                    ? "nutrition.overview.\(nutrient.code)"
                    : "nutrition.amount.\(nutrient.code)",
            )
    }

    private func nutrientRow(_ nutrient: NutritionDetailsNutrient) -> some View {
        DisclosureGroup(
            isExpanded: Binding(
                get: { expandedCodes.contains(nutrient.code) },
                set: { newValue in
                    if newValue != expandedCodes.contains(nutrient.code) {
                        onToggle(nutrient.code)
                    }
                },
            ),
        ) {
            Text(NutritionDetailsCopy.advice(for: nutrient.code))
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
            nutrientSummary(nutrient)
        }
        .accessibilityIdentifier("nutrition.nutrient.\(nutrient.code)")
    }

    private func nutrientSummary(_ nutrient: NutritionDetailsNutrient) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let percent = nutrient.progressPercent {
                progressView(nutrient, percent: percent)
            }

            guidanceView(nutrient)
        }
        .padding(.vertical, Spacing.xxs)
    }

    private func nutrientName(_ nutrient: NutritionDetailsNutrient) -> some View {
        Text(nutrient.name)
            .font(.body.weight(.semibold))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func progressView(
        _ nutrient: NutritionDetailsNutrient,
        percent: Double,
    ) -> some View {
        ProgressView(
            value: min(max(percent / 100, 0), 1),
        )
        .progressViewStyle(MacroBarStyle(color: progressColor(nutrient), height: 8))
        .accessibilityLabel(
            "\(nutrient.name), \(NutritionDetailsCopy.progressLabel)",
        )
        .accessibilityValue(
            NutritionDetailsCopy.progressAccessibility(percent: percent),
        )
        .accessibilityIdentifier("nutrition.progress.\(nutrient.code)")
    }

    @ViewBuilder
    private func guidanceView(_ nutrient: NutritionDetailsNutrient) -> some View {
        let guidance = NutritionDetailsCopy.guidance(
            nutrient.guidance,
            unit: nutrient.unit,
        )
        let color = guidanceColor(nutrient)

        if nutrient.coverage == .partial {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    partialDataBadge
                    guidanceText(guidance, color: color)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        partialDataBadge
                        guidanceText(guidance, color: color)
                    }
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        partialDataBadge
                        guidanceText(guidance, color: color)
                    }
                }
            }
        } else {
            guidanceText(guidance, color: color)
        }
    }

    private var partialDataBadge: some View {
        Text(NutritionDetailsCopy.partialData)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(FamilyPalette.accentInk)
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xxs)
            .background(FamilyPalette.accentSoft, in: Capsule())
    }

    private func guidanceText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func progressColor(_ nutrient: NutritionDetailsNutrient) -> Color {
        nutrient.progressTone.color
    }

    /// Guidance text keeps status semantics: it reports adequacy or limit
    /// state, unlike the bar which identifies the nutrient.
    private func guidanceColor(_ nutrient: NutritionDetailsNutrient) -> Color {
        nutrient.guidanceTone.color
    }

    private func referenceSection(_ reference: NutritionDetailsReference) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: Spacing.m) {
                Text(NutritionDetailsCopy.referenceDescription(reference))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let url = referenceURL(reference.sourceURL) {
                    Link(destination: url) {
                        Label(
                            NutritionDetailsCopy.viewReferenceSource,
                            systemImage: "arrow.up.right.square",
                        )
                    }
                    .accessibilityIdentifier("nutrition.reference.source")
                } else {
                    Text(NutritionDetailsCopy.referenceSourceMissing)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(NutritionDetailsCopy.aboutReferences)
                .font(.headline)
        }
        .accessibilityIdentifier("nutrition.reference")
    }

    private func referenceURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil
        else {
            return nil
        }
        return url
    }
}

// MARK: - Testable palette seams

/// A nutrient's status colour before it becomes a concrete token. Pure and
/// `Equatable`, so the unit tests assert the mapping without rendering.
enum NutritionDetailsStatusTone: Equatable {
    case danger
    case macro(DiaryMacroKind)
    case success
    case level(ProgressLevel)
    case secondary

    var color: Color {
        switch self {
        case .danger: Color("DangerFg")
        case let .macro(kind): macroColor(kind)
        case .success: Color("SuccessFg")
        case let .level(level): FamilyPalette.level(level)
        case .secondary: .secondary
        }
    }
}

extension NutritionDetailsNutrient {
    /// The progress bar colour: danger, macro identity, met/within-limit
    /// success, otherwise the calm level ramp for its share of the reference
    /// (design-spec.md §1, §3.1, §3.4).
    var progressTone: NutritionDetailsStatusTone {
        if isDangerous {
            return .danger
        }
        if let kind = macroKind(forNutrientCode: code) {
            return .macro(kind)
        }
        if coverage == .complete, status == .metReference || status == .withinLimit {
            return .success
        }
        return .level(ProgressLevel.level(value: progressPercent ?? 0, target: 100))
    }

    /// Guidance text only reports status; it is never macro-tinted, because a
    /// macro hue cannot carry caption text at 4.5:1.
    var guidanceTone: NutritionDetailsStatusTone {
        if isDangerous {
            return .danger
        }
        if coverage == .complete, status == .metReference || status == .withinLimit {
            return .success
        }
        return .secondary
    }
}
