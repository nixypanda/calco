import ComposableArchitecture
import Foundation
import SwiftUI

protocol FoodSearchActionHandling<State, Action>: Reducer {
    func handle(_ state: inout State, action: Action) -> Effect<Action>
}

extension FoodSearchQuery: FoodSearchActionHandling {}
extension FoodSearchHistory: FoodSearchActionHandling {}
extension BarcodeScan: FoodSearchActionHandling {}

@Reducer
public struct FoodSearch {
    @ObservableState
    public struct State: Equatable, Sendable {
        public var catalog: FoodSearchQuery.State
        public var history: FoodSearchHistory.State
        public var barcode: BarcodeScan.State

        public var originDate: LocalDiaryDate {
            catalog.originDate
        }

        public var originMealSlot: MealSlot? {
            catalog.originMealSlot
        }

        public var sessionGeneration: UInt64 {
            catalog.sessionGeneration
        }

        public init(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64) {
            catalog = FoodSearchQuery.State(
                originDate: date,
                originMealSlot: mealSlot,
                sessionGeneration: generation,
            )
            history = FoodSearchHistory.State(
                contextDate: date,
                contextMealSlot: mealSlot,
                sessionGeneration: generation,
            )
            barcode = BarcodeScan.State(sessionGeneration: generation)
        }
    }

    public enum Action: Sendable {
        case queryChanged(String)
        case searchSubmitted
        case scopeChanged(SearchScopeOption)
        case updateContext(date: LocalDiaryDate, mealSlot: MealSlot?)
        case appeared
        case categorySuggestionSelected(CategorySuggestion)
        case selectRecent(item: RecentLogItem)
        case selectCatalogResult(id: String)
        case selectBarcodeProduct
        case createBarcodeDraft
        case catalog(FoodSearchQuery.Action)
        case history(FoodSearchHistory.Action)
        case barcode(BarcodeScan.Action)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case selectedFood(
            id: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            generation: UInt64,
            initialQuantity: NutritionQuantity?,
            shortcuts: [NutritionQuantity],
            lookupNote: String?,
        )
        case selectedMeal(
            id: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            quantity: NutritionQuantity,
            generation: UInt64,
        )
        case createCustomFoodDraft(
            barcode: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            generation: UInt64,
        )
        case sessionExpired(generation: UInt64)
    }

    private let catalogReducer = FoodSearchQuery()
    private let historyReducer = FoodSearchHistory()
    private let barcodeReducer = BarcodeScan()

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .queryChanged(query):
                queryChanged(&state, query: query)

            case .searchSubmitted:
                searchSubmitted(&state)

            case let .scopeChanged(scope):
                scopeChanged(&state, scope: scope)

            case let .updateContext(date, mealSlot):
                updateContext(&state, date: date, mealSlot: mealSlot)

            case .appeared:
                appeared(&state)

            case let .categorySuggestionSelected(suggestion):
                categorySuggestionSelected(&state, suggestion: suggestion)

            case let .selectRecent(item):
                selectRecent(&state, item: item)

            case let .selectCatalogResult(id):
                selectCatalogResult(&state, id: id)

            case .selectBarcodeProduct:
                selectBarcodeProduct(&state)

            case .createBarcodeDraft:
                createBarcodeDraft(&state)

            case let .catalog(childAction):
                handleCatalogAction(&state, action: childAction)

            case let .history(childAction):
                handleHistoryAction(&state, action: childAction)

            case let .barcode(childAction):
                handleBarcodeAction(&state, action: childAction)

