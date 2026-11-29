import ComposableArchitecture
import Foundation
import SwiftUI

// Real TCA Library list + custom-food detail. Catalog CRUD only: the Library
// management surface intentionally has no new logging product route. Log writes
// belong to FoodLogCreateAdHoc/CustomFoodCreate through the shared writer.


/// Immutable owner context captured for a single feature request. Every async
/// metadata call carries it to the transport and back; a reply is accepted only
/// when the owner (account, generation, presentation) still matches.
/// Equatable success marker for a completed delete. `Void` is not `Equatable`,
/// which prevents synthesized `Equatable` for actions carrying `Result`.
public struct LibraryDeleteSucceeded: Equatable, Sendable {}

public struct RequestContext: Equatable, Sendable {
    public let accountID: String
    public let generation: UInt64
    public let presentationID: UUID
}

public enum RequestContextError: Error, Equatable, Sendable {
    /// The captured owner is no longer current; transport must not be called.
    case stale
}

public typealias RequestContextGuard = @MainActor @Sendable (RequestContext) -> Bool

public typealias LibraryLogSubmitHandler = @MainActor @Sendable (
    _ drafts: [LogSubmissionDraft],
    _ itemNames: [String],
    _ summary: String,
    _ accountID: String,
    _ generation: UInt64,
    _ completion: @escaping (LogSubmissionServiceResult) -> Void
) -> Void

/// Shared writer seam. `submit` is the existing app-shell generation-guarded
/// handler; no feature posts logs directly and nothing is replayed here.
public struct LibraryLogClient: Sendable {
    public var submit: LibraryLogSubmitHandler
    public var isCurrentOwner: @MainActor @Sendable (String, UInt64) -> Bool
    @MainActor
    public func submitAsync(
        drafts: [LogSubmissionDraft],
        names: [String],
        summary: String,
        accountID: String,
        generation: UInt64
    ) async -> LogSubmissionServiceResult {
        guard isCurrentOwner(accountID, generation) else { return .failure(.unauthorized) }
        return await withCheckedContinuation { continuation in
            submit(drafts, names, summary, accountID, generation) { result in
                continuation.resume(returning: result)
            }
        }
    }
}

/// Typed authoritative mutation record. Window builds the single
/// `DiaryMutationDelivery` from these fields; the writer must never flatten a
/// success to a void notification or rely on a retained coordinator callback.
public struct LibraryLoggedEvent: Equatable, Sendable {
    /// Existing per-logical-intent token (ad-hoc review ID / saved-food intent
    /// ID). It is context, not the mutation dedup ID: authoritative server rows
    /// and captured generation/account decide delivery identity.
    public let intentID: String
    public let drafts: [LogSubmissionDraft]
    public let logs: [FoodLog]
    public let accountID: String
    public let generation: UInt64
    public let date: LocalDiaryDate
    public let slot: MealSlot?
    public let presentationID: UUID
}

public enum LibraryFailure: Error, Equatable, Sendable {
    case unauthorized
    case notFound(String)
    case failed(String)
    case uncertain(String)
    case conflict(String)
    case rateLimited(Int?)

    public var message: String {
        switch self {
        case .unauthorized:
            return String(localized: "foodDetail.error.sessionExpired")
        case let .notFound(message), let .failed(message),
             let .uncertain(message), let .conflict(message):
            return message
        case .rateLimited:
            return String(localized: "foodDetail.error.rateLimited")
        }
    }

    public static func map(_ error: Error) -> LibraryFailure {
        if let serviceError = error as? CustomFoodServiceError {
            switch serviceError {
            case .unauthorized: return .unauthorized
            case let .notFound(message): return .notFound(message)
            case let .failed(message): return .failed(message)
            case let .uncertain(message): return .uncertain(message)
            case let .conflict(message): return .conflict(message)
            case let .rateLimited(retryAfter): return .rateLimited(retryAfter)
            }
        }
        return .failed(error.localizedDescription)
    }
}

@Reducer
public struct Library {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    @ObservableState
    public struct State: Equatable {
        public let accountID: String
        public let sessionGeneration: UInt64
        public let logContext: LibraryLogContext
        public let today: LocalDiaryDate
        public let presentationID: UUID

        public var phase: Phase = .loading
        public var foods: [CustomFood] = []
        public var refreshError: String?
        public var searchText = ""
        public var loadRequestID: UUID?
        public var detail: CustomFoodShow.State?

        public init(
            accountID: String,
            generation: UInt64,
            logContext: LibraryLogContext,
            today: LocalDiaryDate,
            presentationID: UUID = UUID()
        ) {
            self.accountID = accountID
            self.sessionGeneration = generation
            self.logContext = logContext
            self.today = today
            self.presentationID = presentationID
        }

        public var filteredFoods: [CustomFood] {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return foods }
            return foods.filter { food in
                food.name.localizedCaseInsensitiveContains(query)
                    || (food.brand?.localizedCaseInsensitiveContains(query) ?? false)
                    || food.categories.contains { $0.localizedCaseInsensitiveContains(query) }
            }
        }

