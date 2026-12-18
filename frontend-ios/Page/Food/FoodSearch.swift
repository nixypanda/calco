import ComposableArchitecture
import Foundation
import SwiftUI
import UIKit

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
        case adHocCreateWithAITapped
        case adHocEnterManuallyTapped
        case selectRecent(item: RecentLogItem)
        case selectCatalogResult(id: String)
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
        case createAdHocWithAI(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
        case enterAdHocManually(date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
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

            case .adHocCreateWithAITapped:
                adHocCreateWithAITapped(&state)

            case .adHocEnterManuallyTapped:
                adHocEnterManuallyTapped(&state)

            case let .selectRecent(item):
                selectRecent(&state, item: item)

            case let .selectCatalogResult(id):
                selectCatalogResult(&state, id: id)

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
        guard state.catalog.scope == .all || state.catalog.scope == .history,
              query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .merge(catalogEffect, categoriesEffect)
        }
        let recentsEffect = run(
            &state,
            child: \.history,
            action: .loadRecents,
            reducer: historyReducer,
            map: { .history($0) },
        )
        return .merge(catalogEffect, categoriesEffect, recentsEffect)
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
                    action: .scopeLeft,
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

        var effects: [Effect<Action>] = [Self.stopBarcodeWork(&state)]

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
        if case let .delegate(.sessionExpired(_, generation)) = action {
            guard generation == state.sessionGeneration else { return .none }
            return .send(.delegate(.sessionExpired(generation: generation)))
        }
        guard state.catalog.scope == .barcode else { return .none }
        return run(&state, child: \.barcode, action: action, reducer: barcodeReducer, map: { .barcode($0) })
    }

    static func stopBarcodeWork(_ state: inout State) -> Effect<Action> {
        BarcodeScan().stopWork(&state.barcode).map { .barcode($0) }
    }

    /// Called by the hosting tab after this reducer, in the same reducer turn.
    /// The accepted request token never outlives its originating context.
    static func takeBarcodeRoute(_ state: inout State, action: Action) -> Delegate? {
        guard state.catalog.scope == .barcode,
              case let .barcode(action) = action else { return nil }
        let date = state.originDate
        let slot = state.originMealSlot
        let generation = state.sessionGeneration
        switch action {
        case let .lookupResponse(id, _, .success(lookup)):
            guard state.barcode.consumeHit(requestID: id) else { return nil }
            return .selectedFood(
                id: lookup.product.id,
                date: date,
                mealSlot: slot,
                generation: generation,
                initialQuantity: nil,
                shortcuts: [],
                lookupNote: lookup.lookup.note,
            )
        case .createWithAI:
            guard case .notFound = state.barcode.lookup else { return nil }
            return .createAdHocWithAI(date: date, mealSlot: slot, generation: generation)
        case .enterManually:
            guard case .notFound = state.barcode.lookup else { return nil }
            return .enterAdHocManually(date: date, mealSlot: slot, generation: generation)
        default:
            return nil
        }
    }

    private func adHocCreateWithAITapped(_ state: inout State) -> Effect<Action> {
        guard state.catalog.scope != .barcode else { return .none }
        return .send(.delegate(.createAdHocWithAI(
            date: state.originDate,
            mealSlot: state.originMealSlot,
            generation: state.sessionGeneration,
        )))
    }

    private func adHocEnterManuallyTapped(_ state: inout State) -> Effect<Action> {
        guard state.catalog.scope != .barcode else { return .none }
        return .send(.delegate(.enterAdHocManually(
            date: state.originDate,
            mealSlot: state.originMealSlot,
            generation: state.sessionGeneration,
        )))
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
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.openURL) private var openURL
        @FocusState private var searchIsFocused: Bool
        @SwiftUI.State private var showsInlineScopes: Bool
        @SwiftUI.State private var inlineSearchIsFocused = false
        private let isAddFoodPage: Bool
        private let keepsScopesVisible: Bool
        private let onStopBarcode: ((UUID) -> Void)?
        private let onOpenMeals: (() -> Void)?
        private let scopes = SearchScopeOption.allCases

        public init(
            store: StoreOf<FoodSearch>,
            isAddFoodPage: Bool = false,
            keepsScopesVisible: Bool = false,
            onOpenMeals: (() -> Void)? = nil,
            onStopBarcode: ((UUID) -> Void)? = nil,
        ) {
            self.store = store
            self.isAddFoodPage = isAddFoodPage
            self.keepsScopesVisible = keepsScopesVisible
            _showsInlineScopes = SwiftUI.State(initialValue: keepsScopesVisible)
            self.onOpenMeals = onOpenMeals
            self.onStopBarcode = onStopBarcode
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
                Text("barcode.field")
            } else {
                Text("search.prompt")
            }
        }

        public var contextSubtitle: String {
            let date = catalog.originDate.diaryDisplayTitle()
            guard let slot = catalog.originMealSlot else { return date }
            return "\(date) · \(DiaryLabels.mealSlotName(slot))"
        }

        /// The system search field takes over the top bar on iPad, hiding the tab
        /// menu while focused, and its scope bar pushes the results down when it
        /// appears. The inline field stays put.
        private var usesInlineSearch: Bool {
            isAddFoodPage || keepsScopesVisible
        }

        public var body: some View {
            Group {
                if usesInlineSearch {
                    scrollContent.safeAreaInset(edge: .top, spacing: 0) {
                        inlineSearch
                    }
                } else {
                    scrollContent
                        .searchable(
                            text: searchText,
                            placement: .navigationBarDrawer(displayMode: .always),
                            prompt: searchPrompt,
                        )
                        .searchScopes(scopeBinding, activation: .onSearchPresentation) {
                            scopeOptions
                        }
                        .searchFocused($searchIsFocused)
                        .onSubmit(of: .search) { store.send(.searchSubmitted) }
                }
            }
            .navigationTitle(String(localized: "search.title"))
            .navigationBarTitleDisplayMode(.inline)
            .task { store.send(.appeared) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    stopBarcode(.backgrounded)
                }
            }
            .onDisappear { stopBarcode(.disappeared) }
            .toolbar {
                if let onOpenMeals, !keepsScopesVisible {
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

        private var scrollContent: some View {
            ScrollView {
                VStack(spacing: 0) {
                    loggingContext
                    if !history.visibleCategorySuggestions.isEmpty {
                        categorySuggestions
                    }
                    content
                    if catalog.scope != .barcode {
                        adHocSection
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }

        private var scopeOptions: some View {
            ForEach(scopes) { option in
                Text(option.title).tag(option)
            }
        }

        /// Toolbar search can outlive the popped Add Food page on iPhone and iPad,
        /// leaving its scope bar, field and keyboard over Diary. Keep it inside this page.
        private var inlineSearch: some View {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    InlineSearchBar(
                        text: searchText,
                        isFocused: $inlineSearchIsFocused,
                        placeholder: String(localized: catalog.scope == .barcode ? "barcode.field" : "search.prompt"),
                        keyboardType: catalog.scope == .barcode ? .asciiCapableNumberPad : .default,
                        lookupAccessory: catalog.scope == .barcode,
                        canLookup: !barcodeLookupDisabled,
                        onBeginEditing: { showsInlineScopes = true },
                        onSubmit: { store.send(.searchSubmitted) },
                        onLookup: { submitBarcodeLookup() },
                    )
                    .frame(height: 44)
                    if keepsScopesVisible, let onOpenMeals {
                        // The top bar sits under the tab menu on iPad, so the entry lives here.
                        Button {
                            onOpenMeals()
                        } label: {
                            Image(systemName: "square.stack.3d.up")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(String(localized: "meals.title"))
                        .accessibilityIdentifier("search.openMeals")
                    }
                }
                if showsInlineScopes {
                    Picker(selection: scopeBinding) {
                        scopeOptions
                    } label: {
                        searchPrompt
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("scopeBar")
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }

        private func dismissSearchKeyboard() {
            searchIsFocused = false
            inlineSearchIsFocused = false
            // The inline field resigns asynchronously, which loses the race with a
            // sheet appearing and brings the keyboard back when the sheet closes.
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil,
            )
        }

        private var barcodeLookupDisabled: Bool {
            barcodeChild.barcodeInput.isEmpty
                || barcodeChild.isBusy
                || barcodeChild.isScanning
        }

        private func submitBarcodeLookup() {
            dismissSearchKeyboard()
            store.send(.searchSubmitted)
        }

        private func stopBarcode(_ action: BarcodeScan.Action) {
            guard let id = barcodeChild.activeWorkID else { return }
            if let onStopBarcode {
                onStopBarcode(id)
            } else {
                store.send(.barcode(action))
            }
        }

        private var loggingContext: some View {
            HStack(spacing: 8) {
                Label(
                    String(format: String(localized: "search.loggingContext"), contextSubtitle),
                    systemImage: "calendar",
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("search.loggingContext")
                if catalog.isSearching, catalog.scope != .barcode, !catalog.results.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityIdentifier("search.loading.inline")
                }
                Spacer(minLength: 0)
            }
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
                    resultsPlaceholder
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
                            dismissSearchKeyboard()
                            store.send(.selectCatalogResult(id: result.id))
                        },
                    )
                    Divider().padding(.leading)
                }
            }
            .accessibilityIdentifier("search.results")
        }

        /// First-query loading keeps the results region in place with three
        /// representative rows. It deliberately carries neither `search.results`
        /// nor any `search.result.<id>` identifier.
        private var resultsPlaceholder: some View {
            LazyVStack(spacing: 0) {
                ForEach(0 ..< 3, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Placeholder")
                            .font(.body)
                        Text("Placeholder")
                            .font(.subheadline)
                        Text("Placeholder")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .redacted(reason: .placeholder)
                    if index < 2 {
                        Divider().padding(.leading)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "search.loading"))
            .accessibilityIdentifier("search.loading")
        }

        @ViewBuilder
        private var recentsContent: some View {
            switch history.recents {
            case .idle:
                idleView
            case .loading:
                let items = history.recents.visibleItems
                if items.isEmpty {
                    recentsPlaceholder
                } else {
                    recentsList(items, isLoading: true)
                }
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

        private func recentsList(_ items: [RecentLogItem], isLoading: Bool = false) -> some View {
            LazyVStack(spacing: 0) {
                recentsHeader(isLoading: isLoading)
                ForEach(items) { item in
                    recentRow(item)
                    Divider().padding(.leading)
                }
            }
            .accessibilityIdentifier("search.recents")
        }

        private func recentsHeader(isLoading: Bool = false) -> some View {
            let title = String(localized: "search.recents.title")
            return HStack(spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.top, 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                isLoading
                    ? "\(title), \(String(localized: "search.loading"))"
                    : title,
            )
        }

        /// A recents refresh with no prior rows keeps the real section header
        /// and three representative rows instead of a full-region spinner.
        private var recentsPlaceholder: some View {
            LazyVStack(spacing: 0) {
                recentsHeader()
                ForEach(0 ..< 3, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Placeholder")
                            .font(.body)
                        Text("Placeholder")
                            .font(.subheadline)
                        Text("Placeholder")
                            .font(.subheadline)
                        Text("Placeholder")
                            .font(.caption)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .redacted(reason: .placeholder)
                    if index < 2 {
                        Divider().padding(.leading)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "search.loading"))
            .accessibilityIdentifier("search.recents.loading")
        }

        private func recentRow(_ item: RecentLogItem) -> some View {
            Button {
                dismissSearchKeyboard()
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

        private var adHocSection: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "search.adHoc.title"))
                    .font(.subheadline.weight(.semibold))
                Text(String(localized: "search.adHoc.description"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                actionButton(
                    String(localized: "library.createWithAI"),
                    systemImage: "sparkles",
                    identifier: "search.adHoc.createWithAI",
                ) {
                    dismissSearchKeyboard()
                    store.send(.adHocCreateWithAITapped)
                }
                .buttonStyle(.borderedProminent)
                actionButton(
                    String(localized: "barcode.notFound.enterManually"),
                    systemImage: "square.and.pencil",
                    identifier: "search.adHoc.enterManually",
                ) {
                    dismissSearchKeyboard()
                    store.send(.adHocEnterManuallyTapped)
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("search.adHoc")
        }

        private var barcodeContent: some View {
            VStack(alignment: .leading, spacing: 12) {
                barcodeControls
                cameraContent
                barcodeLookupContent
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }

        private var barcodeControls: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { scanControl; lookupControl }
                VStack(spacing: 8) { scanControl; lookupControl }
            }
        }

        private var scanControl: some View {
            actionButton(
                barcodeChild.isScanning
                    ? String(localized: "barcode.cancel")
                    : String(localized: "barcode.scan"),
                systemImage: barcodeChild.isScanning ? "xmark" : "barcode.viewfinder",
                identifier: barcodeChild.isScanning
                    ? "search.barcode.cancelButton" : "search.barcode.scanButton",
            ) {
                dismissSearchKeyboard()
                if barcodeChild.isScanning {
                    store.send(.barcode(.cancelScan))
                } else {
                    store.send(.barcode(.scanTapped))
                }
            }
            .buttonStyle(.bordered)
        }

        private var lookupControl: some View {
            actionButton(
                String(localized: "search.barcode.lookup"),
                systemImage: "magnifyingglass",
                identifier: "search.barcode.lookupButton",
            ) {
                submitBarcodeLookup()
            }
            .buttonStyle(.borderedProminent)
            .disabled(barcodeLookupDisabled)
        }

        @ViewBuilder
        private var cameraContent: some View {
            switch barcodeChild.camera {
            case .idle:
                EmptyView()
            case .preparing:
                HStack {
                    ProgressView()
                    Text("barcode.camera.starting")
                }
            case let .active(id):
                BarcodeCameraView(
                    hint: String(localized: "barcode.camera.guide"),
                    accessibilityLabel: String(localized: "barcode.camera.preview"),
                    onDetected: { store.send(.barcode(.detected($0, sessionID: id))) },
                    onFailure: { store.send(.barcode(.cameraFailed($0, sessionID: id))) },
                )
                .framedPreview
                .id(id)
            case let .failed(problem):
                Notice(message: cameraMessage(problem), tone: .info, messageIdentifier: "search.barcode.cameraMessage")
                if problem == .denied {
                    actionButton(
                        String(localized: "barcode.camera.openSettings"),
                        systemImage: "gearshape",
                        identifier: "search.barcode.openSettings",
                    ) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }

        private func cameraMessage(_ problem: BarcodeScan.CameraProblem) -> String {
            switch problem {
            case .unsupported: String(localized: "barcode.camera.unsupported")
            case .unavailable, .scanner(.becameUnavailable): String(localized: "barcode.camera.unavailable")
            case .denied: String(localized: "barcode.camera.denied")
            case .restricted: String(localized: "barcode.camera.restricted")
            case .scanner(.couldNotStart): String(localized: "barcode.camera.failed")
            }
        }

        @ViewBuilder
        private var barcodeLookupContent: some View {
            switch barcodeChild.lookup {
            case .idle:
                if !barcodeChild.isScanning {
                    ContentState(kind: .empty(
                        title: String(localized: "search.barcode.title"),
                        message: String(localized: "search.barcode.prompt"),
                        systemImage: "barcode",
                        action: nil,
                    ))
                    .accessibilityIdentifier("search.barcode.idle")
                }
            case let .invalid(error):
                barcodeErrorView(message: error.message)
            case .lookingUp, .opening:
                loadingView(identifier: "search.barcode.loading")
            case .notFound:
                Text("barcode.notFound.title")
                    .font(.headline)
                    .accessibilityIdentifier("search.barcode.notFound")
                VStack(alignment: .leading, spacing: 8) {
                    Text("barcode.notFound.adHoc.title").font(.subheadline.weight(.semibold))
                    Text("barcode.notFound.adHoc.description").foregroundStyle(.secondary)
                    actionButton(
                        String(localized: "library.createWithAI"),
                        systemImage: "sparkles",
                        identifier: "search.barcode.createWithAI",
                    ) {
                        dismissSearchKeyboard()
                        store.send(.barcode(.createWithAI))
                    }
                    .buttonStyle(.bordered)
                    actionButton(
                        String(localized: "barcode.notFound.enterManually"),
                        systemImage: "square.and.pencil",
                        identifier: "search.barcode.enterManually",
                    ) {
                        dismissSearchKeyboard()
                        store.send(.barcode(.enterManually))
                    }
                    .buttonStyle(.bordered)
                }
            case let .failed(_, error):
                barcodeErrorView(message: error.message)
            }
        }

        private func actionButton(
            _ title: String,
            systemImage: String,
            identifier: String,
            action: @escaping () -> Void,
        ) -> some View {
            Button(action: action) {
                Label(title, systemImage: systemImage)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier(identifier)
        }

        private func barcodeErrorView(message: String) -> some View {
            ContentState(kind: .failed(message: message, retry: nil))
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("search.error")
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

private struct InlineSearchBar: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let placeholder: String
    let keyboardType: UIKeyboardType
    let lookupAccessory: Bool
    let canLookup: Bool
    let onBeginEditing: () -> Void
    let onSubmit: () -> Void
    let onLookup: () -> Void

    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.searchTextField.accessibilityIdentifier = "search.inline.field"
        bar.searchTextField.returnKeyType = .search
        bar.delegate = context.coordinator
        return bar
    }

    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.parent = self
        if bar.text != text {
            bar.text = text
        }
        bar.placeholder = placeholder
        if bar.searchTextField.keyboardType != keyboardType {
            bar.searchTextField.keyboardType = keyboardType
            bar.searchTextField.reloadInputViews()
        }
        if lookupAccessory != context.coordinator.hasLookupAccessory {
            context.coordinator.hasLookupAccessory = lookupAccessory
            if lookupAccessory {
                bar.searchTextField.inputAccessoryView = context.coordinator.makeLookupAccessory()
            } else {
                bar.searchTextField.inputAccessoryView = nil
                context.coordinator.lookupItem = nil
            }
            if bar.searchTextField.isFirstResponder {
                bar.searchTextField.reloadInputViews()
            }
        }
        context.coordinator.lookupItem?.isEnabled = canLookup
        if !isFocused, bar.searchTextField.isFirstResponder {
            // Resigning here synchronously re-enters SwiftUI's responder graph
            // while it is updating, causing an AttributeGraph cycle.
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak bar] in
                guard !coordinator.parent.isFocused else { return }
                bar?.searchTextField.resignFirstResponder()
            }
        }
    }

    static func dismantleUIView(_ bar: UISearchBar, coordinator _: Coordinator) {
        bar.delegate = nil
        bar.searchTextField.resignFirstResponder()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: InlineSearchBar
        var hasLookupAccessory = false
        var lookupItem: UIBarButtonItem?

        init(_ parent: InlineSearchBar) {
            self.parent = parent
        }

        func makeLookupAccessory() -> UIToolbar {
            let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
            toolbar.autoresizingMask = .flexibleWidth
            let item = UIBarButtonItem(
                title: String(localized: "search.barcode.lookup"),
                style: .prominent,
                target: self,
                action: #selector(lookupTapped),
            )
            item.accessibilityIdentifier = "search.barcode.keyboardLookup"
            toolbar.items = [UIBarButtonItem(systemItem: .flexibleSpace), item]
            lookupItem = item
            return toolbar
        }

        @objc func lookupTapped() {
            parent.onLookup()
        }

        func searchBarTextDidBeginEditing(_: UISearchBar) {
            parent.isFocused = true
            parent.onBeginEditing()
        }

        func searchBarTextDidEndEditing(_: UISearchBar) {
            if parent.isFocused {
                parent.isFocused = false
            }
        }

        func searchBar(_: UISearchBar, textDidChange searchText: String) {
            parent.text = searchText
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.searchTextField.resignFirstResponder()
            parent.onSubmit()
        }
    }
}
