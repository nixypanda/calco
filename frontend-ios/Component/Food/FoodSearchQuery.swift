import ComposableArchitecture
import Foundation

public struct FoodSearchClient: Sendable {
    public var search: @Sendable (
        _ query: String,
        _ scope: SearchScopeOption,
        _ offset: Int,
    ) async throws -> LogItemSearchPage

    public static func live(service: any FoodSearchServicing) -> Self {
        Self { query, scope, offset in
            try await service.searchLogItems(query: query, scope: scope, offset: offset, limit: 25)
        }
    }

    public static let unimplemented = Self(
        search: { _, _, _ in
            fatalError("Unimplemented: FoodSearchClient.search")
        },
    )
}

private enum FoodSearchClientKey: DependencyKey {
    static let liveValue: FoodSearchClient = .unimplemented
    static let testValue: FoodSearchClient = .unimplemented
}

public extension DependencyValues {
    var foodSearchClient: FoodSearchClient {
        get { self[FoodSearchClientKey.self] }
        set { self[FoodSearchClientKey.self] = newValue }
    }
}

@Reducer
public struct FoodSearchQuery {
    public enum LoadMore: Equatable, Sendable {
        case idle
        case loading(requestID: UUID)
        case failed(message: String)
    }

    public enum Phase: Equatable, Sendable {
        case idle(query: String, scope: SearchScopeOption, results: [LogItemSearchResult])
        case debouncing(
            requestID: UUID,
            query: String,
            scope: SearchScopeOption,
            previousResults: [LogItemSearchResult],
        )
        case loading(
            requestID: UUID,
            query: String,
            scope: SearchScopeOption,
            previousResults: [LogItemSearchResult],
        )
        case loaded(
            requestID: UUID,
            query: String,
            scope: SearchScopeOption,
            results: [LogItemSearchResult],
        )
        case failed(
            requestID: UUID,
            query: String,
            scope: SearchScopeOption,
            message: String,
            pose: RingoFailurePose? = nil,
            previousResults: [LogItemSearchResult],
        )

        public var query: String {
            switch self {
            case let .idle(query, _, _),
                 let .debouncing(_, query, _, _),
                 let .loading(_, query, _, _),
                 let .loaded(_, query, _, _),
                 let .failed(_, query, _, _, _, _):
                query
            }
        }

        public var scope: SearchScopeOption {
            switch self {
            case let .idle(_, scope, _),
                 let .debouncing(_, _, scope, _),
                 let .loading(_, _, scope, _),
                 let .loaded(_, _, scope, _),
                 let .failed(_, _, scope, _, _, _):
                scope
            }
        }

        public var results: [LogItemSearchResult] {
            switch self {
            case let .idle(_, _, results),
                 let .loaded(_, _, _, results):
                results
            case let .debouncing(_, _, _, previousResults),
                 let .loading(_, _, _, previousResults),
                 let .failed(_, _, _, _, _, previousResults):
                previousResults
            }
        }
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public var originDate: LocalDiaryDate
        public var originMealSlot: MealSlot?
        public let sessionGeneration: UInt64
        public var phase: Phase
        public var selectedResultID: String?
        public var nextOffset: Int?
        public var loadMore: LoadMore

        public var query: String {
            phase.query
        }

        public var scope: SearchScopeOption {
            phase.scope
        }

        public var results: [LogItemSearchResult] {
            phase.results
        }

        public var isSearching: Bool {
            switch phase {
            case .debouncing, .loading: true
            case .idle, .loaded, .failed: false
            }
        }

        public init(
            originDate: LocalDiaryDate,
            originMealSlot: MealSlot? = nil,
            query: String = "",
            scope: SearchScopeOption = .all,
            sessionGeneration: UInt64,
        ) {
            self.originDate = originDate
            self.originMealSlot = originMealSlot
            self.sessionGeneration = sessionGeneration
            phase = .idle(query: query, scope: scope, results: [])
            selectedResultID = nil
            nextOffset = nil
            loadMore = .idle
        }

