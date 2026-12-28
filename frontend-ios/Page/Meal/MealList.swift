import ComposableArchitecture
import Foundation
import SwiftUI

public enum MealsListPhase: Equatable, Sendable {
    case idle
    case loading
    case loaded([Meal])
    case refreshing(previous: [Meal])
    case failed(String, pose: RingoFailurePose? = nil)

    public var meals: [Meal] {
        switch self {
        case let .loaded(meals), let .refreshing(previous: meals): meals
        case .idle, .loading, .failed: []
        }
    }

    /// Ringo's face retained with a failed load, if any.
    var failurePose: RingoFailurePose? {
        if case let .failed(_, pose) = self {
            pose
        } else {
            nil
        }
    }

    public var isLoading: Bool {
        if case .loading = self {
            true
        } else {
            false
        }
    }

    public var isRefreshing: Bool {
        if case .refreshing = self {
            true
        } else {
            false
        }
    }
}

@Reducer
public struct MealList {
    public enum DeletePhase: Equatable, Sendable {
        case confirming(mealID: String)
        case deleting(mealID: String, requestID: UUID)
        case delivering(mealID: String, requestID: UUID)
    }

    public enum DeleteOutcome: Equatable, Sendable {
        case success
        case notFound
        case unauthorized
        case failed(String)
    }

    @ObservableState
    public struct State: Equatable {
        public let context: MealsCaptureContext
        public var phase: MealsListPhase = .idle
        public var transientError: String?
        public var quickAddState: MealQuickAddState = .idle
        public var searchText = ""
        public var pendingDelete: DeletePhase?
        public var deleteError: String?

        var pendingLoadID: UUID?
        var activeSubmissionRequestID: UUID?
        /// Ephemeral, keyed by the same request as the write. Latched at the
        /// successful terminal response and cleared when the matching child
        /// delegate is processed, so no gap exists before the parent fanout.
        public var pendingDeliveryRequestID: UUID?

        public init(context: MealsCaptureContext) {
            self.context = context
        }

        public var meals: [Meal] {
            phase.meals
        }

        public var filteredMeals: [Meal] {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return meals }
            return meals.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }

        public var isEmpty: Bool {
            guard case let .loaded(meals) = phase else { return false }
            return meals.isEmpty
        }

        public var isConfirmingDelete: Bool {
            if case .confirming = pendingDelete {
                true
            } else {
                false
            }
        }

        public var deleteErrorMessage: String? {
            deleteError
        }

        public var quickAddMessage: String? {
            switch quickAddState {
            case .idle, .submitting: nil
            case .added: String(localized: "meals.list.quickAdd.added")
            case let .failed(message): message
            }
        }

        public var hasPendingMutationDelivery: Bool {
            pendingDeliveryRequestID != nil
        }

        public var isQuickAddInFlight: Bool {
            if case .submitting = quickAddState {
                true
            } else {
                false
            }
        }

        public var isWriteInFlight: Bool {
            if hasPendingMutationDelivery {
                return true
            }
            if case .submitting = quickAddState {
                return true
            }
            if let pendingDelete {
                switch pendingDelete {
                case .deleting, .delivering:
                    return true
                case .confirming:
                    break
                }
            }
            return false
        }

        public func canQuickAdd(_ meal: Meal) -> Bool {
            guard context.allowsLogging,
                  !meal.isDegraded,
                  quickAddStateIsIdle else { return false }
            return MealLogDraftBuilder.makeDraft(
                meal: meal,
                date: context.date,
                mealSlot: context.mealSlot,
                timeZone: context.timeZone,
            ) != nil
        }