            case .delegate:
                .none
            }
        }
    }

    private func queryChanged(_ state: inout State, query: String) -> Effect<Action> {
        if state.catalog.scope == .barcode {
            return run(
                &state,
                child: \.barcode,
                action: .barcodeChanged(query),
                reducer: barcodeReducer,
                map: { .barcode($0) },
            )
        }

        let catalogEffect = run(
            &state,
            child: \.catalog,
            action: .queryChanged(query),
            reducer: catalogReducer,
            map: { .catalog($0) },
        )
        let categoriesEffect = run(
            &state,
            child: \.history,
            action: .categoryQueryChanged(query),
            reducer: historyReducer,
            map: { .history($0) },
        )
        return .merge(catalogEffect, categoriesEffect)
    }

    private func searchSubmitted(_ state: inout State) -> Effect<Action> {
        if state.catalog.scope == .barcode {
            return run(
                &state,
                child: \.barcode,
                action: .lookupSubmitted,
                reducer: barcodeReducer,
                map: { .barcode($0) },
            )
        }

        var effects: [Effect<Action>] = []
        effects.append(
            run(
                &state,
                child: \.catalog,
                action: .searchSubmitted,
                reducer: catalogReducer,
                map: { .catalog($0) },
            ),
        )
        let query = state.catalog.query
        effects.append(
            run(
                &state,
                child: \.history,
                action: .categoryQueryChanged(query),
                reducer: historyReducer,
                map: { .history($0) },
            ),
        )
        return .merge(effects)
    }

    private func scopeChanged(_ state: inout State, scope: SearchScopeOption) -> Effect<Action> {
        let previousScope = state.catalog.scope
        guard previousScope != scope else { return .none }

        var effects: [Effect<Action>] = []

        if previousScope == .barcode, scope != .barcode {
            effects.append(
                run(
                    &state,
                    child: \.barcode,
                    action: .cancelLookup,
                    reducer: barcodeReducer,
                    map: { .barcode($0) },
                ),
            )
        }

        effects.append(
            run(
                &state,
                child: \.catalog,
                action: .scopeChanged(scope),
                reducer: catalogReducer,
                map: { .catalog($0) },
            ),
        )

        if scope == .barcode {
            effects.append(
                run(
                    &state,
                    child: \.history,
                    action: .categoryQueryChanged(""),
                    reducer: historyReducer,
                    map: { .history($0) },
                ),
            )
        } else {
            let query = state.catalog.query
            effects.append(
                run(
                    &state,
                    child: \.history,
                    action: .categoryQueryChanged(query),
                    reducer: historyReducer,
                    map: { .history($0) },
                ),
            )
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               scope == .all || scope == .history
            {
                effects.append(
                    run(
                        &state,
                        child: \.history,
                        action: .loadRecents,
                        reducer: historyReducer,
                        map: { .history($0) },
                    ),
                )
            }
        }

        return .merge(effects)
    }

    private func updateContext(
        _ state: inout State,
        date: LocalDiaryDate,
        mealSlot: MealSlot?,
    ) -> Effect<Action> {
        guard state.originDate != date || state.originMealSlot != mealSlot else {
            return .none
        }

        var effects: [Effect<Action>] = []

        effects.append(
            run(
                &state,
                child: \.catalog,
                action: .updateContext(date: date, mealSlot: mealSlot),
                reducer: catalogReducer,
                map: { .catalog($0) },
            ),
        )
        effects.append(
            run(
                &state,
                child: \.history,
                action: .contextChanged(date: date, mealSlot: mealSlot),
                reducer: historyReducer,
                map: { .history($0) },
            ),
        )
        if state.catalog.scope == .all || state.catalog.scope == .history {
            effects.append(
                run(
                    &state,
                    child: \.history,
                    action: .refreshRecents,
                    reducer: historyReducer,
                    map: { .history($0) },
                ),
            )
        }

        return .merge(effects)
    }

    private func appeared(_ state: inout State) -> Effect<Action> {
        state.catalog.selectedResultID = nil
        guard state.catalog.scope == .all || state.catalog.scope == .history else {
            return .none
        }
        return run(
            &state,
            child: \.history,
            action: .loadRecents,
            reducer: historyReducer,
            map: { .history($0) },
        )
    }

    private func categorySuggestionSelected(
        _ state: inout State,
        suggestion: CategorySuggestion,
    ) -> Effect<Action> {
        guard state.catalog.scope != .barcode else { return .none }

        let quoted = suggestion.value.contains(where: \.isWhitespace)
            ? "\"\(suggestion.value)\""
            : suggestion.value
        let token = "category:\(quoted)"
        let trimmed = state.catalog.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = trimmed.isEmpty ? token : "\(trimmed) \(token)"

        _ = catalogReducer.handle(&state.catalog, action: .queryChanged(query))
        let historyClearEffect = historyReducer.handle(
            &state.history,
            action: .categoryQueryChanged(""),
        ).map { Action.history($0) }

        let searchEffect = run(
            &state,
            child: \.catalog,
            action: .searchSubmitted,
            reducer: catalogReducer,
            map: { .catalog($0) },
        )

        return .merge(historyClearEffect, searchEffect)
    }

    private func selectCatalogResult(
        _ state: inout State,
        id: String,
    ) -> Effect<Action> {
        let date = state.originDate
        let mealSlot = state.originMealSlot
        let generation = state.sessionGeneration
        return run(
            &state,
            child: \.catalog,
            action: .selectResult(id: id),
            reducer: catalogReducer,
            map: { .catalog($0) },
        )
        .map { action in
            guard case let .catalog(.delegate(.selectedFood(selectedID, _, _, delegateGeneration))) = action,
                  delegateGeneration == generation
            else {
                return action
            }
            return .delegate(.selectedFood(
                id: selectedID,
                date: date,
                mealSlot: mealSlot,
                generation: delegateGeneration,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            ))
        }
    }

    private func selectBarcodeProduct(_ state: inout State) -> Effect<Action> {
        let date = state.originDate
        let mealSlot = state.originMealSlot
        let generation = state.sessionGeneration
        return run(
            &state,
            child: \.barcode,
            action: .foundProductSelected,
            reducer: barcodeReducer,
            map: { .barcode($0) },
        )
        .map { action in
            guard case let .barcode(.delegate(.selectedProduct(lookup, delegateGeneration))) = action,
                  delegateGeneration == generation
            else {
                return action
            }
            return .delegate(.selectedFood(
                id: lookup.product.id,
                date: date,
                mealSlot: mealSlot,
                generation: delegateGeneration,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: lookup.lookup.note,
            ))
        }
    }

    private func createBarcodeDraft(_ state: inout State) -> Effect<Action> {
        let date = state.originDate
        let mealSlot = state.originMealSlot
        let generation = state.sessionGeneration
        return run(
            &state,
            child: \.barcode,
            action: .createCustomFoodDraftSelected,
            reducer: barcodeReducer,
            map: { .barcode($0) },
        )
        .map { action in
            guard case let .barcode(.delegate(.createCustomFoodDraft(draft, delegateGeneration))) = action,
                  delegateGeneration == generation
            else {
                return action
            }
            return .delegate(.createCustomFoodDraft(
                barcode: draft.barcode,
                date: date,
                mealSlot: mealSlot,
                generation: delegateGeneration,
            ))
        }
    }

    private func selectRecent(
        _ state: inout State,
        item: RecentLogItem,
    ) -> Effect<Action> {
        let generation = state.sessionGeneration
        switch item.item {
        case .adHoc:
            return .none
        case let .product(product):
            let quantities = item.topQuantities.map(\.quantity)
            return .send(.delegate(.selectedFood(
                id: product.id,
                date: state.originDate,
                mealSlot: state.originMealSlot,
                generation: generation,
                initialQuantity: item.quantity,
                shortcuts: quantities.isEmpty ? [item.quantity] : quantities,
                lookupNote: nil,
            )))
        case let .meal(meal):
            return .send(.delegate(.selectedMeal(
                id: meal.id,
                date: state.originDate,
                mealSlot: state.originMealSlot,
                quantity: item.quantity,
                generation: generation,
            )))
        }
    }

    private func handleCatalogAction(
        _ state: inout State,
        action: FoodSearchQuery.Action,
    ) -> Effect<Action> {
        let effect = run(
            &state,
            child: \.catalog,
            action: action,
            reducer: catalogReducer,
            map: { .catalog($0) },
        )

        guard case let .delegate(delegate) = action else { return effect }

        let delegateEffect: Effect<Action>
        switch delegate {
        case let .selectedFood(id, date, mealSlot, generation):
            guard generation == state.sessionGeneration else { return effect }
            delegateEffect = .send(.delegate(.selectedFood(
                id: id,
                date: date,
                mealSlot: mealSlot,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: nil,
            )))
        case let .sessionExpired(generation):
            guard generation == state.sessionGeneration else { return effect }
            delegateEffect = .send(.delegate(.sessionExpired(generation: generation)))
        }

        return .merge(effect, delegateEffect)
    }

    private func handleHistoryAction(
        _ state: inout State,
        action: FoodSearchHistory.Action,
    ) -> Effect<Action> {
        let effect = run(
            &state,
            child: \.history,
            action: action,
            reducer: historyReducer,
            map: { .history($0) },
        )

        guard case let .delegate(delegate) = action else { return effect }

        switch delegate {
        case let .sessionExpired(generation):
            guard generation == state.sessionGeneration else { return effect }
            return .merge(effect, .send(.delegate(.sessionExpired(generation: generation))))
        }
    }

    private func handleBarcodeAction(
        _ state: inout State,
        action: BarcodeScan.Action,
    ) -> Effect<Action> {
        let effect = run(
            &state,
            child: \.barcode,
            action: action,
            reducer: barcodeReducer,
            map: { .barcode($0) },
        )

        guard case let .delegate(delegate) = action else { return effect }

        switch delegate {
        case let .selectedProduct(lookup, generation):
            guard generation == state.sessionGeneration else { return effect }
            return .merge(
                effect,
                .send(.delegate(.selectedFood(
                    id: lookup.product.id,
                    date: state.originDate,
                    mealSlot: state.originMealSlot,
                    generation: generation,
                    initialQuantity: nil,
                    shortcuts: [],
                    lookupNote: lookup.lookup.note,
                ))),
            )

        case let .createCustomFoodDraft(draft, generation):
            guard generation == state.sessionGeneration else { return effect }
            return .merge(
                effect,
                .send(.delegate(.createCustomFoodDraft(
                    barcode: draft.barcode,
                    date: state.originDate,
                    mealSlot: state.originMealSlot,
                    generation: generation,
                ))),
            )

        case let .sessionExpired(_, generation):
            guard generation == state.sessionGeneration else { return effect }
            return .merge(effect, .send(.delegate(.sessionExpired(generation: generation))))
        }
    }

    private func run<ChildState, ChildAction>(
        _ state: inout State,
        child: WritableKeyPath<State, ChildState>,
        action: ChildAction,
        reducer: some FoodSearchActionHandling<ChildState, ChildAction>,
        map: @escaping @Sendable (ChildAction) -> Action,
    ) -> Effect<Action> {
        reducer.handle(&state[keyPath: child], action: action).map(map)
    }
}

