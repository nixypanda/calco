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
        public var isScannerPresented = false
        public var pendingScannerRoute: Delegate?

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
        case scanTapped
        case scannerCloseRequested
        case scannerDismissed
        case selectRecent(item: RecentLogItem)
        case selectSearchResult(LogItemSearchResult)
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
            name: String?,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            quantity: NutritionQuantity?,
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

            case .scanTapped:
                scanTapped(&state)

            case .scannerCloseRequested:
                scannerCloseRequested(&state)

            case .scannerDismissed:
                scannerDismissed(&state)

            case let .selectRecent(item):
                selectRecent(&state, item: item)

            case let .selectSearchResult(result):
                selectSearchResult(&state, result: result)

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
        let catalogEffect = run(
            &state,
            child: \.catalog,
            action: .queryChanged(query),
            reducer: catalogReducer,
            map: { .catalog($0) },
        )
        let categoriesEffect = categoryQueryEffect(&state, query: query)
        guard state.catalog.scope.showsRecents,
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
        effects.append(categoryQueryEffect(&state, query: query))
        return .merge(effects)
    }

    private func scopeChanged(_ state: inout State, scope: SearchScopeOption) -> Effect<Action> {
        guard state.catalog.scope != scope else { return .none }

        var effects: [Effect<Action>] = []

        effects.append(
            run(
                &state,
                child: \.catalog,
                action: .scopeChanged(scope),
                reducer: catalogReducer,
                map: { .catalog($0) },
            ),
        )

        let query = state.catalog.query
        effects.append(categoryQueryEffect(&state, query: query))
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           scope.showsRecents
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
        state.isScannerPresented = false
        state.pendingScannerRoute = nil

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
        if state.catalog.scope.showsRecents {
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

    /// Meals carry no categories, so My Meals neither shows nor requests them.
    private func categoryQueryEffect(_ state: inout State, query: String) -> Effect<Action> {
        run(
            &state,
            child: \.history,
            action: .categoryQueryChanged(state.catalog.scope == .myMeals ? "" : query),
            reducer: historyReducer,
            map: { .history($0) },
        )
    }

    private func appeared(_ state: inout State) -> Effect<Action> {
        state.catalog.selectedResultID = nil
        let catalogEffect = run(
            &state,
            child: \.catalog,
            action: .appeared,
            reducer: catalogReducer,
            map: { .catalog($0) },
        )
        guard state.catalog.scope.showsRecents else {
            return catalogEffect
        }
        let recentsEffect = run(
            &state,
            child: \.history,
            action: .loadRecents,
            reducer: historyReducer,
            map: { .history($0) },
        )
        return .merge(catalogEffect, recentsEffect)
    }

    private func categorySuggestionSelected(
        _ state: inout State,
        suggestion: CategorySuggestion,
    ) -> Effect<Action> {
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

    private func selectSearchResult(
        _ state: inout State,
        result: LogItemSearchResult,
    ) -> Effect<Action> {
        let date = state.originDate
        let mealSlot = state.originMealSlot
        let generation = state.sessionGeneration
        return run(
            &state,
            child: \.catalog,
            action: .selectResult(result),
            reducer: catalogReducer,
            map: { .catalog($0) },
        )
        .map { action in
            guard case let .catalog(.delegate(delegate)) = action else {
                return action
            }
            switch delegate {
            case let .selectedFood(selectedID, _, _, delegateGeneration):
                guard delegateGeneration == generation else { return action }
                return .delegate(.selectedFood(
                    id: selectedID,
                    date: date,
                    mealSlot: mealSlot,
                    generation: delegateGeneration,
                    initialQuantity: nil,
                    shortcuts: [],
                    lookupNote: nil,
                ))
            case let .selectedMeal(selectedID, name, _, _, delegateGeneration):
                guard delegateGeneration == generation else { return action }
                return .delegate(.selectedMeal(
                    id: selectedID,
                    name: name,
                    date: date,
                    mealSlot: mealSlot,
                    quantity: nil,
                    generation: delegateGeneration,
                ))
            case .sessionExpired:
                return action
            }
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
                name: meal.name,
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
        case let .selectedMeal(id, name, date, mealSlot, generation):
            guard generation == state.sessionGeneration else { return effect }
            delegateEffect = .send(.delegate(.selectedMeal(
                id: id,
                name: name,
                date: date,
                mealSlot: mealSlot,
                quantity: nil,
                generation: generation,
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
        guard state.isScannerPresented else { return .none }
        let effect = run(&state, child: \.barcode, action: action, reducer: barcodeReducer, map: { .barcode($0) })
        guard let route = Self.barcodeRoute(&state, action: action) else { return effect }
        state.pendingScannerRoute = route
        state.isScannerPresented = false
        return effect
    }

    static func stopBarcodeWork(_ state: inout State) -> Effect<Action> {
        BarcodeScan().stopWork(&state.barcode).map { .barcode($0) }
    }

    private func scanTapped(_ state: inout State) -> Effect<Action> {
        // A parked route is waiting for the sheet's onDismiss; reopening now
        // would reset the child and strand the hit.
        guard !state.isScannerPresented, state.pendingScannerRoute == nil else { return .none }
        let stop = BarcodeScan()
            .stopWork(&state.barcode, clearSettled: true)
            .map { Action.barcode($0) }
        _ = barcodeReducer.handle(&state.barcode, action: .barcodeChanged(""))
        state.isScannerPresented = true
        return .merge(stop, handleBarcodeAction(&state, action: .scanTapped))
    }

    private func scannerCloseRequested(_ state: inout State) -> Effect<Action> {
        state.isScannerPresented = false
        return .none
    }

    private func scannerDismissed(_ state: inout State) -> Effect<Action> {
        // A system-driven onDismiss can arrive without the binding setter
        // having sent scannerCloseRequested.
        state.isScannerPresented = false
        let stop = Self.stopBarcodeWork(&state)
        guard let route = state.pendingScannerRoute else { return stop }
        state.pendingScannerRoute = nil
        return .merge(stop, .send(.delegate(route)))
    }

    /// The accepted request token never outlives its originating context.
    /// The route is parked until the scanner sheet finishes dismissing.
    private static func barcodeRoute(_ state: inout State, action: BarcodeScan.Action) -> Delegate? {
        guard state.isScannerPresented else { return nil }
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
        guard !state.isScannerPresented else { return .none }
        return .send(.delegate(.createAdHocWithAI(
            date: state.originDate,
            mealSlot: state.originMealSlot,
            generation: state.sessionGeneration,
        )))
    }

    private func adHocEnterManuallyTapped(_ state: inout State) -> Effect<Action> {
        guard !state.isScannerPresented else { return .none }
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
        @SwiftUI.State private var showsInlineScopes: Bool
        @SwiftUI.State private var inlineSearchIsFocused = false
        @SwiftUI.State private var scannerSearchIsFocused = false
        private let keepsScopesVisible: Bool
        private let onStopBarcode: ((UUID) -> Void)?
        private let scopes = SearchScopeOption.allCases

        public init(
            store: StoreOf<FoodSearch>,
            keepsScopesVisible: Bool = false,
            onStopBarcode: ((UUID) -> Void)? = nil,
        ) {
            self.store = store
            self.keepsScopesVisible = keepsScopesVisible
            _showsInlineScopes = SwiftUI.State(initialValue: keepsScopesVisible)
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
            Binding(
                get: { store.catalog.query },
                set: { newText in
                    guard newText != store.catalog.query else { return }
                    store.send(.queryChanged(newText))
                },
            )
        }

        private var barcodeText: Binding<String> {
            Binding(
                get: { store.barcode.barcodeInput },
                set: { newText in
                    guard newText != store.barcode.barcodeInput else { return }
                    store.send(.barcode(.barcodeChanged(newText)))
                },
            )
        }

        private var searchPlaceholder: String {
            switch catalog.scope {
            case .myFoods: String(localized: "search.prompt.myFoods")
            case .myMeals: String(localized: "search.prompt.myMeals")
            case .all, .history: String(localized: "search.prompt")
            }
        }

        private var searchPrompt: Text {
            Text(searchPlaceholder)
        }

        public var contextSubtitle: String {
            let date = catalog.originDate.diaryDisplayTitle()
            guard let slot = catalog.originMealSlot else { return date }
            return "\(date) · \(DiaryLabels.mealSlotName(slot))"
        }

        /// The system search field would take over the top bar on iPad, hiding the
        /// tab menu while focused, and its scope bar pushes the results down when
        /// it appears. The inline field stays put.
        public var body: some View {
            scrollContent
                .safeAreaInset(edge: .top, spacing: 0) {
                    inlineSearch
                }
                .navigationTitle(String(localized: "search.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Section {
                                Button {
                                    dismissSearchKeyboard()
                                    store.send(.adHocEnterManuallyTapped)
                                } label: {
                                    Label(
                                        String(localized: "foodCreation.manually"),
                                        systemImage: "square.and.pencil",
                                    )
                                }
                                .accessibilityIdentifier("search.adHoc.enterManually")
                                Button {
                                    dismissSearchKeyboard()
                                    store.send(.adHocCreateWithAITapped)
                                } label: {
                                    Label(
                                        String(localized: "foodCreation.usingAI"),
                                        systemImage: "sparkles",
                                    )
                                }
                                .accessibilityIdentifier("search.adHoc.createWithAI")
                            } header: {
                                Text(String(localized: "foodCreation.customFoodLogTitle"))
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(String(localized: "search.add"))
                        .accessibilityIdentifier("search.add")
                    }
                }
                .task { store.send(.appeared) }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        stopBarcode(.backgrounded)
                    }
                }
                .onDisappear { stopBarcode(.disappeared) }
                .sheet(
                    isPresented: scannerPresented,
                    onDismiss: { store.send(.scannerDismissed) },
                    content: { scannerSheet },
                )
        }

        private var scannerPresented: Binding<Bool> {
            Binding(
                get: { store.isScannerPresented },
                set: { presented in
                    if !presented {
                        store.send(.scannerCloseRequested)
                    }
                },
            )
        }

        private var scrollContent: some View {
            ScrollView {
                VStack(spacing: 0) {
                    loggingContext
                    if catalog.scope != .myMeals, !history.visibleCategorySuggestions.isEmpty {
                        categorySuggestions
                    }
                    content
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
            VStack(spacing: Spacing.s) {
                HStack(spacing: Spacing.s) {
                    InlineSearchBar(
                        text: searchText,
                        isFocused: $inlineSearchIsFocused,
                        placeholder: searchPlaceholder,
                        keyboardType: .default,
                        lookupAccessory: false,
                        canLookup: true,
                        onBeginEditing: { showsInlineScopes = true },
                        onSubmit: { store.send(.searchSubmitted) },
                        onLookup: {},
                    )
                    Button {
                        dismissSearchKeyboard()
                        store.send(.scanTapped)
                    } label: {
                        Image(systemName: "barcode.viewfinder")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(String(localized: "search.scanBarcode"))
                    .accessibilityIdentifier("search.scanBarcode")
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
            .padding(.bottom, Spacing.s)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }

        private var scannerSheet: some View {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        InlineSearchBar(
                            text: barcodeText,
                            isFocused: $scannerSearchIsFocused,
                            placeholder: String(localized: "barcode.field"),
                            fieldIdentifier: "search.barcode.field",
                            keyboardType: .asciiCapableNumberPad,
                            lookupAccessory: true,
                            canLookup: !barcodeLookupDisabled,
                            onBeginEditing: {},
                            onSubmit: submitBarcodeLookup,
                            onLookup: submitBarcodeLookup,
                        )
                        barcodeContent
                    }
                    .padding(.horizontal)
                }
                .navigationTitle(String(localized: "search.scanner.title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) {
                            store.send(.scannerCloseRequested)
                        }
                        .accessibilityIdentifier("search.scanner.cancel")
                    }
                }
            }
        }

        private func dismissSearchKeyboard() {
            inlineSearchIsFocused = false
            scannerSearchIsFocused = false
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
            store.send(.barcode(.lookupSubmitted))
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
            HStack(spacing: Spacing.s) {
                Label(
                    String(format: String(localized: "search.loggingContext"), contextSubtitle),
                    systemImage: "calendar",
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("search.loggingContext")
                if catalog.isSearching, !catalog.results.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityIdentifier("search.loading.inline")
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.top, Spacing.s)
        }

        private var categorySuggestions: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.s) {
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
                            .numeral(.caption)
                            .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("search.category.\(suggestion.value)")
                    }
                }
                .padding(.horizontal)
            }
            .padding(.top, Spacing.s)
            .accessibilityIdentifier("search.categories")
        }

        @ViewBuilder
        private var content: some View {
            if !catalog.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !catalog.scope.showsRecents
            {
                textResultsContent
            } else {
                recentsContent
            }
        }

        @ViewBuilder
        private var textResultsContent: some View {
            switch catalog.phase {
            case .idle:
                if catalog.scope.showsRecents {
                    recentsContent
                } else {
                    idleView
                }
            case .debouncing, .loading:
                if catalog.results.isEmpty {
                    resultsPlaceholder
                } else {
                    resultsView(catalog.results)
                }
            case .loaded:
                if catalog.results.isEmpty {
                    if catalog.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        browseEmptyView
                    } else {
                        emptyView
                    }
                } else {
                    resultsView(catalog.results)
                }
            case let .failed(_, _, _, message, pose, _):
                errorView(message: message, pose: pose)
            }
        }

        /// Empty-query My Foods / My Meals, where an empty list means "nothing
        /// saved yet" rather than "no search matches".
        @ViewBuilder
        private var browseEmptyView: some View {
            switch catalog.scope {
            case .myFoods:
                emptyState(
                    title: String(localized: "search.myFoods.empty"),
                    systemImage: "fork.knife",
                    identifier: "search.myFoods.empty",
                )
            case .myMeals:
                emptyState(
                    title: String(localized: "search.myMeals.empty"),
                    systemImage: "square.stack.3d.up",
                    identifier: "search.myMeals.empty",
                )
            case .all, .history:
                emptyView
            }
        }

        /// Empty states sit on a card so the mascot has breathing room. The
        /// minimum height centres short states, while the flexible frame lets
        /// Dynamic Type grow the card instead of clipping it.
        private func emptyCard(@ViewBuilder content: () -> some View) -> some View {
            content()
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Spacing.xl)
                .padding(.vertical, Spacing.l)
                .frame(minHeight: 240, alignment: .center)
                .background(
                    RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous)
                        .fill(FamilyPalette.card),
                )
                .padding(.horizontal, Spacing.l)
                .padding(.vertical, Spacing.m)
        }

        private func emptyState(title: String, systemImage: String, identifier: String) -> some View {
            emptyCard {
                ContentState(kind: .empty(
                    title: title,
                    message: nil,
                    systemImage: systemImage,
                    action: nil,
                    mascot: .empty,
                ))
                .accessibilityIdentifier(identifier)
            }
        }

        private func resultsView(_ items: [LogItemSearchResult]) -> some View {
            LazyVStack(spacing: 0) {
                LazyVStack(spacing: 0) {
                    ForEach(items, id: \.listID) { result in
                        SearchResultRow(
                            result: result,
                            showsKindPill: catalog.scope != .myMeals,
                            onSelect: {
                                dismissSearchKeyboard()
                                store.send(.selectSearchResult(result))
                            },
                        )
                        .onAppear {
                            if result.listID == items.last?.listID {
                                store.send(.catalog(.loadMoreRequested))
                            }
                        }
                        if result.listID != items.last?.listID {
                            Divider().padding(.leading)
                        }
                    }
                }
                .searchCard()
                loadMoreFooter
            }
            .accessibilityIdentifier("search.results")
        }

        @ViewBuilder
        private var loadMoreFooter: some View {
            switch catalog.loadMore {
            case .idle:
                EmptyView()
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .padding()
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("search.loadMore.loading")
            case .failed:
                Button {
                    store.send(.catalog(.loadMoreRequested))
                } label: {
                    Text(String(localized: "search.loadMore.retry"))
                        .font(.subheadline)
                }
                .buttonStyle(.bordered)
                .padding()
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("search.loadMore.retry")
            }
        }

        /// First-query loading keeps the results region in place with three
        /// representative rows. It deliberately carries neither `search.results`
        /// nor any `search.result.<id>` identifier.
        private var resultsPlaceholder: some View {
            LazyVStack(spacing: 0) {
                ForEach(0 ..< 3, id: \.self) { index in
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Text("Placeholder")
                            .font(.body)
                        Text("Placeholder")
                            .font(.subheadline)
                        Text("Placeholder")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, Spacing.s)
                    .redacted(reason: .placeholder)
                    if index < 2 {
                        Divider().padding(.leading)
                    }
                }
            }
            .searchCard()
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
            case let .failed(_, _, _, message, pose):
                ContentState.loadFailure(
                    message: message,
                    pose: pose,
                    retry: UiAction(
                        String(localized: "search.retry"),
                        identifier: "search.recents.retry",
                        prominence: .bordered,
                    ) { store.send(.history(.refreshRecents)) },
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            }
        }

        private func recentsList(_ items: [RecentLogItem], isLoading: Bool = false) -> some View {
            LazyVStack(spacing: 0) {
                recentsHeader(isLoading: isLoading)
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        recentRow(item)
                        if item.id != items.last?.id {
                            Divider().padding(.leading)
                        }
                    }
                }
                .searchCard()
            }
            .accessibilityIdentifier("search.recents")
        }

        private func recentsHeader(isLoading: Bool = false) -> some View {
            let title = String(localized: "search.recents.title")
            return HStack(spacing: Spacing.s) {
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
            .padding(.top, Spacing.m)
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
            VStack(spacing: 0) {
                recentsHeader()
                VStack(spacing: 0) {
                    ForEach(0 ..< 3, id: \.self) { index in
                        VStack(alignment: .leading, spacing: Spacing.xs) {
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
                        .padding(.vertical, Spacing.s)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .redacted(reason: .placeholder)
                        if index < 2 {
                            Divider().padding(.leading)
                        }
                    }
                }
                .searchCard()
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
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                        Text(item.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if case .meal = item.item {
                            LogItemKindPill()
                        }
                    }
                    if let brand = item.brand, !brand.isEmpty {
                        Text(brand)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(item.quantity.described)
                        .numeral(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(
                        String(
                            format: String(localized: "search.recents.lastUsed"),
                            item.lastUsedDate.shortDisplayTitle(),
                        ),
                    )
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal)
                .padding(.vertical, Spacing.s)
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

        private var barcodeContent: some View {
            VStack(alignment: .leading, spacing: Spacing.m) {
                barcodeControls
                cameraContent
                barcodeLookupContent
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }

        private var barcodeControls: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) { scanControl; lookupControl }
                VStack(spacing: Spacing.s) { scanControl; lookupControl }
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
                HStack(spacing: Spacing.s) {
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
                VStack(alignment: .leading, spacing: Spacing.s) {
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
                ContentState.loadFailure(
                    message: error.message,
                    pose: .from(error),
                    retry: UiAction(
                        String(localized: "diary.common.retry"),
                        identifier: "search.barcode.retry",
                        isDisabled: barcodeLookupDisabled,
                    ) { submitBarcodeLookup() },
                )
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("search.error")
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
            VStack(alignment: .leading, spacing: Spacing.s) {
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
            emptyCard {
                ContentState(kind: .empty(
                    title: String(localized: "search.empty.noResults"),
                    message: nil,
                    systemImage: "magnifyingglass",
                    action: nil,
                    mascot: .empty,
                ))
                .accessibilityIdentifier("search.empty")
            }
        }

        private func errorView(message: String, pose: RingoFailurePose?) -> some View {
            ContentState.loadFailure(
                message: message,
                pose: pose,
                retry: UiAction(
                    String(localized: "search.retry"),
                    identifier: "search.retry",
                    prominence: .prominent,
                ) { store.send(.searchSubmitted) },
            )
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
    var fieldIdentifier: String = "search.inline.field"
    let keyboardType: UIKeyboardType
    let lookupAccessory: Bool
    let canLookup: Bool
    let onBeginEditing: () -> Void
    let onSubmit: () -> Void
    let onLookup: () -> Void

    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.searchTextField.accessibilityIdentifier = fieldIdentifier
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

    /// UIKit's own space above and below the field inside the bar.
    private static let barMargins: CGFloat = 20

    /// The field grows with Dynamic Type and spills over the title above and
    /// the scopes below any shorter frame. The page supplies its own spacing,
    /// so only the field's height is claimed: 44 pt at the default size.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView bar: UISearchBar, context _: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let fitting = bar.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: max(44, fitting - Self.barMargins))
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

private extension View {
    func searchCard() -> some View {
        background(FamilyPalette.card)
            .clipShape(RoundedRectangle(cornerRadius: CornerRadius.card, style: .continuous))
            .padding(.horizontal)
            .padding(.top, Spacing.s)
    }
}
