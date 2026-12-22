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
    case unreachable

    public var message: String {
        switch self {
        case .unauthorized:
            String(localized: "foodDetail.error.sessionExpired")
        case let .notFound(message), let .failed(message),
             let .uncertain(message), let .conflict(message):
            message
        case .rateLimited:
            String(localized: "foodDetail.error.rateLimited")
        case .unreachable:
            String(localized: "diary.error.network")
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
            case .unreachable: return .unreachable
            }
        }
        return .failed(error.localizedDescription)
    }
}

@Reducer
public enum LibraryPath {
    case detail(CustomFoodShow)
    case editor(FoodEditor)
    case creation(CustomFoodCreate)
}

extension LibraryPath.State: Equatable {}
extension LibraryPath.State: Sendable {}
extension LibraryPath.Action: Equatable {}
extension LibraryPath.Action: Sendable {}

@Reducer
public struct Library {
    public enum Phase: Equatable, Sendable {
        case loading
        case loaded
        case failed(String, pose: RingoFailurePose? = nil)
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
        public var today: LocalDiaryDate
        public let presentationID: UUID

        public var phase: Phase = .loading
        public var foods: [CustomFood] = []
        public var refreshError: String?
        public var searchText = ""
        public var loadRequestID: UUID?
        public var path = StackState<LibraryPath.State>()
        /// A selection waiting for the user to confirm losing unsaved work.
        public var pendingOpen: OpenRequest?

        public enum OpenRequest: Equatable, Sendable {
            case detail(id: String)
            case creation(FoodCreationEntry)
        }