public extension FoodSearch {
    struct Content: View {
        private let store: StoreOf<FoodSearch>
        @FocusState private var searchIsFocused: Bool
        private let onOpenMeals: (() -> Void)?
        private let scopes = SearchScopeOption.allCases

        public init(
            store: StoreOf<FoodSearch>,
            onOpenMeals: (() -> Void)? = nil,
        ) {
            self.store = store
            self.onOpenMeals = onOpenMeals
        }

        private var catalog: FoodSearchQuery.State {
            store.catalog
        }

        private var history: FoodSearchHistory.State {
            store.history
        }

        private var barcodeChild: BarcodeScan.State {
            store.barcode
        }

        private var scopeBinding: Binding<SearchScopeOption> {
            Binding(
                get: { store.catalog.scope },
                set: { newScope in
                    guard newScope != store.catalog.scope else { return }
                    store.send(.scopeChanged(newScope))
                },
            )
        }

        private var searchText: Binding<String> {
            let isBarcodeScope = catalog.scope == .barcode
            return Binding(
                get: {
                    isBarcodeScope ? store.barcode.barcodeInput : store.catalog.query
                },
                set: { newText in
                    guard (store.catalog.scope == .barcode) == isBarcodeScope else { return }
                    let currentText = isBarcodeScope ? store.barcode.barcodeInput : store.catalog.query
                    guard newText != currentText else { return }
                    store.send(.queryChanged(newText))
                },
            )
        }