        init(
            originDate: LocalDiaryDate,
            originMealSlot: MealSlot? = nil,
            phase: Phase,
            sessionGeneration: UInt64 = 0,
            selectedResultID: String? = nil,
            nextOffset: Int? = nil,
            loadMore: LoadMore = .idle,
        ) {
            self.originDate = originDate
            self.originMealSlot = originMealSlot
            self.sessionGeneration = sessionGeneration
            self.phase = phase
            self.selectedResultID = selectedResultID
            self.nextOffset = nextOffset
            self.loadMore = loadMore
        }
    }

    public enum Action: Equatable, Sendable {
        case queryChanged(String)
        case searchSubmitted
        case scopeChanged(SearchScopeOption)
        case updateContext(date: LocalDiaryDate, mealSlot: MealSlot?)
        case appeared
        case selectResult(LogItemSearchResult)
        case searchDebounced(requestID: UUID, query: String, scope: SearchScopeOption)
        case resultReceived(
            requestID: UUID,
            query: String,
            scope: SearchScopeOption,
            result: Result<LogItemSearchPage, FoodSearchServiceError>,
        )
        case loadMoreRequested
        case loadMoreReceived(
            requestID: UUID,
            result: Result<LogItemSearchPage, FoodSearchServiceError>,
        )
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case selectedFood(id: String, date: LocalDiaryDate, mealSlot: MealSlot?, generation: UInt64)
        case selectedMeal(
            id: String,
            name: String,
            date: LocalDiaryDate,
            mealSlot: MealSlot?,
            generation: UInt64,
        )
        case sessionExpired(generation: UInt64)
    }

    private enum CancelID: Hashable {
        case debounce
        case search
        case loadMore
    }

    @Dependency(\.foodSearchClient) private var foodSearchClient
    @Dependency(\.uuid) private var uuid
    @Dependency(\.continuousClock) private var clock

    public init() {}

    private static let debounceNanoseconds: UInt64 = 300_000_000

    public var body: some Reducer<State, Action> {
        Reduce { state, action in handle(&state, action: action) }
    }

