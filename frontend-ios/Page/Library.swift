import ComposableArchitecture
import Foundation
import SwiftUI

/// `Void` is not `Equatable`, so use a success marker to synthesize equality for result actions.
public struct LibraryDeleteSucceeded: Equatable, Sendable {}

public struct RequestContext: Equatable, Sendable {
    public let accountID: String
    public let generation: UInt64
    public let presentationID: UUID
}

enum RequestContextError: Error, Equatable, Sendable {
    case stale
}

public typealias RequestContextGuard = @MainActor @Sendable (RequestContext) -> Bool

public typealias LibraryLogSubmitHandler = @MainActor @Sendable (
    _ drafts: [LogSubmissionDraft],
    _ accountID: String,
    _ generation: UInt64,
    _ completion: @escaping (LogSubmissionServiceResult) -> Void,
) -> Void

public struct LibraryLogClient: Sendable {
    public var submit: LibraryLogSubmitHandler
    public var isCurrentOwner: @MainActor @Sendable (String, UInt64) -> Bool
    @MainActor
    public func submitAsync(
        drafts: [LogSubmissionDraft],
        accountID: String,
        generation: UInt64,
    ) async -> LogSubmissionServiceResult {
        guard isCurrentOwner(accountID, generation) else { return .failure(.unauthorized) }
        return await withCheckedContinuation { continuation in
            submit(drafts, accountID, generation) { result in
                continuation.resume(returning: result)
            }
        }
    }
}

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
            String(localized: "foodDetail.error.sessionExpired")
        case let .notFound(message), let .failed(message),
             let .uncertain(message), let .conflict(message):
            message
        case .rateLimited:
            String(localized: "foodDetail.error.rateLimited")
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
        case loading
        case loaded
        case failed(String)
    }

    public enum ListDelete: Equatable, Sendable {
        case confirming(id: String)
        case deleting(id: String, requestID: UUID)
        case delivering(id: String)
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
        public var editor: FoodEditor.State?
        /// Split presentation only: after an edit save, recreate the detail
        /// instead of clearing it (compact Save returns to the list).
        public var editorSaveReturnsToDetail = false
        public var listDelete: ListDelete?
        public var deleteError: String?

        public init(
            accountID: String,
            generation: UInt64,
            logContext: LibraryLogContext,
            today: LocalDiaryDate,
            presentationID: UUID = UUID(),
        ) {
            self.accountID = accountID
            sessionGeneration = generation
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
            if case .loading = phase {
                true
            } else {
                false
            }
        }

        public var isListDeleteActive: Bool {
            listDelete != nil
        }

        public var isConfirmingListDelete: Bool {
            if case .confirming = listDelete {
                true
            } else {
                false
            }
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                presentationID: presentationID,
            )
        }
    }

    public enum Action: Equatable, Sendable {
        case load
        case loadCompleted(requestID: UUID, context: RequestContext, result: Result<[CustomFood], LibraryFailure>)
        case refresh
        case searchChanged(String)
        case deleteRequested(id: String)
        case cancelListDelete
        case confirmListDelete
        case listDeleteCompleted(
            requestID: UUID,
            context: RequestContext,
            result: Result<LibraryDeleteSucceeded, LibraryFailure>,
        )
        case clearListDeleteError
        case openDetail(id: String)
        case editorSaveReturnsToDetailChanged(Bool)
        case detailDismissed
        case detail(CustomFoodShow.Action)
        case editor(FoodEditor.Action)
        case editorDismissed
        case removeFood(id: String)
        case foodSaved(id: String)
        case openCustomFoodEditor
        case openCreation(entry: FoodCreationEntry)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case openEditor(
            mode: CustomFoodEditorMode, date: LocalDiaryDate, slot: MealSlot?,
            generation: UInt64, presentationID: UUID,
        )
        case openCreation(
            entry: FoodCreationEntry, date: LocalDiaryDate, slot: MealSlot?,
            generation: UInt64, presentationID: UUID,
        )
        case deleted(id: String, generation: UInt64)
        case sessionExpired(generation: UInt64)
    }

    public struct Client: Sendable {
        public var list: @Sendable (RequestContext) async throws -> [CustomFood]
        public var customFood: @Sendable (RequestContext, String) async throws -> CustomFood
        public var delete: @Sendable (RequestContext, String) async throws -> Void
        public static func live(
            service: any LibraryServicing,
            isCurrent: @escaping RequestContextGuard,
        ) -> Self {
            @Sendable func guardContext(_ context: RequestContext) async throws {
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
                },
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
                guard state.listDelete == nil else { return .none }
                let requestID = uuid()
                state.loadRequestID = requestID
                // Re-loads after a successful load (even an empty one) are
                // silent refreshes: keep showing the loaded/empty state
                // instead of flashing the full-screen spinner on every
                // reappearance. Only cold loads and failure retries spin.
                if state.foods.isEmpty, case .failed = state.phase {
                    state.phase = .loading
                }
                state.refreshError = nil
                let context = state.requestContext
                let client = client
                return .run { send in
                    do {
                        let foods = try await client.list(context)
                        await send(.loadCompleted(
                            requestID: requestID, context: context, result: .success(foods),
                        ))
                    } catch {
                        await send(.loadCompleted(
                            requestID: requestID,
                            context: context,
                            result: .failure(LibraryFailure.map(error)),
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

            case let .deleteRequested(id):
                guard state.listDelete == nil,
                      state.foods.contains(where: { $0.id == id }) else { return .none }
                state.deleteError = nil
                state.listDelete = .confirming(id: id)
                return .none

            case .cancelListDelete:
                guard case .confirming = state.listDelete else { return .none }
                state.listDelete = nil
                return .none

            case .confirmListDelete:
                guard case let .confirming(id) = state.listDelete else { return .none }
                // A load that was already in flight can no longer describe the
                // post-delete list; reject its completion even before the
                // DELETE result arrives.
                state.loadRequestID = nil
                let requestID = uuid()
                state.listDelete = .deleting(id: id, requestID: requestID)
                let context = state.requestContext
                let client = client
                return .run { send in
                    do {
                        try await client.delete(context, id)
                        await send(.listDeleteCompleted(
                            requestID: requestID,
                            context: context,
                            result: .success(LibraryDeleteSucceeded()),
                        ))
                    } catch {
                        await send(.listDeleteCompleted(
                            requestID: requestID,
                            context: context,
                            result: .failure(LibraryFailure.map(error)),
                        ))
                    }
                }

            case let .listDeleteCompleted(requestID, context, result):
                guard case let .deleting(id, pendingRequestID) = state.listDelete,
                      requestID == pendingRequestID,
                      context == state.requestContext else { return .none }
                switch result {
                case .success, .failure(.notFound):
                    state.listDelete = .delivering(id: id)
                    return .send(.delegate(.deleted(
                        id: id, generation: state.sessionGeneration,
                    )))
                case .failure(.unauthorized):
                    state.listDelete = nil
                    return .send(.delegate(.sessionExpired(
                        generation: state.sessionGeneration,
                    )))
                case .failure(.uncertain):
                    state.listDelete = nil
                    state.deleteError = String(localized: "library.delete.uncertain")
                    return .send(.refresh)
                case let .failure(failure):
                    state.listDelete = nil
                    state.deleteError = failure.message
                    return .none
                }

            case .clearListDeleteError:
                state.deleteError = nil
                return .none

            case let .editorSaveReturnsToDetailChanged(enabled):
                state.editorSaveReturnsToDetail = enabled
                return .none

            case let .openDetail(id):
                guard state.listDelete == nil, state.detail?.isDeleting != true else { return .none }
                // Split sidebar stays visible while an editor is presented;
                // never orphan a leave-guarded editor behind a new detail.
                guard state.editor?.isLeaveGuarded != true else { return .none }
                state.editor = nil
                let presentationID = uuid()
                state.detail = CustomFoodShow.State(
                    foodID: id,
                    accountID: state.accountID,
                    generation: state.sessionGeneration,
                    presentationID: presentationID,
                )
                return .none

            case .detailDismissed:
                // A held DELETE must still be able to deliver its authoritative
                // list refresh to the parent; a swipe/back during the write
                // must not drop the optional child.
                if state.detail?.isDeleting == true || state.editor?.isLeaveGuarded == true {
                    return .none
                }
                state.editor = nil
                state.detail = nil
                return .none

            case let .removeFood(id):
                state.foods.removeAll { $0.id == id }
                if state.foods.isEmpty, case .loaded = state.phase {
                    state.phase = .loaded
                }
                return .none

            case let .foodSaved(id):
                if state.detail?.foodID == id {
                    state.detail = nil
                }
                return .send(.refresh)

            case .openCustomFoodEditor:
                guard state.listDelete == nil else { return .none }
                return .send(.delegate(.openEditor(
                    mode: .create,
                    date: state.logContext.date,
                    slot: state.logContext.mealSlot,
                    generation: state.sessionGeneration,
                    presentationID: uuid(),
                )))

            case let .openCreation(entry):
                guard state.listDelete == nil else { return .none }
                return .send(.delegate(.openCreation(
                    entry: entry,
                    date: state.logContext.date,
                    slot: state.logContext.mealSlot,
                    generation: state.sessionGeneration,
                    presentationID: uuid(),
                )))

            case let .detail(childAction):
                guard state.detail != nil else { return .none }
                switch childAction {
                case let .delegate(.deleted(id, generation)):
                    guard generation == state.sessionGeneration else { return .none }
                    state.foods.removeAll { $0.id == id }
                    if state.detail?.foodID == id {
                        state.detail = nil
                        if state.editor?.foodID == id {
                            state.editor = nil
                        }
                    }
                    return .send(.delegate(.deleted(id: id, generation: generation)))
                case let .delegate(.edit(id, generation)):
                    guard generation == state.sessionGeneration,
                          state.detail?.foodID == id, state.editor == nil else { return .none }
                    state.editor = FoodEditor.State(
                        mode: .edit(id: id),
                        accountID: state.accountID,
                        generation: generation,
                        presentationID: uuid(),
                    )
                    return .none
                case let .delegate(.sessionExpired(generation)):
                    guard generation == state.sessionGeneration else { return .none }
                    return .send(.delegate(.sessionExpired(generation: generation)))
                case .delegate:
                    break
                default:
                    break
                }
                return .none

            case .editorDismissed:
                guard state.editor?.isLeaveGuarded != true else { return .none }
                state.editor = nil
                return .none

            case let .editor(.delegate(.saved(id, generation, presentationID))):
                guard let editor = state.editor,
                      generation == state.sessionGeneration,
                      presentationID == editor.presentationID else { return .none }
                state.editor = nil
                if state.editorSaveReturnsToDetail, state.detail?.foodID == id {
                    // Split: swap back to a freshly loaded Show for the saved
                    // food. Compact keeps foodSaved's clear-detail semantics.
                    state.detail = CustomFoodShow.State(
                        foodID: id,
                        accountID: state.accountID,
                        generation: generation,
                        presentationID: uuid(),
                    )
                    return .send(.refresh)
                }
                return .send(.foodSaved(id: id))

            case .editor(.delegate(.discarded)):
                guard let editor = state.editor,
                      !editor.isSaving, editor.savedFoodID == nil else { return .none }
                state.editor = nil
                return .none

            case let .editor(.delegate(.sessionExpired(generation))):
                guard generation == state.sessionGeneration else { return .none }
                return .send(.delegate(.sessionExpired(generation: generation)))

            case .editor:
                return .none

            case let .delegate(delegate):
                if case let .deleted(id, generation) = delegate {
                    guard case let .delivering(deliveringID) = state.listDelete,
                          deliveringID == id,
                          generation == state.sessionGeneration else { return .none }
                    state.listDelete = nil
                    state.foods.removeAll { $0.id == id }
                    if state.detail?.foodID == id {
                        state.detail = nil
                        if state.editor?.foodID == id {
                            state.editor = nil
                        }
                    }
                }
                return .none
            }
        }
        .ifLet(\.detail, action: \.detail) { CustomFoodShow() }
        .ifLet(\.editor, action: \.editor) { FoodEditor() }
    }
}

public extension DependencyValues {
    var libraryClient: Library.Client {
        get { self[LibraryClientKey.self] }
        set { self[LibraryClientKey.self] = newValue }
    }

    var libraryLogClient: LibraryLogClient {
        get { self[LibraryLogClientKey.self] }
        set { self[LibraryLogClientKey.self] = newValue }
    }
}

private enum LibraryClientKey: DependencyKey {
    static let liveValue: Library.Client = .init(
        list: { _ in [] },
        customFood: { _, _ in throw CustomFoodServiceError.notFound("unimplemented") },
        delete: { _, _ in },
    )
    static let testValue = liveValue
}

private enum LibraryLogClientKey: DependencyKey {
    static let liveValue: LibraryLogClient = .init(
        submit: { _, _, _, completion in
            completion(.failure(.failed(String(localized: "library.submission.unavailable"))))
        },
        isCurrentOwner: { _, _ in false },
    )
    static let testValue = liveValue
}

public extension Library {
    struct Content: View {
        @Bindable public var store: StoreOf<Library>
        /// Split presentation owns detail/editor in its detail column, so the
        /// list hosts no pushed destinations there.
        public var hidesNavigationDestinations = false
        public var isSidebar = false
        public var selectedID: String?

        private var searchFieldPlacement: SearchFieldPlacement {
            .navigationBarDrawer(displayMode: .always)
        }

        public var body: some View {
            List {
                if let error = store.refreshError {
                    Section {
                        Notice(message: error, tone: .warning, font: .body)
                    }
                }
                if let error = store.deleteError {
                    Section {
                        Notice(
                            message: error,
                            tone: .error,
                            font: .body,
                            dismiss: UiAction(String(localized: "diary.common.dismiss")) {
                                store.send(.clearListDeleteError)
                            },
                        )
                        .accessibilityIdentifier("library.list.delete.error")
                    }
                }
                if store.isLoading, store.foods.isEmpty {
                    ContentState(
                        kind: .loading(message: String(localized: "library.loading")),
                        placement: .row,
                    )
                    .accessibilityIdentifier("library.loading")
                } else if case let .failed(message) = store.phase, store.foods.isEmpty {
                    Section {
                        Notice(message: message, tone: .error, font: .body)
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
                            HStack(alignment: .center, spacing: 8) {
                                VStack(alignment: .leading) {
                                    Text(food.name)
                                        .foregroundStyle(.primary)
                                    if let brand = food.brand, !brand.isEmpty {
                                        Text(brand).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 8)
                                if !isSidebar {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("library.row.\(food.id)")
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                store.send(.deleteRequested(id: food.id))
                            } label: {
                                Label(
                                    String(localized: "library.detail.delete"),
                                    systemImage: "trash",
                                )
                            }
                            .accessibilityIdentifier("library.row.\(food.id).delete")
                        }
                        .sidebarSelection(isSidebar && selectedID == food.id)
                    }
                }
            }
            .accessibilityIdentifier("library.list")
            .sidebarListStyle(isSidebar)
            .searchable(
                text: Binding(
                    get: { store.searchText },
                    set: { store.send(.searchChanged($0)) },
                ),
                placement: searchFieldPlacement,
                prompt: Text(String(localized: "library.search.placeholder")),
            )
            .alert(
                String(localized: "library.detail.delete.confirmTitle"),
                isPresented: Binding(
                    get: { store.isConfirmingListDelete },
                    set: {
                        if !$0 {
                            store.send(.cancelListDelete)
                        }
                    },
                ),
            ) {
                Button(String(localized: "library.detail.delete.confirmAction"), role: .destructive) {
                    store.send(.confirmListDelete)
                }
                .accessibilityIdentifier("library.list.delete.confirm.action")
                Button(String(localized: "diary.common.cancel"), role: .cancel) {
                    store.send(.cancelListDelete)
                }
                .accessibilityIdentifier("library.list.delete.confirm.cancel")
            } message: {
                Text(String(localized: "library.detail.delete.confirmMessage"))
            }
            .navigationTitle(String(localized: "library.title"))
            .navigationBarTitleDisplayMode(isSidebar ? .inline : .automatic)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(String(localized: "library.add.custom")) {
                            store.send(.openCustomFoodEditor)
                        }
                        .accessibilityIdentifier("library.add.custom")
                        Button(String(localized: "library.createWithAI")) {
                            store.send(.openCreation(
                                entry: .assistant(purpose: .customFood),
                            ))
                        }
                        .accessibilityIdentifier("library.createWithAI")
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(String(localized: "library.add"))
                    .accessibilityIdentifier("library.add")
                    .disabled(store.isListDeleteActive)
                }
            }
            .refreshable { store.send(.refresh) }
            .onAppear { store.send(.load) }
            .navigationDestination(
                isPresented: Binding(
                    get: { store.detail != nil && !hidesNavigationDestinations },
                    set: {
                        if !$0, !hidesNavigationDestinations {
                            store.send(.detailDismissed)
                        }
                    },
                ),
            ) {
                if let detailStore = store.scope(state: \.detail, action: \.detail) {
                    CustomFoodShow.Content(store: detailStore)
                        .navigationDestination(
                            isPresented: Binding(
                                get: { store.editor != nil && !hidesNavigationDestinations },
                                set: {
                                    if !$0, !hidesNavigationDestinations {
                                        store.send(.editorDismissed)
                                    }
                                },
                            ),
                        ) {
                            if let editorStore = store.scope(state: \.editor, action: \.editor) {
                                FoodEditor.Content(store: editorStore)
                            }
                        }
                }
            }
        }
    }
}
