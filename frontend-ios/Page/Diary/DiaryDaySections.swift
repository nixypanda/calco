import CalCoCore
import SwiftUI

extension DiaryDay {
    func mealSection(_ page: DayPage, section: DiarySectionView) -> some View {
        Section {
            if let slot = section.slot {
                mealHeroRow(page, section, slot: slot)
            } else {
                unslottedSectionHeader(section)
            }
            if section.rows.isEmpty {
                emptySlotRow(page, section)
            } else {
                ForEach(section.rows, id: \.id) { log in
                    logRow(page, log)
                }
            }
            if let slot = section.slot {
                addFoodRow(page, slot, title: section.title)
            }
        }
    }

    func placeholderMealSection(_ slot: SlotChoice) -> some View {
        Section {
            hero(slot: slot.slot) {
                DiaryMealHeroText(
                    isPlaceholder: true, slot: slot.slot, title: slot.label, calories: "0 kcal",
                    macros: macroLine(["0", "0", "0"]), spokenMacros: nil,
                )
                .accessibilityElement(children: .ignore)
            }
            .accessibilityHidden(true)
            .accessibilityRepresentation { EmptyView() }
            placeholderLogRow
            VStack(spacing: 0) {
                Divider()
                Text(String(localized: "diary.addFood"))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .redacted(reason: .placeholder)
            .accessibilityHidden(true)
            .diaryCardRow()
        }
    }

    var placeholderLogRow: some View {
        NutritionSummaryRow(title: "", trailing: "0 kcal", trailingDetail: "0 g")
            .redacted(reason: .placeholder)
            .frame(minHeight: 44)
            .accessibilityHidden(true)
            .diaryCardRow()
    }

    func macroLine(_ macros: [String], compact: Bool = false) -> String? {
        guard macros.count == 3 else { return nil }
        let format = switch (view.percent, compact) {
        case (false, false): String(localized: "diary.section.macros")
        case (false, true): String(localized: "diary.section.macros.compact")
        case (true, false): String(localized: "diary.section.macros.percent")
        case (true, true): String(localized: "diary.section.macros.compact.percent")
        }
        return String(format: format, macros[0], macros[1], macros[2])
    }

    func mealHeroRow(_ page: DayPage, _ section: DiarySectionView, slot: MealSlot) -> some View {
        hero(slot: slot) {
            DiaryMealHeroText(
                slot: slot,
                title: section.title,
                calories: section.kcal,
                macros: macroLine(section.macros, compact: usesCompactWidth),
                spokenMacros: macroLine(section.macros),
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.section.\(slot.code)"))
        }
    }

    @ViewBuilder
    func hero(slot: MealSlot, @ViewBuilder text: () -> some View) -> some View {
        if usesAccessibilityLayout {
            VStack(spacing: 0) {
                DiaryMealArt(slot: slot)
                    .frame(height: 88)
                    .clipped()
                text()
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(FamilyPalette.card)
        } else {
            text()
                .environment(\.colorScheme, slot.hasNightArt ? .dark : colorScheme)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(
                    DiaryMealArtBackground(slot: slot)
                        .environment(\.colorScheme, slot.hasNightArt ? .dark : colorScheme),
                )
        }
    }

    func unslottedSectionHeader(_ section: DiarySectionView) -> some View {
        // The header is the first row of its section, so the inset-grouped
        // List masks its top corners with the same radius as meal hero rows.
        HStack(spacing: 0) {
            Text(String(localized: "diary.unslotted"))
                .font(.headline)
            Spacer()
            Text(section.kcal)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        }
        .foregroundStyle(.primary)
        .padding(Spacing.l)
        .listRowInsets(EdgeInsets())
        .listRowBackground(FamilyPalette.card)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    func logRow(_ page: DayPage, _ log: DiaryRowView) -> some View {
        let isHighlighted = page.mode == .live && view.highlighted == log.id
        if page.mode == .live {
            logRowButton(page, log, isHighlighted: isHighlighted)
                .id(log.id)
                .diaryCardRow()
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if !log.busy {
                        Button(role: .destructive) {
                            send(.deleteLog(log.id))
                        } label: {
                            Label(String(localized: "diary.row.delete"), systemImage: "trash")
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("diary.log.delete.\(log.id)")
                    }
                }
        } else {
            logRowButton(page, log, isHighlighted: isHighlighted)
                .diaryCardRow()
        }
    }

    func logRowButton(
        _ page: DayPage,
        _ log: DiaryRowView,
        isHighlighted: Bool,
    ) -> some View {
        // Only the live page can be beside the open editor; previews
        // must not show a selection for a day they are not showing.
        let isSelected = page.mode == .live && selectedLogID == log.id
        let label = logRowLabel(log)
            .background {
                if page.mode == .live {
                    // Fills the label; the pager rejects row touches by
                    // querying these markers live at touch time.
                    DiaryLogRowMarker()
                }
            }
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: CornerRadius.small)
                    .fill(Color.accentColor)
                    .opacity(isHighlighted ? 0.2 : 0)
                    .padding(.horizontal, -Spacing.s)
            }
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: CornerRadius.small)
                        .fill(Color.accentColor.opacity(0.12))
                        .padding(.horizontal, -Spacing.s)
                }
            }
            .overlay {
                if isHighlighted, differentiateWithoutColor {
                    RoundedRectangle(cornerRadius: CornerRadius.small, style: .continuous)
                        .stroke(Color.accentColor, lineWidth: 1)
                        .padding(.horizontal, -Spacing.s)
                }
            }
            .animation(valueTransition, value: isHighlighted)
            .opacity(!log.busy ? 1 : 0.55)
        return Group {
            if page.mode == .live {
                ExpandingMenuRow {
                    send(.openLog(log.id))
                } label: {
                    label
                } menu: {
                    logRowMenu(page, log)
                }
            } else {
                Button {
                    send(.openLog(log.id))
                } label: {
                    label
                }
                // Adds no dimming of its own, so a preview matches the
                // live page that replaces it.
                .buttonStyle(PressReportingButtonStyle(isPressed: .constant(false)))
            }
        }
        .disabled(log.busy)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            [log.name, log.detail, log.kcal].joined(separator: ", "),
        )
        .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.log.\(log.id)"))
        .accessibilityValue(
            isHighlighted ? String(localized: "diary.log.justLogged") : "",
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityActions {
            if page.mode == .live, !log.busy {
                logRowTransferActions(page, log)
            }
        }
    }

    /// A logged row: an 8 pt dominant-macro dot, the food name and its
    /// quantity, and the kcal as a semibold numeral.
    func logRowLabel(_ log: DiaryRowView) -> some View {
        HStack(alignment: .center, spacing: Spacing.s) {
            Circle()
                .fill(log.dominant?.color ?? .clear)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(log.name)
                    .fixedSize(horizontal: false, vertical: true)
                if !log.detail.isEmpty {
                    Text(log.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Spacing.s)
            if log.busy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text(log.kcal)
                    .numeral(.subheadline, weight: .semibold)
            }
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    func logRowMenu(_ page: DayPage, _ log: DiaryRowView) -> some View {
        if !log.busy {
            Button {
                send(.openLog(log.id))
            } label: {
                Label(String(localized: "diary.row.edit"), systemImage: "pencil")
            }
            .accessibilityIdentifier("diary.edit.\(log.id)")

            logRowTransferActions(page, log)

            Button(role: .destructive) {
                send(.deleteLog(log.id))
            } label: {
                Label(String(localized: "diary.row.delete"), systemImage: "trash")
            }
            .accessibilityIdentifier("diary.delete.\(log.id)")
        }
    }

    @ViewBuilder
    func logRowTransferActions(_ page: DayPage, _ log: DiaryRowView) -> some View {
        let own = page.day.sections.first { $0.rows.contains { $0.id == log.id } }?.slot
        let moveTargets = view.slots.filter { $0.slot != own }
        if !moveTargets.isEmpty {
            Section(String(localized: "diary.row.moveTo")) {
                ForEach(moveTargets, id: \.slot) { slot in
                    Button {
                        send(.moveLog(id: log.id, slot: slot.slot))
                    } label: {
                        Text(slot.label)
                    }
                    .accessibilityLabel(String(
                        format: String(localized: "diary.row.moveTo.slot"),
                        slot.label,
                    ))
                    .accessibilityIdentifier("diary.move.\(log.id).\(slot.slot.code)")
                }
            }
        }

        if log.canCopy {
            Section(String(localized: "diary.row.copyTo")) {
                Button(
                    String(localized: "diary.today"),
                    systemImage: "doc.on.doc",
                ) {
                    send(.copyLogToToday(log.id))
                }
                .accessibilityLabel(String(localized: "diary.row.copyToToday"))
                .accessibilityIdentifier("diary.copy.\(log.id)")
            }
        }
    }

    func emptySlotRow(_ page: DayPage, _ section: DiarySectionView) -> some View {
        Group {
            if section.latest != nil, let slot = section.slot {
                Button {
                    send(.dismissError)
                    reviewedSlot = slot
                } label: {
                    Label(String(localized: "diary.latest.button"), systemImage: "clock.arrow.circlepath")
                }
                .disabled(section.copying)
                .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.latest.\(slot.code)"))
            } else {
                Text(String(localized: "diary.slot.empty"))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, Spacing.xs)
            }
        }
        .frame(minHeight: 44, alignment: .leading)
        .diaryCardRow()
    }

    func addFoodRow(_ page: DayPage, _ slot: MealSlot, title: String) -> some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                send(.addFood(slot))
            } label: {
                Label(String(localized: "diary.addFood"), systemImage: "plus")
                    .foregroundStyle(FamilyPalette.accentInk)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel("\(String(localized: "diary.addFood")), \(title)")
            .accessibilityIdentifier(ifPresent: pageIdentifier(page, "diary.addFood.\(slot.code)"))
        }
        .diaryCardRow()
    }
}