    /// The browse rule: an empty query is only searchable in a browsable scope.
    private func canSearch(_ query: String, _ scope: SearchScopeOption) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || scope.isBrowsable
    }

    /// One shared "start loading" path for submit, scope change, debounce and
    /// browse. Cancels any in-flight debounce/load-more and the previous search.
    private func startLoading(
        _ state: inout State,
        requestID: UUID,
        rawQuery: String,
        scope: SearchScopeOption,
    ) -> Effect<Action> {
        let previousResults = state.phase.results
        state.phase = .loading(
            requestID: requestID,
            query: rawQuery,
            scope: scope,
            previousResults: previousResults,
        )
        state.selectedResultID = nil
        state.nextOffset = nil
        state.loadMore = .idle
        let normalizedQuery = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        return .merge(
            .cancel(id: CancelID.debounce),
            .cancel(id: CancelID.loadMore),
            .run { send in
                do {
                    let page = try await foodSearchClient.search(normalizedQuery, scope, 0)
                    await send(.resultReceived(
                        requestID: requestID,
                        query: rawQuery,
                        scope: scope,
                        result: .success(page),
                    ))
                } catch let error as FoodSearchServiceError {
                    await send(.resultReceived(
                        requestID: requestID,
                        query: rawQuery,
                        scope: scope,
                        result: .failure(error),
                    ))
                } catch {
                    await send(.resultReceived(
                        requestID: requestID,
                        query: rawQuery,
                        scope: scope,
                        result: .failure(FoodSearchServiceError(foodSearchErrorMessage(error))),
                    ))
                }
            }
            .cancellable(id: CancelID.search, cancelInFlight: true),
        )
    }

    /// Leaves the loaded state: rows are dropped, pending work is cancelled.
    private func cancelWork(
        _ state: inout State,
        query: String,
        scope: SearchScopeOption,
    ) -> Effect<Action> {
        resetToIdle(&state, query: query, scope: scope)
        return .merge(
            .cancel(id: CancelID.debounce),
            .cancel(id: CancelID.search),
            .cancel(id: CancelID.loadMore),
        )
    }

    private func resetToIdle(_ state: inout State, query: String, scope: SearchScopeOption) {
        state.phase = .idle(query: query, scope: scope, results: [])
        state.selectedResultID = nil
        state.nextOffset = nil
        state.loadMore = .idle
    }

    func handle(_ state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .queryChanged(newQuery):
            guard state.query != newQuery else { return .none }
            let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmed.isEmpty {
                if state.scope.isBrowsable {
                    return startLoading(
                        &state,
                        requestID: uuid(),
                        rawQuery: newQuery,
                        scope: state.scope,
                    )
                }
                return cancelWork(&state, query: newQuery, scope: state.scope)
            }

            let requestID = uuid()
            let requestScope = state.scope
            let previousResults = state.phase.results
            state.phase = .debouncing(
                requestID: requestID,
                query: newQuery,
                scope: requestScope,
                previousResults: previousResults,
            )
            state.selectedResultID = nil
            state.nextOffset = nil
            state.loadMore = .idle

            return .merge(
                .cancel(id: CancelID.loadMore),
                .cancel(id: CancelID.search),
                .run { send in
                    do {
                        try await clock.sleep(for: .nanoseconds(Self.debounceNanoseconds))
                    } catch {
                        return
                    }
                    await send(.searchDebounced(requestID: requestID, query: newQuery, scope: requestScope))
                }
                .cancellable(id: CancelID.debounce, cancelInFlight: true),
            )

        case .searchSubmitted:
            let rawQuery = state.query
            guard canSearch(rawQuery, state.scope) else {
                return cancelWork(&state, query: rawQuery, scope: state.scope)
            }
            return startLoading(&state, requestID: uuid(), rawQuery: rawQuery, scope: state.scope)

        case let .scopeChanged(newScope):
            guard newScope != state.scope else { return .none }

            state.selectedResultID = nil
            let rawQuery = state.query
            state.phase = .idle(query: rawQuery, scope: newScope, results: [])
            state.nextOffset = nil
            state.loadMore = .idle

            if canSearch(rawQuery, newScope) {
                return startLoading(&state, requestID: uuid(), rawQuery: rawQuery, scope: newScope)
            }
            return .merge(
                .cancel(id: CancelID.debounce),
                .cancel(id: CancelID.search),
                .cancel(id: CancelID.loadMore),
            )

        case let .updateContext(date, mealSlot):
            guard state.originDate != date || state.originMealSlot != mealSlot else {
                return .none
            }
            state.originDate = date
            state.originMealSlot = mealSlot
            state.selectedResultID = nil

            let trimmed = state.query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if state.scope.isBrowsable {
                    return startLoading(
                        &state,
                        requestID: uuid(),
                        rawQuery: state.query,
                        scope: state.scope,
                    )
                }
                return cancelWork(&state, query: state.query, scope: state.scope)
            }
            return .none

        case .appeared:
            guard state.scope.isBrowsable, case .idle = state.phase else { return .none }
            return startLoading(&state, requestID: uuid(), rawQuery: state.query, scope: state.scope)

        case let .selectResult(result):
            guard state.results.contains(where: { $0.listID == result.listID }) else { return .none }
            state.selectedResultID = result.listID
            let date = state.originDate
            let mealSlot = state.originMealSlot
            let generation = state.sessionGeneration
            switch result {
            case let .product(product, _):
                return .send(.delegate(.selectedFood(
                    id: product.id,
                    date: date,
                    mealSlot: mealSlot,
                    generation: generation,
                )))
            case let .meal(meal, _):
                return .send(.delegate(.selectedMeal(
                    id: meal.id,
                    name: meal.name,
                    date: date,
                    mealSlot: mealSlot,
                    generation: generation,
                )))
            }

        case let .searchDebounced(requestID, query, scope):
            guard case let .debouncing(currentRequestID, currentQuery, currentScope, _) = state.phase,
                  currentRequestID == requestID,
                  currentQuery == query,
                  currentScope == scope
            else {
                return .none
            }
            guard canSearch(query, scope) else {
                return cancelWork(&state, query: query, scope: scope)
            }
            return startLoading(&state, requestID: requestID, rawQuery: query, scope: scope)

        case let .resultReceived(requestID, query, scope, result):
            guard case let .loading(loadingRequestID, loadingQuery, loadingScope, previousResults) = state.phase,
                  loadingRequestID == requestID,
                  loadingQuery == query,
                  loadingScope == scope
            else {
                return .none
            }

            switch result {
            case let .success(page):
                var seen = Set<String>()
                let results = page.items.filter { seen.insert($0.listID).inserted }
                state.phase = .loaded(
                    requestID: requestID,
                    query: query,
                    scope: scope,
                    results: results,
                )
                state.nextOffset = page.nextOffset
                state.selectedResultID = nil
                return .none

            case let .failure(error):
                if isCancelledFoodSearchError(error as Error) {
                    resetToIdle(&state, query: query, scope: scope)
                    return .none
                }

                if isUnauthorizedFoodSearchError(error as Error) {
                    resetToIdle(&state, query: "", scope: scope)
                    return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                }

                let message = foodSearchErrorMessage(error as Error)
                state.phase = .failed(
                    requestID: requestID,
                    query: query,
                    scope: scope,
                    message: message.isEmpty ? String(localized: "search.error.generic") : message,
                    pose: .from(error),
                    previousResults: previousResults,
                )
                state.selectedResultID = nil
                return .none
            }

        case .loadMoreRequested:
            guard case let .loaded(_, query, scope, _) = state.phase,
                  let nextOffset = state.nextOffset
            else {
                return .none
            }
            if case .loading = state.loadMore {
                return .none
            }

            let requestID = uuid()
            state.loadMore = .loading(requestID: requestID)
            let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

            return .run { send in
                do {
                    let page = try await foodSearchClient.search(normalizedQuery, scope, nextOffset)
                    await send(.loadMoreReceived(requestID: requestID, result: .success(page)))
                } catch let error as FoodSearchServiceError {
                    await send(.loadMoreReceived(requestID: requestID, result: .failure(error)))
                } catch {
                    await send(.loadMoreReceived(
                        requestID: requestID,
                        result: .failure(FoodSearchServiceError(foodSearchErrorMessage(error))),
                    ))
                }
            }
            .cancellable(id: CancelID.loadMore, cancelInFlight: true)

        case let .loadMoreReceived(requestID, result):
            guard case let .loading(currentRequestID) = state.loadMore,
                  currentRequestID == requestID,
                  case let .loaded(loadedRequestID, query, scope, results) = state.phase
            else {
                return .none
            }

            switch result {
            case let .success(page):
                var seen = Set(results.map(\.listID))
                var appended = results
                for item in page.items where seen.insert(item.listID).inserted {
                    appended.append(item)
                }
                state.phase = .loaded(
                    requestID: loadedRequestID,
                    query: query,
                    scope: scope,
                    results: appended,
                )
                state.nextOffset = page.items.isEmpty ? nil : page.nextOffset
                state.loadMore = .idle
                return .none

            case let .failure(error):
                if isCancelledFoodSearchError(error as Error) {
                    state.loadMore = .idle
                    return .none
                }

                if isUnauthorizedFoodSearchError(error as Error) {
                    resetToIdle(&state, query: "", scope: scope)
                    return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                }

                let message = foodSearchErrorMessage(error as Error)
                state.loadMore = .failed(
                    message: message.isEmpty ? String(localized: "search.error.generic") : message,
                )
                return .none
            }

        case .delegate:
            return .none
        }
    }
}