        /// The food shown by the open detail or editor, for the sidebar highlight.
        public var selectedFoodID: String? {
            path.lazy.compactMap { element -> String? in
                switch element {
                case let .detail(detail): detail.foodID
                case let .editor(editor): editor.foodID
                case .creation: nil
                }
            }.first
        }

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
        case openCreation(entry: FoodCreationEntry)
        case confirmPendingOpen
        case cancelPendingOpen
        case path(StackActionOf<LibraryPath>)
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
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
            // Back is hidden while a write runs; this covers a pop already in flight.
            if case let .path(.popFrom(id)) = action, Self.blocksPop(state.path, from: id) {
                return .none
            }
            return stack._reduce(into: &state, action: action)
        }
    }

    private var stack: some Reducer<State, Action> {
        Reduce(reduce).forEach(\.path, action: \.path)
    }

    private enum LeaveGuard: Equatable {
        case free
        case confirm
        case locked
    }

    private static func leaveGuard(_ element: LibraryPath.State) -> LeaveGuard {
        switch element {
        case let .detail(detail):
            detail.isDeleting ? .locked : .free
        case let .editor(editor):
            if editor.isSaving || editor.savedFoodID != nil {
                .locked
            } else {
                editor.hasUnsavedChanges ? .confirm : .free
            }
        case let .creation(creation):
            if creation.isLeaveLocked {
                .locked
            } else {
                creation.hasUnsavedWork ? .confirm : .free
            }
        }
    }

    /// A pop is refused when the element being popped, or any element above
    /// it, would lose a write or unsaved work.
    private static func blocksPop(
        _ path: StackState<LibraryPath.State>,
        from id: StackElementID,
    ) -> Bool {
        guard let index = path.ids.firstIndex(of: id) else { return false }
        return path.ids[index...].contains { elementID in
            guard let element = path[id: elementID] else { return false }
            return leaveGuard(element) != .free
        }
    }

    private static func hasLockedElement(in state: State) -> Bool {
        state.path.contains { element in
            if case .locked = leaveGuard(element) {
                true
            } else {
                false
            }
        }
    }

    private static func hasConfirmElement(in state: State) -> Bool {
        state.path.contains { element in
            if case .confirm = leaveGuard(element) {
                true
            } else {
                false
            }
        }
    }

    /// A new element ID is what makes the replacement reload (F13), so the
    /// path is rebuilt rather than assigned into an existing element.
    private func replacePath(with element: LibraryPath.State, in state: inout State) {
        state.path.removeAll()
        state.path.append(element)
    }

    private func reduce(state: inout State, action: Action) -> Effect<Action> {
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
                    state.phase = .failed(failure.message, pose: .from(failure))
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

        case let .openDetail(id):
            guard state.listDelete == nil else { return .none }
            // Reselecting the lone open detail must not reload it under a
            // new element ID.
            if state.path.count == 1,
               case let .detail(detail)? = state.path.first,
               detail.foodID == id
            {
                return .none
            }
            if Self.hasLockedElement(in: state) {
                return .none
            }
            if Self.hasConfirmElement(in: state) {
                state.pendingOpen = .detail(id: id)
                return .none
            }
            replacePath(
                with: .detail(CustomFoodShow.State(
                    foodID: id,
                    accountID: state.accountID,
                    generation: state.sessionGeneration,
                    presentationID: uuid(),
                )),
                in: &state,
            )
            return .none

        case let .openCreation(entry):
            guard state.listDelete == nil else { return .none }
            if Self.hasLockedElement(in: state) {
                return .none
            }
            if Self.hasConfirmElement(in: state) {
                state.pendingOpen = .creation(entry)
                return .none
            }
            replacePath(
                with: .creation(CustomFoodCreate.State(
                    entry: entry,
                    accountID: state.accountID,
                    generation: state.sessionGeneration,
                    today: state.today,
                    logContext: state.logContext,
                    presentationID: uuid(),
                )),
                in: &state,
            )
            return .none

        case .confirmPendingOpen:
            guard let request = state.pendingOpen else { return .none }
            state.pendingOpen = nil
            guard !Self.hasLockedElement(in: state) else { return .none }
            switch request {
            case let .detail(id):
                replacePath(
                    with: .detail(CustomFoodShow.State(
                        foodID: id,
                        accountID: state.accountID,
                        generation: state.sessionGeneration,
                        presentationID: uuid(),
                    )),
                    in: &state,
                )
            case let .creation(entry):
                replacePath(
                    with: .creation(CustomFoodCreate.State(
                        entry: entry,
                        accountID: state.accountID,
                        generation: state.sessionGeneration,
                        today: state.today,
                        logContext: state.logContext,
                        presentationID: uuid(),
                    )),
                    in: &state,
                )
            }
            return .none

        case .cancelPendingOpen:
            state.pendingOpen = nil
            return .none

        case let .path(.element(id: elementID, action: .detail(.delegate(.edit(id, generation))))):
            guard generation == state.sessionGeneration,
                  state.path[id: elementID, case: \.detail]?.foodID == id,
                  state.path.ids.last == elementID
            else { return .none }
            state.path.append(.editor(FoodEditor.State(
                mode: .edit(id: id),
                accountID: state.accountID,
                generation: generation,
                presentationID: uuid(),
            )))
            return .none

        case let .path(.element(id: elementID, action: .detail(.delegate(.deleted(id, generation))))):
            guard generation == state.sessionGeneration,
                  state.path[id: elementID, case: \.detail]?.foodID == id
            else { return .none }
            state.foods.removeAll { $0.id == id }
            state.path.removeAll()
            return .send(.delegate(.deleted(id: id, generation: generation)))

        case let .path(.element(id: elementID, action: .detail(.delegate(.sessionExpired(generation))))):
            guard generation == state.sessionGeneration,
                  state.path[id: elementID, case: \.detail] != nil
            else { return .none }
            return .send(.delegate(.sessionExpired(generation: generation)))

        case let .path(.element(id: elementID, action: .editor(.delegate(.saved(id, generation, presentationID))))):
            guard generation == state.sessionGeneration,
                  let editor = state.path[id: elementID, case: \.editor],
                  presentationID == editor.presentationID
            else { return .none }
            replacePath(
                with: .detail(CustomFoodShow.State(
                    foodID: id,
                    accountID: state.accountID,
                    generation: generation,
                    presentationID: uuid(),
                )),
                in: &state,
            )
            return .send(.refresh)

        case let .path(.element(id: elementID, action: .editor(.delegate(.discarded)))):
            guard let editor = state.path[id: elementID, case: \.editor],
                  !editor.isSaving, editor.savedFoodID == nil
            else { return .none }
            state.path[id: elementID] = nil
            return .none

        case let .path(.element(id: elementID, action: .editor(.delegate(.sessionExpired(generation))))):
            guard generation == state.sessionGeneration,
                  state.path[id: elementID, case: \.editor] != nil
            else { return .none }
            return .send(.delegate(.sessionExpired(generation: generation)))

        case let .path(.element(
            id: elementID, action: .creation(.delegate(.foodSaved(_, generation, presentationID))),
        )):
            guard generation == state.sessionGeneration,
                  let creation = state.path[id: elementID, case: \.creation],
                  presentationID == creation.presentationID
            else { return .none }
            // The child still has `.finished` queued; removing the
            // element here would drop it, so only refresh now.
            return .send(.refresh)

        case let .path(.element(id: elementID, action: .creation(.delegate(.finished(generation, presentationID))))):
            guard generation == state.sessionGeneration,
                  let creation = state.path[id: elementID, case: \.creation],
                  presentationID == creation.presentationID
            else { return .none }
            if let savedFoodID = creation.editor?.savedFoodID {
                replacePath(
                    with: .detail(CustomFoodShow.State(
                        foodID: savedFoodID,
                        accountID: state.accountID,
                        generation: generation,
                        presentationID: uuid(),
                    )),
                    in: &state,
                )
            } else {
                state.path[id: elementID] = nil
            }
            return .none

        case let .path(.element(id: elementID, action: .creation(.delegate(.sessionExpired(generation))))):
            guard generation == state.sessionGeneration,
                  state.path[id: elementID, case: \.creation] != nil
            else { return .none }
            return .send(.delegate(.sessionExpired(generation: generation)))

        case .path:
            return .none

        case let .delegate(delegate):
            if case let .deleted(id, generation) = delegate {
                guard case let .delivering(deliveringID) = state.listDelete,
                      deliveringID == id,
                      generation == state.sessionGeneration else { return .none }
                state.listDelete = nil
                state.foods.removeAll { $0.id == id }
                if state.selectedFoodID == id {
                    state.path.removeAll()
                }
            }
            return .none
        }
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
                    .listRowBackground(FamilyPalette.card)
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
                    .listRowBackground(FamilyPalette.card)
                }
                if store.isLoading, store.foods.isEmpty {
                    ContentState(
                        kind: .loading(message: String(localized: "library.loading")),
                        placement: .row,
                    )
                    .listRowBackground(FamilyPalette.card)
                    .accessibilityIdentifier("library.loading")
                } else if case let .failed(message, pose) = store.phase, store.foods.isEmpty {
                    Section {
                        ContentState.loadFailure(
                            message: message,
                            pose: pose,
                            retry: UiAction(
                                String(localized: "foodDetail.retry"),
                                identifier: "foodDetail.retry",
                            ) { store.send(.load) },
                        )
                    }
                    .listRowBackground(FamilyPalette.card)
                } else if store.foods.isEmpty {
                    ContentState(
                        kind: .empty(
                            title: String(localized: "library.empty"),
                            message: nil,
                            systemImage: "fork.knife",
                            action: nil,
                            mascot: .empty,
                        ),
                        placement: .region,
                        messageIdentifier: "library.empty",
                    )
                    .listRowBackground(FamilyPalette.card)
                } else if store.filteredFoods.isEmpty {
                    Text(String(localized: "library.search.empty"))
                        .listRowBackground(FamilyPalette.card)
                        .accessibilityIdentifier("library.search.empty")
                } else {
                    ForEach(store.filteredFoods) { food in
                        Button {
                            store.send(.openDetail(id: food.id))
                        } label: {
                            HStack(alignment: .center, spacing: Spacing.s) {
                                VStack(alignment: .leading, spacing: Spacing.xxs) {
                                    Text(food.name)
                                        .foregroundStyle(.primary)
                                    if let brand = food.brand, !brand.isEmpty {
                                        Text(brand).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: Spacing.s)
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
                        .listRowBackground(FamilyPalette.card)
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
                        .sidebarSelection(isSidebar && selectedID == food.id, onSidebar: isSidebar)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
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
            .alert(
                String(localized: "diary.editor.discard.title"),
                isPresented: Binding(
                    get: { store.pendingOpen != nil },
                    set: {
                        if !$0 {
                            store.send(.cancelPendingOpen)
                        }
                    },
                ),
            ) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                    store.send(.confirmPendingOpen)
                }
                .accessibilityIdentifier("library.replace.confirm")
                Button(String(localized: "diary.common.cancel"), role: .cancel) {
                    store.send(.cancelPendingOpen)
                }
                .accessibilityIdentifier("library.replace.cancel")
            } message: {
                Text(String(localized: "editor.discard.message"))
            }
            .navigationTitle(String(localized: "library.title"))
            .navigationBarTitleDisplayMode(isSidebar ? .inline : .automatic)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Section {
                            Button {
                                store.send(.openCreation(entry: .editor))
                            } label: {
                                Label(
                                    String(localized: "foodCreation.manually"),
                                    systemImage: "square.and.pencil",
                                )
                            }
                            .accessibilityIdentifier("library.add.custom")
                            Button {
                                store.send(.openCreation(
                                    entry: .assistant(purpose: .customFood),
                                ))
                            } label: {
                                Label(
                                    String(localized: "foodCreation.usingAI"),
                                    systemImage: "sparkles",
                                )
                            }
                            .accessibilityIdentifier("library.createWithAI")
                        } header: {
                            Text(String(localized: "foodCreation.customFoodTitle"))
                        }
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
        }
    }
}