        public var isLoading: Bool {
            if case .loading = phase { true } else { false }
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                presentationID: presentationID
            )
        }
    }

    public enum Action: Equatable, Sendable {
        case load
        case loadCompleted(requestID: UUID, context: RequestContext, result: Result<[CustomFood], LibraryFailure>)
        case refresh
        case searchChanged(String)
        case openDetail(id: String)
        case detailDismissed
        case detail(CustomFoodShow.Action)
        case removeFood(id: String)
        case foodSaved(id: String)
        case openCustomFoodEditor
        case openCreation(entry: FoodCreationEntry)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case openDetail(
            id: String, date: LocalDiaryDate, generation: UInt64, presentationID: UUID
        )
        case openEditor(
            mode: CustomFoodEditorMode, date: LocalDiaryDate, slot: MealSlot?,
            generation: UInt64, presentationID: UUID
        )
        case openCreation(
            entry: FoodCreationEntry, date: LocalDiaryDate, slot: MealSlot?,
            generation: UInt64, presentationID: UUID
        )
        case deleted(id: String, generation: UInt64)
        case sessionExpired(generation: UInt64)
        case dismiss(generation: UInt64)
    }

    public struct Client: Sendable {
        public var list: @Sendable (RequestContext) async throws -> [CustomFood]
        public var customFood: @Sendable (RequestContext, String) async throws -> CustomFood
        public var delete: @Sendable (RequestContext, String) async throws -> Void
        public static func live(
            service: any LibraryServicing,
            isCurrent: @escaping RequestContextGuard
        ) -> Self {
            func guardContext(_ context: RequestContext) async throws {
                guard await isCurrent(context) else { throw RequestContextError.stale }
            }
            return Self(
                list: { context in
                    try await guardContext(context)
                    return try await service.listCustomFoods()
                },
                customFood: { context, id in
                    try await guardContext(context)
                    return try await service.customFood(id: id)
                },
                delete: { context, id in
                    try await guardContext(context)
                    try await service.deleteCustomFood(id: id)
                }
            )
        }
    }

    @Dependency(\.libraryClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .load, .refresh:
                let requestID = uuid()
                state.loadRequestID = requestID
                if state.foods.isEmpty { state.phase = .loading }
                state.refreshError = nil
                let context = state.requestContext
                let client = self.client
                return .run { send in
                    do {
                        let foods = try await client.list(context)
                        await send(.loadCompleted(
                            requestID: requestID, context: context, result: .success(foods)
                        ))
                    } catch {
                        await send(.loadCompleted(
                            requestID: requestID,
                            context: context,
                            result: .failure(LibraryFailure.map(error))
                        ))
                    }
                }

            case let .loadCompleted(requestID, context, result):
                guard state.loadRequestID == requestID,
                      context == state.requestContext else { return .none }
                switch result {
                case let .success(foods):
                    state.foods = foods.sorted {
                        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                    }
                    state.phase = .loaded
                case let .failure(failure):
                    if case .unauthorized = failure {
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    }
                    if state.foods.isEmpty {
                        state.phase = .failed(failure.message)
                    } else {
                        state.refreshError = failure.message
                    }
                }
                return .none

            case let .searchChanged(text):
                state.searchText = text
                return .none

            case let .openDetail(id):
                let presentationID = uuid()
                state.detail = CustomFoodShow.State(
                    foodID: id,
                    accountID: state.accountID,
                    generation: state.sessionGeneration,
                    presentationID: presentationID
                )
                return .send(.delegate(.openDetail(
                    id: id,
                    date: state.logContext.date,
                    generation: state.sessionGeneration,
                    presentationID: presentationID
                )))

            case .detailDismissed:
                // A held DELETE must still be able to deliver its authoritative
                // list refresh to the parent; a swipe/back during the write
                // must not drop the optional child.
                if state.detail?.isDeleting == true { return .none }
                state.detail = nil
                return .none

            case let .removeFood(id):
                state.foods.removeAll { $0.id == id }
                if state.foods.isEmpty, case .loaded = state.phase { state.phase = .loaded }
                return .none

            case let .foodSaved(id):
                if state.detail?.foodID == id {
                    state.detail = nil
                }
                return .send(.refresh)

            case .openCustomFoodEditor:
                return .send(.delegate(.openEditor(
                    mode: .create,
                    date: state.logContext.date,
                    slot: state.logContext.mealSlot,
                    generation: state.sessionGeneration,
                    presentationID: uuid()
                )))

            case let .openCreation(entry):
                return .send(.delegate(.openCreation(
                    entry: entry,
                    date: state.logContext.date,
                    slot: state.logContext.mealSlot,
                    generation: state.sessionGeneration,
                    presentationID: uuid()
                )))

            case let .detail(childAction):
                guard var child = state.detail else { return .none }
                let childEffect = CustomFoodShow().reduce(into: &child, action: childAction)
                state.detail = child
                switch childAction {
                case let .delegate(.deleted(id, generation)):
                    guard generation == state.sessionGeneration else { return childEffect.map(Action.detail) }
                    state.foods.removeAll { $0.id == id }
                    state.detail = nil
                    return .merge(
                        childEffect.map(Action.detail),
                        .send(.delegate(.deleted(id: id, generation: generation)))
                    )
                case let .delegate(.edit(id, generation)):
                    guard generation == state.sessionGeneration else { return childEffect.map(Action.detail) }
                    return .merge(
                        childEffect.map(Action.detail),
                        .send(.delegate(.openEditor(
                            mode: .edit(id: id),
                            date: state.logContext.date,
                            slot: state.logContext.mealSlot,
                            generation: generation,
                            presentationID: uuid()
                        )))
                    )
                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else { return childEffect.map(Action.detail) }
                    return .merge(
                        childEffect.map(Action.detail),
                        .send(.delegate(.sessionExpired(generation: generation)))
                    )
                case .delegate:
                    break
                default:
                    break
                }
                return childEffect.map(Action.detail)

            case .delegate:
                return .none
            }
        }
    }
}

