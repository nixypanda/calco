import CalCoCore
import SwiftUI

extension DiaryDay {
    func headerSection(_ page: DayPage) -> some View {
        Section {
            headerRow {
                if page.mode == .live {
                    dateNavigationRow(page).id("diary.pageTop")
                } else {
                    dateNavigationRow(page)
                }
            }
            if let problem = page.failure {
                headerRow {
                    LoadFailure(problem: problem, retryIdentifier: pageIdentifier(page, "diary.retry"))
                        .padding()
                        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.error"))
                }
            } else {
                headerRow { summaryCard(page) }
            }
            if page.mode == .live, !page.isPlaceholder {
                if let error = view.error, review == nil {
                    headerRow {
                        Notice(
                            message: error,
                            tone: .error,
                            messageIdentifier: "diary.latestError",
                            dismiss: UiAction(
                                String(localized: "diary.common.dismiss"),
                                identifier: "diary.latestError.dismiss",
                            ) { send(.dismissError) },
                        )
                    }
                }
                if let error = view.rowError {
                    headerRow {
                        Notice(
                            message: error,
                            tone: .error,
                            messageIdentifier: "diary.rowActionError",
                            action: UiAction(
                                String(localized: "diary.rowActionError.retry"),
                                identifier: "diary.rowActionError.retry",
                            ) { send(.retryRow) },
                            dismiss: UiAction(
                                String(localized: "diary.rowActionError.dismiss"),
                                identifier: "diary.rowActionError.dismiss",
                            ) { send(.dismissError) },
                        )
                    }
                }
            }
        }
    }

    /// Identifiers are live-only: a preview must never expose a `diary.*`
    /// element, so every identifier in the page builders goes through here.
    func pageIdentifier(_ page: DayPage, _ identifier: String?) -> String? {
        guard let identifier else { return nil }
        return page.mode == .live ? identifier : nil
    }

    func headerRow(@ViewBuilder content: () -> some View) -> some View {
        content()
            // The inset-grouped List already insets rows; zero horizontal
            // insets keep the summary as wide as the meal cards.
            .listRowInsets(EdgeInsets(top: Spacing.xs, leading: 0, bottom: Spacing.s, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    func dateNavigationRow(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            DiaryEyebrow(
                text: DiaryDayText.eyebrow(page.day.date, compact: usesCompactWidth),
            )
            // Other days already have their date as the title. Keep the
            // line's height so paging between days never shifts the page.
            .opacity(page.isToday ? 1 : 0)
            .accessibilityHidden(!page.isToday)
            if usesAccessibilityLayout {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    dateButton(page)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 0) {
                        previousButton(page)
                        Spacer(minLength: Spacing.m)
                        nextButton(page)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 0) {
                    dateButton(page)
                    Spacer(minLength: Spacing.s)
                    HStack(spacing: Spacing.s) {
                        previousButton(page)
                        nextButton(page)
                    }
                }
            }
        }
        // The List clips each row to its rounded corners, which cut into
        // the first letter of the date at the very edge.
        .padding(.leading, Spacing.l)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.dateNavigation"))
    }

    func dateButton(_ page: DayPage) -> some View {
        Button {
            send(.openCalendar)
        } label: {
            HStack(spacing: Spacing.s) {
                Text(DiaryDayText.title(page.day.date, isToday: page.isToday))
                    .font(.largeTitle.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(usesAccessibilityLayout ? 2 : 1)
                    .minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
            }
            .foregroundStyle(.primary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(valueTransition, value: page.day.date)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.calendar"))
        .accessibilityValue(DiaryDayText.spoken(page.day.date, isToday: page.isToday))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                // `nextDay` is a no-op at Today.
                send(.nextDay)
            case .decrement:
                send(.previousDay)
            @unknown default:
                break
            }
        }
    }

    func previousButton(_ page: DayPage) -> some View {
        dayNavigationButton(
            page,
            systemImage: "chevron.left",
            label: String(localized: "diary.previousDay"),
            identifier: "diary.previousDay",
            disabled: false,
        ) {
            send(.previousDay)
        }
    }

    func nextButton(_ page: DayPage) -> some View {
        dayNavigationButton(
            page,
            systemImage: "chevron.right",
            label: String(localized: "diary.nextDay"),
            identifier: "diary.nextDay",
            disabled: page.isToday,
        ) {
            send(.nextDay)
        }
    }

    func dayNavigationButton(
        _ page: DayPage,
        systemImage: String,
        label: String,
        identifier: String,
        disabled: Bool,
        action: @escaping () -> Void,
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(Circle().fill(FamilyPalette.card))
                .overlay(Circle().strokeBorder(FamilyPalette.divider, lineWidth: 1))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
        .accessibilityLabel(label)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, identifier))
        .help(label)
    }