        private var searchPrompt: Text {
            if catalog.scope == .barcode {
                Text("search.barcode.prompt")
            } else {
                Text("search.prompt")
            }
        }

        public var contextSubtitle: String {
            let date = catalog.originDate.diaryDisplayTitle()
            guard let slot = catalog.originMealSlot else { return date }
            return "\(date) · \(DiaryLabels.mealSlotName(slot))"
        }

        public var body: some View {
            ScrollView {
                VStack(spacing: 0) {
                    loggingContext
                    if !history.visibleCategorySuggestions.isEmpty {
                        categorySuggestions
                    }
                    if catalog.scope == .barcode {
                        barcodeLookupButton
                    }
                    searchProgressRow
                    content
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(String(localized: "search.title"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: searchPrompt,
            )
            .searchScopes(scopeBinding, activation: .onSearchPresentation) {
                ForEach(scopes) { option in
                    Text(option.title).tag(option)
                }
            }
            .searchFocused($searchIsFocused)
            .onSubmit(of: .search) { store.send(.searchSubmitted) }
            .task { store.send(.appeared) }
            .toolbar {
                if let onOpenMeals {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            onOpenMeals()
                        } label: {
                            Label(String(localized: "meals.title"), systemImage: "square.stack.3d.up")
                        }
                        .accessibilityIdentifier("search.openMeals")
                    }
                }
            }
        }

        private var loggingContext: some View {
            Label(
                String(format: String(localized: "search.loggingContext"), contextSubtitle),
                systemImage: "calendar",
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.top, 8)
            .accessibilityIdentifier("search.loggingContext")
        }

        /// A small inline progress row inside the scroll content. The results stay
        /// mounted while a new query is in flight, so typing no longer replaces the
        /// results with a differently-sized loading placeholder.
        @ViewBuilder
        private var searchProgressRow: some View {
            if catalog.isSearching, catalog.scope != .barcode {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(String(localized: "search.loading"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.top, 8)
                .accessibilityIdentifier("search.loading.inline")
            }
        }

        private var barcodeLookupButton: some View {
            Button {
                searchIsFocused = false
                store.send(.searchSubmitted)
            } label: {
                Text("search.barcode.lookup")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
            .disabled(barcodeChild.barcodeInput.isEmpty || barcodeChild.isBusy)
            .accessibilityIdentifier("search.barcode.lookupButton")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.top, 8)
        }

        private var categorySuggestions: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(history.visibleCategorySuggestions) { suggestion in
                        Button {
                            store.send(.categorySuggestionSelected(suggestion))
                        } label: {
                            Text(
                                String(
                                    format: String(localized: "search.category.suggestion"),
                                    suggestion.value,
                                    Int64(suggestion.count),
                                ),
                            )
                            .font(.caption)
                            .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("search.category.\(suggestion.value)")
                    }
                }
                .padding(.horizontal)
            }
            .padding(.top, 8)
            .accessibilityIdentifier("search.categories")
        }

