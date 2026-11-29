import ComposableArchitecture
import Foundation
import SwiftUI

protocol FoodSearchActionHandling<State, Action>: Reducer {
    func handle(_ state: inout State, action: Action) -> Effect<Action>
}

extension FoodSearchQuery: FoodSearchActionHandling {}
extension FoodSearchHistory: FoodSearchActionHandling {}
extension FoodSearchQuickAdd: FoodSearchActionHandling {}
extension BarcodeScan: FoodSearchActionHandling {}

@Reducer
public struct FoodSearch {
    public enum NavigationOrigin: Equatable, Sendable {
        case diaryPush
        case searchTab
    }

    @ObservableState
    public struct State: Equatable {
        public var catalog: FoodSearchQuery.State
        public var history: FoodSearchHistory.State
        public var quickAdd: FoodSearchQuickAdd.State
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
            quickAdd = FoodSearchQuickAdd.State(
                originDate: date,
                originMealSlot: mealSlot,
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
        case clearQuery
        case categorySuggestionSelected(CategorySuggestion)
        case selectRecent(item: RecentLogItem, quantity: NutritionQuantity?, origin: NavigationOrigin = .diaryPush)
        case quickAdd(item: RecentLogItem, quantity: NutritionQuantity?)
        case selectCatalogResult(id: String, origin: NavigationOrigin)
        case selectBarcodeProduct(origin: NavigationOrigin)
        case createBarcodeDraft(origin: NavigationOrigin)
        case catalog(FoodSearchQuery.Action)
        case history(FoodSearchHistory.Action)
        case quickAddFeature(FoodSearchQuickAdd.Action)
        case barcode(BarcodeScan.Action)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case selectedFood(
            id: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            generation: UInt64,
            origin: NavigationOrigin = .diaryPush,
        )
        case selectedMeal(
            id: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            quantity: NutritionQuantity,
            generation: UInt64,
            origin: NavigationOrigin = .diaryPush,
        )
        case createCustomFoodDraft(
            barcode: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            generation: UInt64,
            origin: NavigationOrigin = .diaryPush,
        )
        case sessionExpired(generation: UInt64)
        case diaryChanged(date: LocalDiaryDate, generation: UInt64)
        case diaryMutated(drafts: [LogSubmissionDraft], logs: [FoodLog], generation: UInt64)
    }

    private let catalogReducer = FoodSearchQuery()
    private let historyReducer = FoodSearchHistory()
    private let quickAddReducer = FoodSearchQuickAdd()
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

            case .clearQuery:
                clearQuery(&state)

            case let .categorySuggestionSelected(suggestion):
                categorySuggestionSelected(&state, suggestion: suggestion)

            case let .selectRecent(item, quantity, origin):
                selectRecent(&state, item: item, quantity: quantity, origin: origin)

            case let .quickAdd(item, quantity):
                run(
                    &state,
                    child: \.quickAdd,
                    action: .quickAdd(item, quantity),
                    reducer: quickAddReducer,
                    map: { .quickAddFeature($0) },
                )

            case let .selectCatalogResult(id, origin):
                selectCatalogResult(&state, id: id, origin: origin)

            case let .selectBarcodeProduct(origin):
                selectBarcodeProduct(&state, origin: origin)

            case let .createBarcodeDraft(origin):
                createBarcodeDraft(&state, origin: origin)

            case let .catalog(childAction):
                handleCatalogAction(&state, action: childAction)

            case let .history(childAction):
                handleHistoryAction(&state, action: childAction)

            case let .quickAddFeature(childAction):
                handleQuickAddAction(&state, action: childAction)

            case let .barcode(childAction):
                handleBarcodeAction(&state, action: childAction)