        private var quickAddStateIsIdle: Bool {
            if case .idle = quickAddState {
                true
            } else {
                false
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case onAppear
        case loadIfNeeded
        case load
        case refresh
        case mealsReceived(context: MealsRequestContext, meals: [Meal])
        case loadFailed(context: MealsRequestContext, message: String, pose: RingoFailurePose? = nil)
        case loadUnauthorized(context: MealsRequestContext)
        case loadCancelled(context: MealsRequestContext)
        case dismissTransientError
        case searchChanged(String)
        case openMeal(Meal)
        case createMeal
        case editMeal(Meal)
        case deleteRequested(mealID: String)
        case cancelDelete
        case confirmDelete
        case deleteCompleted(context: MealsRequestContext, outcome: DeleteOutcome)
        case clearDeleteError
        case quickAdd(mealID: String, portion: NutritionQuantity?)
        case quickAddSubmitted(mealID: String, payload: MealsLoggedPayload)
        case dismissQuickAddMessage
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case openDetail(mealID: String, context: LibraryLogContext, generation: UInt64, presentationID: UUID)
        case openEditor(id: String, name: String, context: LibraryLogContext, generation: UInt64, presentationID: UUID)
        case logged(MealsLoggedPayload)
        case deleted(mealID: String, generation: UInt64, presentationID: UUID)
        case sessionExpired(generation: UInt64, presentationID: UUID)
    }

    @Dependency(\.mealsClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .onAppear, .loadIfNeeded:
                guard state.pendingDelete == nil, case .idle = state.phase else { return .none }
                return .send(.load)

            case .load:
                guard state.pendingDelete == nil else { return .none }
                // A re-load of an already-loaded list (even an empty one)
                // refreshes silently behind the current content/empty
                // state; only a never-loaded list takes the spinner.
                let wasLoaded = if case .loaded = state.phase {
                    true
                } else if case .refreshing = state.phase {
                    true
                } else {
                    false
                }
                state.phase = wasLoaded || !state.meals.isEmpty
                    ? .refreshing(previous: state.meals)
                    : .loading
                state.transientError = nil
                let requestID = uuid()
                state.pendingLoadID = requestID
                let request = state.context.requestContext(requestID: requestID)
                return .run { send in
                    do {
                        let meals = try await client.listMeals(request)
                        // A stale success must still resolve the pending
                        // load below, never strand the phase in loading.
                        guard await Self.isCurrent(request, client: client) else {
                            await send(.loadCancelled(context: request))
                            return
                        }
                        await send(.mealsReceived(context: request, meals: meals))
                    } catch {
                        await Self.handleLoadError(error, request: request, send: send, client: client)
                    }
                }

            case .refresh:
                guard state.pendingDelete == nil else { return .none }
                return .send(.load)

            case let .mealsReceived(request, meals):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                state.phase = .loaded(meals)
                state.transientError = nil
                return .none

            case let .loadFailed(request, message, pose):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                if !state.meals.isEmpty {
                    state.phase = .loaded(state.meals)
                    state.transientError = message
                } else {
                    state.phase = .failed(message, pose: pose)
                }
                return .none

            case let .loadUnauthorized(request):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                state.transientError = nil
                state.phase = state.meals.isEmpty
                    ? .failed(String(localized: "meals.error.sessionExpired"), pose: .signedOut)
                    : .loaded(state.meals)
                return .send(.delegate(.sessionExpired(
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .loadCancelled(request):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                // Never strand the list in loading/refreshing: a cancelled
                // refresh lands back on its previous content, a cancelled
                // cold load returns to idle so onAppear can retry.
                switch state.phase {
                case let .refreshing(previous):
                    state.phase = .loaded(previous)
                case .loading:
                    state.phase = state.meals.isEmpty ? .idle : .loaded(state.meals)
                case .idle, .loaded, .failed:
                    break
                }
                return .none

            case .dismissTransientError:
                state.transientError = nil
                return .none

            case let .searchChanged(text):
                state.searchText = text
                return .none

            case let .deleteRequested(mealID):
                guard state.pendingDelete == nil,
                      state.activeSubmissionRequestID == nil,
                      state.pendingDeliveryRequestID == nil,
                      !state.isQuickAddInFlight,
                      state.meals.contains(where: { $0.id == mealID }) else { return .none }
                state.deleteError = nil
                state.pendingDelete = .confirming(mealID: mealID)
                return .none

            case .cancelDelete:
                guard case .confirming = state.pendingDelete else { return .none }
                state.pendingDelete = nil
                return .none

            case .confirmDelete:
                guard case let .confirming(mealID) = state.pendingDelete else { return .none }
                // A GET already in flight can no longer describe the
                // post-delete list; reject its completion before the DELETE
                // result arrives.
                state.pendingLoadID = nil
                if case let .refreshing(previous) = state.phase {
                    state.phase = .loaded(previous)
                }
                let requestID = uuid()
                state.pendingDelete = .deleting(mealID: mealID, requestID: requestID)
                let request = state.context.requestContext(requestID: requestID)
                let client = client
                return .run { send in
                    do {
                        try await client.deleteMeal(mealID, request)
                        guard await Self.isCurrent(request, client: client) else { return }
                        await send(.deleteCompleted(context: request, outcome: .success))
                    } catch {
                        guard await Self.isCurrent(request, client: client) else { return }
                        if isUnauthorizedMealError(error) {
                            await send(.deleteCompleted(context: request, outcome: .unauthorized))
                        } else if let mealError = error as? MealServiceError,
                                  case .notFound = mealError
                        {
                            await send(.deleteCompleted(context: request, outcome: .notFound))
                        } else {
                            let message = mealServiceMessage(error)
                            await send(.deleteCompleted(
                                context: request,
                                outcome: .failed(message.isEmpty
                                    ? String(localized: "meals.list.delete.failed")
                                    : message),
                            ))
                        }
                    }
                }

            case let .deleteCompleted(context, outcome):
                guard case let .deleting(mealID, requestID) = state.pendingDelete,
                      context.requestID == requestID,
                      Self.isAuthorized(state, request: context) else { return .none }
                switch outcome {
                case .success, .notFound:
                    state.pendingDelete = .delivering(mealID: mealID, requestID: requestID)
                    return .send(.delegate(.deleted(
                        mealID: mealID,
                        generation: state.context.generation,
                        presentationID: state.context.id,
                    )))
                case .unauthorized:
                    state.pendingDelete = nil
                    return .send(.delegate(.sessionExpired(
                        generation: state.context.generation,
                        presentationID: state.context.id,
                    )))
                case let .failed(message):
                    state.pendingDelete = nil
                    state.deleteError = message
                    return .none
                }

            case .clearDeleteError:
                state.deleteError = nil
                return .none

            case let .openMeal(meal):
                guard state.pendingDelete == nil else { return .none }
                return .send(.delegate(.openDetail(
                    mealID: meal.id,
                    context: state.context.loggingContext(),
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case .createMeal:
                guard state.pendingDelete == nil else { return .none }
                return .send(.delegate(.openEditor(
                    id: "",
                    name: "",
                    context: state.context.loggingContext(),
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .editMeal(meal):
                guard state.pendingDelete == nil else { return .none }
                return .send(.delegate(.openEditor(
                    id: meal.id,
                    name: meal.name,
                    context: state.context.loggingContext(),
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .quickAdd(mealID, portion):
                guard state.pendingDelete == nil,
                      state.context.allowsLogging,
                      case .idle = state.quickAddState,
                      let meal = state.meals.first(where: { $0.id == mealID }),
                      !meal.isDegraded else { return .none }
                guard let draft = MealLogDraftBuilder.makeDraft(
                    meal: meal,
                    date: state.context.date,
                    mealSlot: state.context.mealSlot,
                    amount: portion?.amount,
                    unit: portion?.unit,
                    timeZone: state.context.timeZone,
                ) else {
                    state.quickAddState = .failed(String(localized: "meals.error.invalidPortion"))
                    return .none
                }
                let captured = state.context.loggingContext()
                let accountID = state.context.accountID
                let generation = state.context.generation
                let presentationID = state.context.id
                let requestID = uuid()
                let request = state.context.requestContext(requestID: requestID)
                let drafts = [draft]
                state.activeSubmissionRequestID = requestID
                state.quickAddState = .submitting(mealID: mealID)
                return .run { send in
                    let result = await client.submitDraft(drafts, request)
                    guard await Self.isCurrent(request, client: client) else { return }
                    let payload = MealsLoggedPayload(
                        requestID: requestID,
                        drafts: drafts,
                        context: captured,
                        accountID: accountID,
                        generation: generation,
                        presentationID: presentationID,
                        result: result,
                    )
                    await send(.quickAddSubmitted(mealID: mealID, payload: payload))
                }

            case let .quickAddSubmitted(mealID, payload):
                guard case let .submitting(submittingID) = state.quickAddState,
                      submittingID == mealID,
                      state.activeSubmissionRequestID == payload.requestID,
                      payload.accountID == state.context.accountID,
                      payload.generation == state.context.generation,
                      payload.presentationID == state.context.id else { return .none }
                state.activeSubmissionRequestID = nil
                switch payload.result {
                case .success:
                    state.quickAddState = .added(mealID: mealID)
                    state.pendingDeliveryRequestID = payload.requestID
                    return .send(.delegate(.logged(payload)))
                case .failure(.unauthorized):
                    state.quickAddState = .failed(String(localized: "foodDetail.error.sessionExpired"))
                    return .send(.delegate(.sessionExpired(
                        generation: state.context.generation,
                        presentationID: state.context.id,
                    )))
                case .failure(.uncertain):
                    state.quickAddState = .failed(String(
                        localized: "meals.list.quickAdd.uncertain",
                        defaultValue: "CalCo couldn't confirm this log. Check the diary before retrying.",
                    ))
                    return .none
                case let .failure(.failed(message)):
                    state.quickAddState = .failed(message)
                    return .none
                }

            case .dismissQuickAddMessage:
                if case .submitting = state.quickAddState {
                    return .none
                }
                state.quickAddState = .idle
                state.activeSubmissionRequestID = nil
                return .none

            case let .delegate(delegate):
                switch delegate {
                case let .logged(payload):
                    if state.pendingDeliveryRequestID == payload.requestID {
                        state.pendingDeliveryRequestID = nil
                    }
                case let .deleted(mealID, generation, presentationID):
                    guard case let .delivering(deliveringID, _) = state.pendingDelete,
                          deliveringID == mealID,
                          generation == state.context.generation,
                          presentationID == state.context.id else { return .none }
                    state.pendingDelete = nil
                    switch state.phase {
                    case let .loaded(meals):
                        state.phase = .loaded(meals.filter { $0.id != mealID })
                    case let .refreshing(previous):
                        state.phase = .refreshing(previous: previous.filter { $0.id != mealID })
                    case .idle, .loading, .failed:
                        break
                    }
                default:
                    break
                }
                return .none
            }
        }
    }

    /// Pure state/identity comparison. Live session authority is checked only
    /// in the async effect and inside the client before transport (both can
    /// await MainActor); a synchronous reducer must not call that @MainActor API.
    private static func isAuthorized(
        _ state: State, request: MealsRequestContext,
    ) -> Bool {
        request.accountID == state.context.accountID
            && request.generation == state.context.generation
            && request.ownerID == state.context.id
    }

    private static func isCurrent(
        _ request: MealsRequestContext, client: MealsClient,
    ) async -> Bool {
        await MainActor.run {
            client.isCurrentSession(request.accountID, request.generation)
        }
    }

    private static func handleLoadError(
        _ error: Error,
        request: MealsRequestContext,
        send: Send<Action>,
        client: MealsClient,
    ) async {
        // Stale errors resolve the pending load as cancelled (see above).
        guard await isCurrent(request, client: client) else {
            await send(.loadCancelled(context: request))
            return
        }
        if isUnauthorizedMealError(error) {
            await send(.loadUnauthorized(context: request))
        } else if let mealError = error as? MealServiceError,
                  case .cancelled = mealError
        {
            await send(.loadCancelled(context: request))
        } else {
            let message = mealServiceMessage(error)
            await send(.loadFailed(
                context: request,
                message: message.isEmpty ? String(localized: "meals.error.loadFailed") : message,
                pose: RingoFailurePose.from(error),
            ))
        }
    }
}

public extension MealList {
    struct Content: View {
        @Bindable private var store: StoreOf<MealList>
        private let showsAddButton: Bool
        private let dismissalLocked: Bool
        private let isSidebar: Bool
        private let selectedID: String?

        public init(
            store: StoreOf<MealList>,
            showsAddButton: Bool = true,
            dismissalLocked: Bool = false,
            isSidebar: Bool = false,
            selectedID: String? = nil,
        ) {
            self.store = store
            self.showsAddButton = showsAddButton
            self.dismissalLocked = dismissalLocked
            self.isSidebar = isSidebar
            self.selectedID = selectedID
        }

        private var isQuickAddInFlight: Bool {
            if dismissalLocked {
                return true
            }
            if store.isWriteInFlight {
                return true
            }
            return false
        }

        private var quickAddTone: Notice.Tone {
            switch store.quickAddState {
            case .added: .success
            case .failed: .error
            case .idle, .submitting: .info
            }
        }

        public var body: some View {
            Group {
                switch store.phase {
                case .idle, .loading:
                    ContentState(kind: .loading(message: String(localized: "meals.list.loading")))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message, pose):
                    failedView(message, pose: pose)
                case let .loaded(meals), let .refreshing(previous: meals):
                    if meals.isEmpty {
                        emptyView
                    } else {
                        mealList(store.filteredMeals)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FamilyPalette.paper)
            .navigationTitle(String(localized: "meals.list.title"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(
                text: Binding(
                    get: { store.searchText },
                    set: { store.send(.searchChanged($0)) },
                ),
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(String(localized: "meals.list.search.placeholder")),
            )
            .alert(
                String(localized: "meals.detail.delete.confirmTitle"),
                isPresented: Binding(
                    get: { store.isConfirmingDelete },
                    set: {
                        if !$0 {
                            store.send(.cancelDelete)
                        }
                    },
                ),
            ) {
                Button(String(localized: "meals.detail.delete.confirmAction"), role: .destructive) {
                    store.send(.confirmDelete)
                }
                .accessibilityIdentifier("meals.list.delete.confirm.action")
                Button(String(localized: "diary.common.cancel"), role: .cancel) {
                    store.send(.cancelDelete)
                }
                .accessibilityIdentifier("meals.list.delete.confirm.cancel")
            } message: {
                Text(String(localized: "meals.detail.delete.confirmMessage"))
            }
            .toolbar {
                if showsAddButton {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            store.send(.createMeal)
                        } label: {
                            Label(
                                String(localized: "meals.list.add"),
                                systemImage: "plus",
                            )
                        }
                        .disabled(isQuickAddInFlight)
                        .accessibilityIdentifier("meals.list.add")
                    }
                }
            }
            .task { store.send(.onAppear) }
        }

        var emptyView: some View {
            VStack(spacing: Spacing.l) {
                deleteErrorNotice
                    .padding(.horizontal)
                ContentState(kind: .empty(
                    title: String(localized: "meals.list.empty.title"),
                    message: String(localized: "meals.list.empty.message"),
                    systemImage: "fork.knife",
                    action: UiAction(
                        String(localized: "meals.list.add"),
                        identifier: "meals.list.empty.add",
                        prominence: .prominent,
                        isDisabled: isQuickAddInFlight,
                    ) { store.send(.createMeal) },
                    mascot: .empty,
                ))
                .accessibilityIdentifier("meals.list.empty")
            }
        }

        @ViewBuilder
        private var deleteErrorNotice: some View {
            if let deleteNotice {
                deleteNotice
                    .accessibilityIdentifier("meals.list.delete.error")
            }
        }

        var deleteNotice: Notice? {
            store.deleteError.map { message in
                Notice(
                    message: message,
                    tone: .error,
                    dismiss: UiAction(String(localized: "meals.common.dismiss")) {
                        store.send(.clearDeleteError)
                    },
                )
            }
        }

        private func failedView(_ message: String, pose: RingoFailurePose?) -> some View {
            let mascot = pose?.resolvedPose ?? .serverError
            return ScrollView {
                VStack(spacing: Spacing.l) {
                    ContentState(kind: .failed(
                        message: message,
                        retry: UiAction(
                            String(localized: "meals.list.retry"),
                            identifier: "meals.list.retry",
                        ) { store.send(.refresh) },
                        mascot: mascot,
                        title: mascot.ringoErrorTitle,
                    ))

                    Button {
                        store.send(.createMeal)
                    } label: {
                        Text(String(localized: "meals.list.add"))
                    }
                    .buttonStyle(.bordered)
                    .disabled(isQuickAddInFlight)
                }
                .frame(maxWidth: 480)
                .padding()
                .frame(maxWidth: .infinity, minHeight: 320)
            }
            .accessibilityIdentifier("meals.list.error")
        }

        private func mealList(_ meals: [Meal]) -> some View {
            List {
                if let message = store.quickAddMessage {
                    Section {
                        Notice(
                            message: message,
                            tone: quickAddTone,
                            dismiss: UiAction(String(localized: "meals.common.dismiss")) {
                                store.send(.dismissQuickAddMessage)
                            },
                        )
                        .accessibilityIdentifier("meals.list.quickAdd.message")
                    }
                    .listRowBackground(FamilyPalette.card)
                }

                if let message = store.transientError {
                    Section {
                        Notice(
                            message: message,
                            tone: .error,
                            action: UiAction(
                                String(localized: "meals.list.retry"),
                                prominence: .borderless,
                            ) { store.send(.refresh) },
                        )
                        .accessibilityIdentifier("meals.list.refreshError")
                    }
                    .listRowBackground(FamilyPalette.card)
                }

                if store.deleteError != nil {
                    Section {
                        deleteErrorNotice
                    }
                    .listRowBackground(FamilyPalette.card)
                }

                Section {
                    if meals.isEmpty {
                        ContentState(
                            kind: .empty(
                                title: String(localized: "meals.list.search.empty"),
                                message: nil,
                                systemImage: "magnifyingglass",
                                action: nil,
                            ),
                            placement: .row,
                        )
                        .accessibilityIdentifier("meals.list.search.empty")
                    } else {
                        ForEach(meals) { meal in
                            mealRow(meal)
                        }
                    }
                }
                .listRowBackground(FamilyPalette.card)
            }
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
            .sidebarListStyle(isSidebar)
            .contentMargins(.top, isSidebar ? nil : Spacing.l, for: .scrollContent)
            .refreshable { store.send(.refresh) }
            .overlay(alignment: .top) {
                if store.phase.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .padding(Spacing.s)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityIdentifier("meals.list")
        }

        private func mealRow(_ meal: Meal) -> some View {
            HStack(alignment: .center, spacing: Spacing.m) {
                Button {
                    store.send(.openMeal(meal))
                } label: {
                    HStack(alignment: .center, spacing: Spacing.s) {
                        VStack(alignment: .leading, spacing: Spacing.xxs) {
                            Text(meal.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let details = rowDetails(meal) {
                                Text(details)
                                    .numeral(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if meal.isDegraded {
                                Notice(
                                    message: String(localized: "meals.list.missing"),
                                    tone: .warning,
                                    systemImage: "exclamationmark.triangle.fill",
                                    font: .caption,
                                    messageIdentifier: "meals.list.missing.\(meal.id)",
                                )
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
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isQuickAddInFlight)
                .accessibilityIdentifier("meals.list.row.\(meal.id)")
                .accessibilityHint(String(localized: "meals.list.openHint"))

                if store.state.canQuickAdd(meal) {
                    Button {
                        store.send(.quickAdd(mealID: meal.id, portion: nil))
                    } label: {
                        Group {
                            if case let .submitting(mealID) = store.quickAddState,
                               mealID == meal.id
                            {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "plus.circle")
                                    .font(.title3)
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(
                        String(format: String(localized: "meals.list.quickAdd.a11y"), meal.name),
                    )
                    .accessibilityIdentifier("meals.list.quickAdd.\(meal.id)")
                    .disabled(store.quickAddMessage != nil)
                }
            }
            .padding(.vertical, Spacing.xxs)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    store.send(.deleteRequested(mealID: meal.id))
                } label: {
                    Label(
                        String(localized: "meals.detail.delete"),
                        systemImage: "trash",
                    )
                }
                .accessibilityIdentifier("meals.list.row.\(meal.id).delete")

                Button {
                    store.send(.editMeal(meal))
                } label: {
                    Label(
                        String(localized: "meals.list.edit"),
                        systemImage: "pencil",
                    )
                }
                .accessibilityIdentifier("meals.list.row.\(meal.id).edit")
            }
            .sidebarSelection(isSidebar && selectedID == meal.id, onSidebar: isSidebar)
        }

        private func rowDetails(_ meal: Meal) -> String? {
            var parts: [String] = []
            if let total = MealNutrientDisplay.quantity(meal.totalQuantity) {
                parts.append(total)
            }
            if let kcal = MealNutrientDisplay.kcal(meal.nutritionSummary) {
                parts.append(kcal)
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }
}
