import CalCoCore
import SwiftUI

extension PaneView: @retroactive Identifiable {}

/// A navigation stack over the core's pages. `panes` are the pages above the root.
struct PaneStack<Root: View>: View {
    @Environment(AppCore.self) private var core
    private let below: UInt32?
    private let panes: [PaneView]
    private let contentWidth: CGFloat
    private let isDetail: Bool
    private let root: Root

    /// `isDetail` is for a split's detail column, where nothing useful is behind the first page.
    init(
        below: UInt32?, panes: [PaneView], contentWidth: CGFloat = 560, isDetail: Bool = false,
        @ViewBuilder root: () -> Root,
    ) {
        self.below = below
        self.panes = panes
        self.contentWidth = contentWidth
        self.isDetail = isDetail
        self.root = root()
    }

    var body: some View {
        NavigationStack(path: Binding(get: { panes.map(\.id) }, set: back)) {
            root.navigationDestination(for: UInt32.self) { id in
                if let pane = core.pane(id) {
                    PageHost(
                        pane: pane,
                        presentation: isDetail && (pane.isEditor || panes.first?.id == id) ? .pane : .page,
                        contentWidth: contentWidth,
                    )
                }
            }
        }
    }

    private func back(to path: [UInt32]) {
        guard path.count < panes.count, let target = path.last ?? below else { return }
        core.send(.back(target))
    }
}

/// The pages from one onwards, in a sheet of their own.
struct PaneSheet: ViewModifier {
    @Environment(AppCore.self) private var core
    let below: UInt32?
    let panes: [PaneView]

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { panes.first }, set: dismiss)) { first in
            PaneStack(below: first.id, panes: Array(panes.dropFirst())) {
                PageHost(pane: core.pane(first.id) ?? first, presentation: .sheet, contentWidth: 560)
            }
            .environment(core)
        }
    }

    private func dismiss(_ pane: PaneView?) {
        guard pane == nil, !panes.isEmpty, let below else { return }
        core.send(.back(below))
    }
}

private extension PaneView {
    /// Edits something already saved or builds a new one, so it is cancelled and not only left.
    var isEditor: Bool {
        switch page {
        case .logEntry, .mealEditor: true
        case let .foodEditor(view):
            switch view.mode {
            case .log: false
            case .create, .edit: true
            }
        default: false
        }
    }
}

extension [PaneView] {
    /// Splits off the pages shown in a sheet: the first one that belongs there, and all above it.
    func splitAtSheet(_ belongsInSheet: (PageView) -> Bool) -> (stack: [PaneView], sheet: [PaneView]) {
        let index = firstIndex { belongsInSheet($0.page) } ?? count
        return (Array(self[..<index]), Array(self[index...]))
    }
}

/// Draws a page and gives it a way to talk to the core.
struct PageHost: View {
    @Environment(AppCore.self) private var core
    let pane: PaneView
    let presentation: EditorPresentation
    let contentWidth: CGFloat

    var body: some View {
        page.adaptiveContentWidth(contentWidth)
    }

    private var context: PageContext {
        PageContext(id: pane.id, presentation: presentation, isDirty: pane.dirty, isEditor: pane.isEditor) {
            core.close(pane.id)
        }
    }

    private func sending<Event>(_ wrap: @escaping (Event) -> PageEvent) -> @MainActor (Event) -> Void {
        { core.send(pane.id, wrap($0)) }
    }

    private var diaryDay: String {
        guard case let .diary(view) = core.stacks[.diary]?.first?.page else { return "" }
        return view.days[1].date
    }

    @ViewBuilder
    private var page: some View {
        switch pane.page {
        case let .goals(view):
            GoalSettings(view: view, page: context, send: sending(PageEvent.goals))
        case let .mealSlots(view):
            MealSlotSettings(view: view, page: context, send: sending(PageEvent.mealSlots))
        case let .apiKeys(view):
            SettingsApiKeys(view: view, page: context, send: sending(PageEvent.apiKeys))
        case let .newApiKey(view):
            SettingsApiKeyCreate(view: view, page: context, send: sending(PageEvent.newApiKey))
        case let .calendar(view):
            DiaryCalendar(view: view, selected: diaryDay, page: context, send: sending(PageEvent.calendar))
        case let .search(view):
            FoodSearch(view: view, page: context, send: sending(PageEvent.search))
        case let .food(view):
            FoodLogCreate(view: view, page: context, send: sending(PageEvent.food))
        case let .logEntry(view):
            FoodLogEntry(view: view, page: context, send: sending(PageEvent.logEntry))
        case let .foodEditor(view):
            switch view.mode {
            case .log:
                if let log = view.log {
                    FoodLogCreateAdHoc(view: view, log: log, page: context, send: sending(PageEvent.foodEditor))
                }
            case .create, .edit:
                FoodEditor(view: view, title: pane.title, page: context, send: sending(PageEvent.foodEditor))
            }
        case let .customFood(view):
            CustomFoodShow(view: view, page: context, send: sending(PageEvent.customFood))
        case let .meal(view):
            if presentation == .sheet {
                MealLog(view: view, page: context, send: sending(PageEvent.meal))
            } else {
                MealShow(view: view, page: context, send: sending(PageEvent.meal))
            }
        case let .mealEditor(view):
            MealForm(view: view, title: pane.title, page: context, send: sending(PageEvent.mealEditor))
        case let .details(view):
            NutritionDetails(view: view, send: sending(PageEvent.details))
        // The tabs draw their own roots, and these pages only exist on the web.
        case .diary, .library, .chat, .signIn, .users, .createUser, .editUser, .blank:
            EmptyView()
        }
    }
}