            case .delegate:
                .none
            }
        }
    }

    private func queryChanged(_ state: inout State, query: String) -> Effect<Action> {
        var effects: [Effect<Action>] = []
        effects.append(
            run(
                &state,
                child: \.catalog,
                action: .queryChanged(query),
                reducer: catalogReducer,
                map: { .catalog($0) },
            ),
        )

        if state.catalog.scope == .barcode {
            effects.append(
                run(
                    &state,
                    child: \.barcode,
                    action: .barcodeChanged(query),
                    reducer: barcodeReducer,
                    map: { .barcode($0) },
                ),
            )
        } else {
            effects.append(
                run(
                    &state,
                    child: \.history,
                    action: .categoryQueryChanged(query),
                    reducer: historyReducer,
                    map: { .history($0) },
                ),
            )
        }

        return .merge(effects)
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
        effects.append(
            run(
                &state,
                child: \.quickAdd,
                action: .contextChanged(originDate: date, mealSlot: mealSlot),
                reducer: quickAddReducer,
                map: { .quickAddFeature($0) },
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

    private func clearQuery(_ state: inout State) -> Effect<Action> {
        var effects: [Effect<Action>] = []

        effects.append(
            run(
                &state,
                child: \.catalog,
                action: .queryChanged(""),
                reducer: catalogReducer,
                map: { .catalog($0) },
            ),
        )
        effects.append(
            run(
                &state,
                child: \.history,
                action: .categoryQueryChanged(""),
                reducer: historyReducer,
                map: { .history($0) },
            ),
        )

        if !state.quickAdd.isBusy {
            effects.append(
                run(
                    &state,
                    child: \.quickAdd,
                    action: .dismissMessage,
                    reducer: quickAddReducer,
                    map: { .quickAddFeature($0) },
                ),
            )
        }

        return .merge(effects)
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
        origin: NavigationOrigin,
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
                origin: origin,
            ))
        }
    }

    private func selectBarcodeProduct(
        _ state: inout State,
        origin: NavigationOrigin,
    ) -> Effect<Action> {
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
                origin: origin,
            ))
        }
    }

    private func createBarcodeDraft(
        _ state: inout State,
        origin: NavigationOrigin,
    ) -> Effect<Action> {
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
                origin: origin,
            ))
        }
    }

    private func selectRecent(
        _ state: inout State,
        item: RecentLogItem,
        quantity: NutritionQuantity?,
        origin: NavigationOrigin,
    ) -> Effect<Action> {
        let generation = state.sessionGeneration
        switch item.item {
        case .adHoc:
            return .none
        case let .product(product):
            return .send(.delegate(.selectedFood(
                id: product.id,
                date: state.originDate,
                mealSlot: state.originMealSlot,
                generation: generation,
                origin: origin,
            )))
        case let .meal(meal):
            return .send(.delegate(.selectedMeal(
                id: meal.id,
                date: state.originDate,
                mealSlot: state.originMealSlot,
                quantity: quantity ?? item.quantity,
                generation: generation,
                origin: origin,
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
                origin: .diaryPush,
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

    private func handleQuickAddAction(
        _ state: inout State,
        action: FoodSearchQuickAdd.Action,
    ) -> Effect<Action> {
        let effect = run(
            &state,
            child: \.quickAdd,
            action: action,
            reducer: quickAddReducer,
            map: { .quickAddFeature($0) },
        )

        guard case let .delegate(delegate) = action else { return effect }

        switch delegate {
        case .logged:
            return effect

        case let .mutated(drafts, logs, sessionGeneration):
            guard sessionGeneration == state.sessionGeneration else { return effect }
            var effects: [Effect<Action>] = [
                effect,
                .send(.delegate(.diaryMutated(
                    drafts: drafts,
                    logs: logs,
                    generation: sessionGeneration,
                ))),
            ]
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
                    origin: .diaryPush,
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
                    origin: .diaryPush,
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

        @Environment(\.dynamicTypeSize) private var dynamicTypeSize

        @FocusState private var barcodeIsFocused: Bool
        private let onOpenMeals: (() -> Void)?

        private let scopeOptions: [SearchScopeOption]

        private let navigationOrigin: FoodSearch.NavigationOrigin

        public init(
            store: StoreOf<FoodSearch>,
            onOpenMeals: (() -> Void)? = nil,
            scopeOptions: [SearchScopeOption]? = nil,
            navigationOrigin: FoodSearch.NavigationOrigin = .diaryPush,
        ) {
            self.store = store
            self.onOpenMeals = onOpenMeals
            self.scopeOptions = scopeOptions ?? SearchScopeOption.allCases
            self.navigationOrigin = navigationOrigin
        }

        private var catalog: FoodSearchQuery.State {
            store.catalog
        }

        private var history: FoodSearchHistory.State {
            store.history
        }

        private var quickAddChild: FoodSearchQuickAdd.State {
            store.quickAdd
        }

        private var barcodeChild: BarcodeScan.State {
            store.barcode
        }

        private var usesAccessibilityLayout: Bool {
            dynamicTypeSize.isAccessibilitySize
        }

        public static var contextualScopes: [SearchScopeOption] {
            [.history, .custom, .all]
        }

        public var contextSubtitle: String {
            let date = catalog.originDate.diaryDisplayTitle()
            guard let slot = catalog.originMealSlot else { return date }
            return "\(date) · \(DiaryLabels.mealSlotName(slot))"
        }

        private var canQuickAdd: Bool {
            !quickAddChild.isBusy
        }

        public var body: some View {
            ScrollView {
                VStack(spacing: 0) {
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
                    scopePicker
                    if catalog.scope == .barcode {
                        barcodeField
                    } else {
                        searchField
                    }
                    if !history.visibleCategorySuggestions.isEmpty {
                        categorySuggestions
                    }
                    quickAddBanner
                    searchProgressRow
                    content
                }
            }
            .navigationTitle(String(localized: "search.title"))
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
                .task {
                    // A contextual host can inherit a scope that is not part of its
                    // picker (for example Barcode carried over from the full Search
                    // tab). Normalize such an inherited, invalid selection through the
                    // reducer's existing scope transition before the normal appearance
                    // load-if-needed pass. Full Search keeps every scope, so this only
                    // affects contextual hosts. Never normalize while a quick-add write
                    // is in flight, and never touch the current entry context.
                    if !store.quickAdd.isBusy,
                       !scopeOptions.contains(store.catalog.scope),
                       let initialScope = scopeOptions.first
                    {
                        store.send(.scopeChanged(initialScope))
                    }
                    store.send(.appeared)
                }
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
                    if !catalog.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       catalog.scope != .barcode
                    {
                        ToolbarItem(placement: .automatic) {
                            Button(String(localized: "search.clear")) {
                                store.send(.clearQuery)
                            }
                            .accessibilityIdentifier("search.clear")
                        }
                    }
                }
        }

        @ViewBuilder
        private var scopePicker: some View {
            if usesAccessibilityLayout {
                scopePickerControl.pickerStyle(.menu)
            } else {
                scopePickerControl.pickerStyle(.segmented)
            }
        }

        private var scopePickerControl: some View {
            Picker(
                String(localized: "search.scope.label"),
                selection: Binding(
                    get: { catalog.scope },
                    set: { store.send(.scopeChanged($0)) },
                ),
            ) {
                ForEach(scopeOptions, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .accessibilityIdentifier("search.scope")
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

        private var searchField: some View {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(
                    String(localized: "search.prompt"),
                    text: Binding(
                        get: { catalog.query },
                        set: { store.send(.queryChanged($0)) },
                    ),
                )
                .textFieldStyle(.plain)
                .font(.body)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .submitLabel(.search)
                .onSubmit { store.send(.searchSubmitted) }
                .accessibilityIdentifier("search.field")
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal)
            .padding(.top, 8)
        }

        private var barcodeField: some View {
            HStack(spacing: 8) {
                Image(systemName: "barcode.viewfinder")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(
                    String(localized: "search.barcode.prompt"),
                    text: Binding(
                        get: { barcodeChild.barcodeInput },
                        set: { store.send(.barcode(.barcodeChanged($0))) },
                    ),
                )
                .textFieldStyle(.plain)
                .font(.body.monospacedDigit())
                #if os(iOS)
                    .keyboardType(.numberPad)
                #endif
                    .lineLimit(1)
                    .submitLabel(.search)
                    .focused($barcodeIsFocused)
                    .onSubmit { submitBarcodeLookup() }
                    .accessibilityIdentifier("search.barcode.field")
                Button(String(localized: "search.barcode.lookup")) {
                    submitBarcodeLookup()
                }
                .buttonStyle(.borderedProminent)
                .disabled(barcodeChild.barcodeInput.isEmpty)
                .accessibilityIdentifier("search.barcode.lookupButton")
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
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
                            Text("\(suggestion.value) (\(suggestion.count))")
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
        private var quickAddBanner: some View {
            switch quickAddChild.phase {
            case .idle:
                EmptyView()
            case let .submitting(request):
                HStack(spacing: 8) {
                    ProgressView()
                    Text(String(localized: "search.quickAdd.saving"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.top, 8)
                .accessibilityIdentifier("search.quickAdd.progress.\(request.itemID)")
            case let .succeeded(receipt):
                HStack(spacing: 8) {
                    Label(
                        String(format: String(localized: "search.quickAdd.added"), receipt.itemName),
                        systemImage: "checkmark.circle.fill",
                    )
                    .font(.footnote)
                    .foregroundStyle(.green)
                    Spacer(minLength: 8)
                    Button {
                        store.send(.quickAddFeature(.dismissMessage))
                    } label: {
                        Image(systemName: "xmark")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "search.common.dismiss"))
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .accessibilityIdentifier("search.quickAdd.added")
            case let .failed(_, failure):
                HStack(spacing: 8) {
                    Label(failure.message, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button {
                        store.send(.quickAddFeature(.dismissMessage))
                    } label: {
                        Image(systemName: "xmark")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "search.common.dismiss"))
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .accessibilityIdentifier("search.quickAdd.error")
            }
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
                            store.send(.selectCatalogResult(id: result.id, origin: navigationOrigin))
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
                VStack(spacing: 12) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button(String(localized: "search.retry")) {
                        store.send(.history(.refreshRecents))
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("search.recents.retry")
                }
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
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    store.send(.selectRecent(item: item, quantity: nil, origin: navigationOrigin))
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if let brand = item.brand, !brand.isEmpty {
                            Text(brand)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Text(
                            String(
                                format: String(localized: "search.recents.lastUsed"),
                                item.lastUsedDate.formatted,
                            ),
                        )
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canOpen(item))
                .accessibilityIdentifier("search.recent.\(item.id)")

                quantityChips(for: item)
                if catalog.originMealSlot == nil {
                    Text(String(format: String(localized: "search.quickAdd.destination"),
                                item.mealSlot.map(DiaryLabels.mealSlotName)
                                    ?? String(localized: "foodDetail.mealSlot.none")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 8)
        }

        private func quantityChips(for item: RecentLogItem) -> some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    let quantities = item.topQuantities.isEmpty
                        ? [QuantityLogUsage(quantity: item.quantity, logCount: 1)]
                        : item.topQuantities
                    ForEach(Array(quantities.enumerated()), id: \.offset) { _, usage in
                        Button {
                            store.send(.quickAdd(item: item, quantity: usage.quantity))
                        } label: {
                            Label(
                                usage.quantity.described,
                                systemImage: "plus",
                            )
                            .font(.caption)
                            .lineLimit(1)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                        .disabled(!canQuickAdd)
                        .accessibilityLabel(
                            String(
                                format: String(localized: "search.quickAdd.quantity"),
                                usage.quantity.described,
                                item.name,
                            ),
                        )
                        .accessibilityIdentifier(
                            "search.quickAdd.\(item.id).\(usage.quantity.amount).\(usage.quantity.unit)",
                        )
                    }
                }
            }
        }

        /// Meal and product recents are openable; ad-hoc snapshots have no catalog
        /// identity or detail editor and stay quick-add-only. The parent owns the
        /// handoff; this is only the row's disabled state.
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
                ContentUnavailableView {
                    Label(
                        String(localized: "search.barcode.title"),
                        systemImage: "barcode",
                    )
                } description: {
                    Text(String(localized: "search.barcode.prompt"))
                }
                .accessibilityIdentifier("search.barcode.idle")
            case let .invalid(error):
                barcodeErrorView(message: error.message, canRetry: false)
            case .lookingUp:
                loadingView(identifier: "search.barcode.loading")
            case let .found(lookup):
                Button {
                    store.send(.selectBarcodeProduct(origin: navigationOrigin))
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
                    ContentUnavailableView {
                        Label(String(localized: "search.barcode.notFoundTitle"), systemImage: "barcode")
                    } description: {
                        Text(String(localized: "search.barcode.notFound"))
                    }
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
                .accessibilityIdentifier("search.barcode.notFound")
            case let .failed(_, error):
                barcodeErrorView(message: error.message, canRetry: error.canRetry)
            }
        }

        private func barcodeErrorView(message: String, canRetry: Bool) -> some View {
            VStack(spacing: 16) {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if canRetry {
                    Button(String(localized: "search.retry")) {
                        store.send(.barcode(.retrySubmitted))
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("search.retry")
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("search.error")
        }

        private func createBarcodeCustomFood() {
            store.send(.createBarcodeDraft(origin: navigationOrigin))
        }

        private func submitBarcodeLookup() {
            store.send(.barcode(.lookupSubmitted))
            barcodeIsFocused = false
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
            VStack(spacing: usesAccessibilityLayout ? 12 : 8) {
                ProgressView()
                Text(String(localized: "search.loading"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier(identifier)
        }

        private var emptyView: some View {
            VStack(spacing: usesAccessibilityLayout ? 12 : 8) {
                Image(systemName: "magnifyingglass")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(String(localized: "search.empty.noResults"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("search.empty")
        }

        private func errorView(message: String) -> some View {
            VStack(spacing: usesAccessibilityLayout ? 16 : 12) {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "search.retry")) {
                    store.send(.searchSubmitted)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("search.retry")
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding()
            .accessibilityIdentifier("search.error")
        }
    }
}