        @ViewBuilder
        private var content: some View {
            if catalog.scope == .barcode {
                barcodeContent
            } else if !catalog.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textResultsContent
            } else {
                recentsContent
            }
        }

        @ViewBuilder
        private var textResultsContent: some View {
            switch catalog.phase {
            case .idle:
                recentsContent
            case .debouncing, .loading:
                if catalog.results.isEmpty {
                    loadingView(identifier: "search.loading")
                } else {
                    resultsView(catalog.results)
                }
            case .loaded:
                if catalog.results.isEmpty {
                    emptyView
                } else {
                    resultsView(catalog.results)
                }
            case let .failed(_, _, _, message, _):
                errorView(message: message)
            }
        }

        private func resultsView(_ items: [FoodSearchResult]) -> some View {
            LazyVStack(spacing: 0) {
                ForEach(items) { result in
                    SearchResultRow(
                        result: result,
                        onSelect: {
                            searchIsFocused = false
                            store.send(.selectCatalogResult(id: result.id))
                        },
                    )
                    Divider().padding(.leading)
                }
            }
            .accessibilityIdentifier("search.results")
        }

        @ViewBuilder
        private var recentsContent: some View {
            switch history.recents {
            case .idle:
                idleView
            case .loading:
                loadingView(identifier: "search.recents.loading")
            case let .loaded(_, _, _, items):
                if items.isEmpty {
                    idleView
                } else {
                    recentsList(items)
                }
            case let .failed(_, _, _, message):
                ContentState(kind: .failed(
                    message: message,
                    retry: UiAction(
                        String(localized: "search.retry"),
                        identifier: "search.recents.retry",
                        prominence: .bordered,
                    ) { store.send(.history(.refreshRecents)) },
                ))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            }
        }

