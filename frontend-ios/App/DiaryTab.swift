import CalCoCore
import SwiftUI

struct DiaryTab: View {
    @Environment(AppCore.self) private var core
    @Environment(\.paneLayout) private var paneLayout

    /// Room under the last row, so the floating button never covers it.
    private static let searchButtonClearance = FloatingBar.height + Spacing.l * 2

    private var panes: [PaneView] {
        core.stacks[.diary] ?? []
    }

    var body: some View {
        let (stack, sheet) = Array(panes.dropFirst()).splitAtSheet {
            switch $0 {
            case .calendar, .food, .foodEditor, .meal, .mealEditor: true
            default: false
            }
        }
        Group {
            if paneLayout == .twoPane {
                // The day uses the whole screen until something is opened beside it.
                TwoPane(leadingWidth: 480, showsTrailing: !stack.isEmpty) {
                    NavigationStack { day(isCovered: !sheet.isEmpty, editing: stack.last) }
                } trailing: {
                    PaneStack(below: panes.first?.id, panes: stack, isDetail: true) { Color.clear }
                }
            } else {
                PaneStack(below: panes.first?.id, panes: stack, contentWidth: 720) {
                    day(isCovered: !sheet.isEmpty, editing: nil)
                }
            }
        }
        .modifier(PaneSheet(below: stack.last?.id ?? panes.first?.id, panes: sheet))
    }

    @ViewBuilder
    private func day(isCovered: Bool, editing: PaneView?) -> some View {
        if let pane = panes.first, case let .diary(view) = pane.page {
            DiaryDay(
                view: view,
                isCovered: isCovered,
                selectedLogID: editing.flatMap(logID),
                onOpenSettings: openSettings,
                onOpenNutrition: { core.send(pane.id, .diary(.openDetails)) },
                send: { open($0, from: pane) },
            )
            .contentMargins(.bottom, Self.searchButtonClearance, for: .scrollContent)
            .overlay(alignment: .bottomTrailing) { searchButton(pane) }
            .adaptiveContentWidth(720)
        }
    }

    private func logID(_ pane: PaneView) -> String? {
        guard case .logEntry = pane.page else { return nil }
        return pane.path.split(separator: "?").first?.split(separator: "/").last.map(String.init)
    }

    /// Beside the day there is one place for what it opens, and unsaved changes keep it.
    private func open(_ event: DiaryEvent, from pane: PaneView) {
        if paneLayout == .twoPane, panes.count > 1 {
            switch event {
            case .addFood, .openLog, .openDetails, .previousDay, .nextDay, .pickDate:
                if panes.contains(where: \.dirty) {
                    return
                }
                core.send(.back(pane.id))
            default:
                break
            }
        }
        core.send(pane.id, .diary(event))
    }

    private func openSettings(_ path: String) {
        core.select(.settings)
        let panes = core.stacks[.settings] ?? []
        guard !panes.contains(where: \.dirty), let root = panes.first else { return }
        core.send(.back(root.id))
        core.send(.navigated(path))
    }

    private func searchButton(_ pane: PaneView) -> some View {
        Button {
            open(.addFood(nil), from: pane)
        } label: {
            Image(systemName: "magnifyingglass")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
                .floatingBarButton()
        }
        .buttonStyle(.plain)
        .padding(.horizontal, FloatingBar.sideMargin)
        .padding(.vertical, Spacing.l)
        .accessibilityLabel(String(localized: "diary.search"))
        .accessibilityIdentifier("diary.search")
    }
}