    func summaryCard(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .center, spacing: Spacing.s) {
                DiaryEyebrow(text: String(localized: "diary.summary.caloriesEyebrow"))
                    .accessibilityHidden(true)
                Spacer(minLength: Spacing.s)
                if page.isPlaceholder {
                    // Same slot as the macro-mode button, no tap target.
                    Color.clear
                        .frame(minHeight: 44)
                        .accessibilityHidden(true)
                } else {
                    macroModeButton(page)
                }
            }
            summaryBody(page)
        }
        .padding(Spacing.l)
        .background(FamilyPalette.card, in: RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous))
    }

    @ViewBuilder
    func summaryBody(_ page: DayPage) -> some View {
        let content = VStack(alignment: .leading, spacing: Spacing.m) {
            calorieSummary(page)
            Divider()
            macroRow(page)
        }

        if page.isPlaceholder {
            content
                .redacted(reason: .placeholder)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(localized: "diary.loading"))
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.skeleton"))
        } else if voiceOverEnabled {
            // VoiceOver reads one card; with it off the numeric children
            // stay addressable for the native UI tests' AX parsing.
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(page.summary.spoken)
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.summary.calories"))
        } else {
            content
                .accessibilityElement(children: .contain)
        }
    }

    func calorieSummary(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            let layout = usesAccessibilityLayout
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.xs))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.s))
            layout {
                HeroNumeral(page.summary.eaten)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.opacity)
                    .animation(valueTransition, value: page.summary.eaten)
                if !usesAccessibilityLayout {
                    Spacer(minLength: Spacing.s)
                }
                remainingView(
                    page,
                    identifier: page.isPlaceholder
                        ? nil
                        : pageIdentifier(page, "diary.summary.remaining"),
                )
            }

            // The bar and goal line keep their height while placeholder so
            // the loaded card never changes size.
            ProgressView(value: page.summary.fraction)
                .progressViewStyle(MacroBarStyle(
                    color: page.summary.tone.color,
                    height: 12,
                ))
                .opacity(page.summary.hasTarget ? 1 : 0)
                .accessibilityHidden(!page.summary.hasTarget)
                .accessibilityIdentifier(
                    ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.progress"),
                )
            if page.summary.hasTarget {
                Text(page.summary.target)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // Keep the caption's line in the layout for a target-less day.
                Text(verbatim: " ")
                    .font(.caption)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            ifPresent: page.isPlaceholder ? nil : pageIdentifier(page, "diary.summary.calories"),
        )
    }

    @ViewBuilder
    func remainingView(
        _ page: DayPage,
        identifier: String?,
    ) -> some View {
        if page.isPlaceholder {
            Text("0")
                .numeral(.subheadline, weight: .semibold)
                .redacted(reason: .placeholder)
        } else if page.summary.hasTarget {
            Text(page.summary.status)
                .numeral(.subheadline, weight: .semibold)
                .foregroundStyle(page.summary.isOver ? FamilyPalette.overText : FamilyPalette.accentInk)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .animation(valueTransition, value: page.summary.eaten)
                .accessibilityLabel(page.summary.spokenStatus)
                .accessibilityIdentifier(ifPresent: identifier)
        }
    }

    @ViewBuilder
    func macroRow(_ page: DayPage) -> some View {
        let plate = summaryPlate(page)
        let legend = macroLegend(page)
        if usesAccessibilityLayout {
            VStack(alignment: .leading, spacing: Spacing.m) {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    plate
                    Spacer(minLength: 0)
                }
                legend
            }
        } else {
            HStack(alignment: .center, spacing: Spacing.m) {
                plate
                legend
            }
        }
    }

    func summaryPlate(_ page: DayPage) -> some View {
        DiarySummaryPlate(size: usesAccessibilityLayout ? 116 : 136) {
            let ringoSize: CGFloat = usesAccessibilityLayout ? 88 : 120
            if page.isPlaceholder {
                Circle()
                    .fill(FamilyPalette.track)
                    .frame(width: ringoSize, height: ringoSize)
            } else {
                RingoView(
                    pose: page.mode == .live && view.celebrating ? .celebrate : page.summary.pose.ringo,
                    size: ringoSize,
                    ring: page.summary.ring,
                    body: page.summary.overKcal > 0
                        ? .fat(CalorieStatus.ringoFat(overKcal: page.summary.overKcal)) : .normal,
                )
            }
        }
    }

    func macroLegend(_ page: DayPage) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            ForEach(page.summary.macros, id: \.kind) { macro in
                macroLegendRow(page, macro)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func macroLegendRow(_ page: DayPage, _ macro: MacroView) -> some View {
        let current = view.percent ? macro.percent : macro.grams
        let target = view.percent ? "" : macro.targetGrams.map { " / \($0) g" } ?? ""
        return HStack(alignment: .center, spacing: Spacing.s) {
            MacroDot(color: macro.kind.color)
            Text(macro.label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(current)
                    .numeral(.subheadline, weight: .bold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityHidden(true)
                Text(target)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityHidden(true)
            }
        }
        .redacted(reason: page.isPlaceholder ? .placeholder : [])
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(macro.label), \(current)\(target)")
        .accessibilityIdentifier(ifPresent: page.isPlaceholder ? nil : pageIdentifier(
            page,
            "diary.summary.\(macro.kind.code)",
        ))
    }

    var macroModeText: String {
        view.percent
            ? String(localized: "diary.macroMode.percent")
            : String(localized: "diary.macroMode.grams")
    }

    @ViewBuilder
    func macroModeButton(_ page: DayPage) -> some View {
        let button = Button {
            send(.toggleMacroMode)
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(macroModeText)
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.summary.macroMode"))
        .accessibilityLabel(
            String(format: String(localized: "diary.macroMode.accessibilityLabel"), macroModeText),
        )
        .accessibilityHint(String(localized: "diary.macroMode.hint"))

        if page.mode == .live {
            button.sensoryFeedback(.selection, trigger: view.percent)
        } else {
            button
        }
    }
}