        private func recentsList(_ items: [RecentLogItem]) -> some View {
            LazyVStack(spacing: 0) {
                Text(String(localized: "search.recents.title"))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 12)

                ForEach(items) { item in
                    recentRow(item)
                    Divider().padding(.leading)
                }
            }
            .accessibilityIdentifier("search.recents")
        }

        private func recentRow(_ item: RecentLogItem) -> some View {
            Button {
                searchIsFocused = false
                store.send(.selectRecent(item: item))
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let brand = item.brand, !brand.isEmpty {
                        Text(brand)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(item.quantity.described)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(
                        String(
                            format: String(localized: "search.recents.lastUsed"),
                            item.lastUsedDate.formatted,
                        ),
                    )
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canOpen(item))
            .accessibilityIdentifier("search.recent.\(item.id)")
        }

        /// Ad-hoc snapshots have no catalog identity and are excluded from recents.
        /// The parent owns the selection handoff; this is only the row's disabled state.
        private func canOpen(_ item: RecentLogItem) -> Bool {
            switch item.item {
            case .product, .meal: true
            case .adHoc: false
            }
        }

        @ViewBuilder
        private var barcodeContent: some View {
            switch barcodeChild.lookup {
            case .idle:
                ContentState(kind: .empty(
                    title: String(localized: "search.barcode.title"),
                    message: String(localized: "search.barcode.prompt"),
                    systemImage: "barcode",
                    action: nil,
                ))
                .accessibilityIdentifier("search.barcode.idle")
            case let .invalid(error):
                barcodeErrorView(message: error.message, canRetry: false)
            case .lookingUp:
                loadingView(identifier: "search.barcode.loading")
            case let .found(lookup):
                Button {
                    searchIsFocused = false
                    store.send(.selectBarcodeProduct)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(lookup.product.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let brand = lookup.product.brand, !brand.isEmpty {
                            Text(brand)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text(barcodeOriginText(lookup.lookup))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let barcode = lookup.product.barcode {
                            Text(barcode)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("search.barcode.result")
            case .notFound:
                VStack(spacing: 16) {
                    ContentState(kind: .empty(
                        title: String(localized: "search.barcode.notFoundTitle"),
                        message: String(localized: "search.barcode.notFound"),
                        systemImage: "barcode",
                        action: nil,
                    ))
                    Button {
                        createBarcodeCustomFood()
                    } label: {
                        Label(
                            String(localized: "search.barcode.create"),
                            systemImage: "square.and.pencil",
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("search.barcode.create")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("search.barcode.notFound")
            case let .failed(_, error):
                barcodeErrorView(message: error.message, canRetry: error.canRetry)
            }
        }

        private func barcodeErrorView(message: String, canRetry: Bool) -> some View {
            let retry: UiAction? = if canRetry {
                UiAction(
                    String(localized: "search.retry"),
                    identifier: "search.retry",
                    prominence: .prominent,
                ) { store.send(.barcode(.retrySubmitted)) }
            } else {
                nil
            }
            return ContentState(kind: .failed(message: message, retry: retry))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding()
                .accessibilityIdentifier("search.error")
        }

        private func createBarcodeCustomFood() {
            store.send(.createBarcodeDraft)
        }

        private func barcodeOriginText(_ meta: BarcodeLookupMeta) -> String {
            switch meta.origin {
            case .local: String(localized: "search.barcode.origin.local")
            case .openFoodFacts: meta.note ?? String(localized: "search.barcode.origin.openFoodFacts")
            }
        }

        private var idleView: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "search.empty.prompt"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .accessibilityIdentifier("search.idle")
        }

        private func loadingView(identifier: String) -> some View {
            ContentState(kind: .loading(message: String(localized: "search.loading")))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding()
                .accessibilityIdentifier(identifier)
        }

        private var emptyView: some View {
            ContentState(kind: .empty(
                title: String(localized: "search.empty.noResults"),
                message: nil,
                systemImage: "magnifyingglass",
                action: nil,
            ))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("search.empty")
        }

        private func errorView(message: String) -> some View {
            ContentState(kind: .failed(
                message: message,
                retry: UiAction(
                    String(localized: "search.retry"),
                    identifier: "search.retry",
                    prominence: .prominent,
                ) { store.send(.searchSubmitted) },
            ))
            .frame(maxWidth: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("search.error")
        }
    }
}