// MARK: - Custom food detail

extension DependencyValues {
    public var libraryClient: Library.Client {
        get { self[LibraryClientKey.self] }
        set { self[LibraryClientKey.self] = newValue }
    }

    public var libraryLogClient: LibraryLogClient {
        get { self[LibraryLogClientKey.self] }
        set { self[LibraryLogClientKey.self] = newValue }
    }
}

private enum LibraryClientKey: DependencyKey {
    static let liveValue: Library.Client = .init(
        list: { _ in [] },
        customFood: { _, _ in throw CustomFoodServiceError.notFound("unimplemented") },
        delete: { _, _ in }
    )
    static let testValue = liveValue
}

private enum LibraryLogClientKey: DependencyKey {
    static let liveValue: LibraryLogClient = LibraryLogClient(
        submit: { _, _, _, _, _, completion in
            completion(.failure(.failed(String(localized: "library.submission.unavailable"))))
        },
        isCurrentOwner: { _, _ in false }
    )
    static let testValue = liveValue
}


extension Library {
    public struct Content: View {
        @Bindable public var store: StoreOf<Library>

        private var searchFieldPlacement: SearchFieldPlacement {
    #if os(iOS)
            .navigationBarDrawer(displayMode: .always)
    #else
            .automatic
    #endif
        }

        public var body: some View {
            List {
                if let error = store.refreshError {
                    Section {
                        Text(error).foregroundStyle(.orange)
                    }
                }
                if store.isLoading && store.foods.isEmpty {
                    HStack {
                        ProgressView()
                        Text(String(localized: "library.loading"))
                    }
                    .accessibilityIdentifier("library.loading")
                } else if case let .failed(message) = store.phase, store.foods.isEmpty {
                    Section {
                        Text(message).foregroundStyle(.red)
                        Button(String(localized: "foodDetail.retry")) { store.send(.load) }
                            .accessibilityIdentifier("foodDetail.retry")
                    }
                } else if store.foods.isEmpty {
                    Text(String(localized: "library.empty"))
                        .accessibilityIdentifier("library.empty")
                } else if store.filteredFoods.isEmpty {
                    Text(String(localized: "library.search.empty"))
                        .accessibilityIdentifier("library.search.empty")
                } else {
                    ForEach(store.filteredFoods) { food in
                        Button {
                            store.send(.openDetail(id: food.id))
                        } label: {
                            VStack(alignment: .leading) {
                                Text(food.name)
                                if let brand = food.brand, !brand.isEmpty {
                                    Text(brand).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityIdentifier("library.row.\(food.id)")
                    }
                }
            }
            .searchable(
                text: Binding(
                    get: { store.searchText },
                    set: { store.send(.searchChanged($0)) }
                ),
                placement: searchFieldPlacement,
                prompt: Text(String(localized: "library.search.placeholder"))
            )
            .navigationTitle(String(localized: "library.title"))
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(String(localized: "library.add.custom")) {
                            store.send(.openCustomFoodEditor)
                        }
                        .accessibilityIdentifier("library.add.custom")
                        Button(String(localized: "library.createWithAI")) {
                            store.send(.openCreation(
                                entry: .assistant(purpose: .customFood, barcode: nil)
                            ))
                        }
                        .accessibilityIdentifier("library.createWithAI")
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(String(localized: "library.add"))
                    .accessibilityIdentifier("library.add")
                }
            }
            .refreshable { store.send(.refresh) }
            .onAppear { store.send(.load) }
            .navigationDestination(
                isPresented: Binding(
                    get: { store.detail != nil },
                    set: { if !$0 { store.send(.detailDismissed) } }
                )
            ) {
                IfLetStore(store.scope(state: \.detail, action: \.detail)) { detailStore in
                    CustomFoodShow.Content(store: detailStore)
                }
            }
        }
    }
}
