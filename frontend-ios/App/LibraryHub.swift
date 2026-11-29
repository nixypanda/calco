import ComposableArchitecture
import os
import SwiftUI

/// Static, payload-free observability for the Library hub -> Meals route. Distinct
/// category so one public-log stream shows whether the My Meals button action was
/// entered and whether the outgoing hub stack write-back was ignored. No account,
/// name, UUID or date is logged — only fixed decision labels.
private let libraryNavigationLogger = Logger(
    subsystem: "dev.calco.CalCo",
    category: "LibraryNavigation",
)

/// Production Library hub replacement for the retired `LibraryRootView`.
/// One stack owns the hub and its two destinations; both child stores are
/// scoped from the single Window store, with no fresh Store or view model.
public enum LibraryHubDestination: Hashable, Sendable {
    case foods
    case meals

    public var title: String {
        switch self {
        case .foods: "Foods"
        case .meals: String(localized: "meals.title")
        }
    }

    public var systemImage: String {
        switch self {
        case .foods: "books.vertical"
        case .meals: "fork.knife"
        }
    }
}

public struct LibraryHub: View {
    @Bindable private var store: StoreOf<WindowRoot>
    private let destinationView: ((WindowDestination) -> AnyView)?

    public init(
        store: StoreOf<WindowRoot>,
        destinationView: ((WindowDestination) -> AnyView)? = nil,
    ) {
        self.store = store
        self.destinationView = destinationView
    }

    public var body: some View {
        Group {
            if store.libraryHubPath == [.meals] {
                // Management Meals owns the ONLY active NavigationStack: the
                // hub's stack is not mounted in this mode. Pushing Meals into
                // the hub's path and nesting its own stack caused the outer
                // path to bounce back to the hub (list never rendered).
                mealsManagementView
            } else {
                hubStack
            }
        }
        .task {
            store.send(.ensureLibraryChildren)
        }
    }

    @ViewBuilder
    private var mealsManagementView: some View {
        if let child = store.scope(state: \.meals, action: \.meals) {
            MealFlow.Content(store: child, onRootBack: libraryBack)
        } else {
            ProgressView()
        }
    }

    private func libraryBack() {
        store.send(.requestPathChange(WindowPathChange(
            tab: .library,
            expected: store.destinationStack,
            desired: [],
            expectedHub: store.libraryHubPath,
            desiredHub: [],
        )))
    }

    private var hubStack: some View {
        NavigationStack(path: path) {
            List {
                Section {
                    NavigationLink(value: LibraryRoute.hub(.foods)) {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "library.hub.foods"))
                                    .font(.headline)
                                Text("Browse and manage your saved foods.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "books.vertical")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("library.foods")

                    Button {
                        // Typed route into management mode. A NavigationLink
                        // would push .hub(.meals) onto this stack and host
                        // MealFlow.Content's own stack inside it.
                        libraryNavigationLogger.notice("myMeals button action entered")
                        store.send(.openLibraryHub(.meals))
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "library.hub.meals"))
                                    .font(.headline)
                                Text("Browse and manage your saved meals.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "fork.knife")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("library.meals")
                }
            }
            .navigationTitle(String(localized: "library.title"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
            #endif
                .navigationDestination(for: LibraryRoute.self) { route in
                    switch route {
                    case let .hub(hub):
                        // Meals management is hosted outside this stack (see body);
                        // never nest MealFlow.Content's NavigationStack here.
                        if hub == .foods, let child = store.scope(state: \.library, action: \.library) {
                            Library.Content(store: child)
                        }
                    case let .global(destination):
                        if let destinationView {
                            destinationView(destination)
                        }
                    }
                }
        }
    }

    private var path: Binding<[LibraryRoute]> {
        Binding(
            get: {
                store.libraryHubPath.map(LibraryRoute.hub)
                    + (store.selectedTab == .library ? store.destinationStack.map(LibraryRoute.global) : [])
            },
            set: { desired in
                // Management Meals replaces this stack entirely (see body), so
                // any write-back arriving while it is active is the outgoing
                // hub stack being torn down. On iPad that teardown wrote [] and
                // reverted `.openLibraryHub(.meals)` before the list could load.
                // Ignore it here only; the real Back is libraryBack() below,
                // which sends .requestPathChange directly and still honours the
                // Meals write lock and the dirty-editor discard confirmation.
                guard store.libraryHubPath != [.meals] else {
                    libraryNavigationLogger.notice("path setter ignored inactive hub teardown")
                    return
                }
                guard store.selectedTab == .library else { return }
                let current = store.libraryHubPath.map(LibraryRoute.hub)
                    + store.destinationStack.map(LibraryRoute.global)
                if current.isEmpty, desired.count == 1, case let .hub(hub) = desired[0] {
                    store.send(.openLibraryHub(hub))
                    return
                }
                guard desired.count < current.count,
                      Array(current.prefix(desired.count)) == desired else { return }
                let hubs = desired.compactMap { route -> LibraryHubDestination? in
                    if case let .hub(hub) = route {
                        return hub
                    }
                    return nil
                }
                let globals = desired.compactMap { route -> WindowDestination? in
                    if case let .global(destination) = route {
                        return destination
                    }
                    return nil
                }
                store.send(.requestPathChange(WindowPathChange(
                    tab: .library, expected: store.destinationStack, desired: globals,
                    expectedHub: store.libraryHubPath, desiredHub: hubs,
                )))
            },
        )
    }
}
