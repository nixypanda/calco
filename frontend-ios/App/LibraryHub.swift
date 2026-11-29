import ComposableArchitecture
import os
import SwiftUI

private let libraryNavigationLogger = Logger(
    subsystem: "dev.calco.CalCo",
    category: "LibraryNavigation",
)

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

struct LibraryHub: View {
    @Bindable private var store: StoreOf<WindowRoot>
    private let destinationView: ((WindowDestination) -> AnyView)?

    init(
        store: StoreOf<WindowRoot>,
        destinationView: ((WindowDestination) -> AnyView)? = nil,
    ) {
        self.store = store
        self.destinationView = destinationView
    }

    var body: some View {
        Group {
            if store.libraryHubPath == [.meals] {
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

    /// Explicit Back out of Meals management only. The Foods route keeps its
    /// native system Back (handled by `path`); this exists because management
    /// Meals owns the only stack and has no host-native Back to inherit.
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
        // Capture the hub route this binding was created for. When Meals
        // management replaces the hub stack, SwiftUI writes `[]` back through
        // the OLD binding; its captured hub no longer matches state, so the
        // teardown write is dropped instead of popping [.meals] and bouncing
        // back to the hub on iPad. A live Foods route still accepts its native
        // Back because its captured hub is still current.
        let mountedHub = store.libraryHubPath
        return Binding(
            get: {
                store.libraryHubPath.map(LibraryRoute.hub)
                    + (store.selectedTab == .library ? store.destinationStack.map(LibraryRoute.global) : [])
            },
            set: { desired in
                guard store.selectedTab == .library,
                      store.libraryHubPath == mountedHub else { return }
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
