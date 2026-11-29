import ComposableArchitecture
import Foundation
import SwiftUI

// Meal list reducer: load/refresh and quick-add through the shared writer.
// Every request captures account/generation/owner/requestID before any await;
// completions are rejected if that authority or request identity changed.

public enum MealsListPhase: Equatable, Sendable {
    case idle
    case loading
    case loaded([Meal])
    /// Previous valid results stay visible while a refresh is in flight. This
    /// is one lifecycle case, not an `isRefreshing` boolean beside `loaded`.
    case refreshing(previous: [Meal])
    case failed(String)

    public var meals: [Meal] {
        switch self {
        case let .loaded(meals), let .refreshing(previous: meals): meals
        case .idle, .loading, .failed: []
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
    @ObservableState
    public struct State: Equatable {
        public let context: MealsCaptureContext
        public var phase: MealsListPhase = .idle
        public var transientError: String?
        public var quickAddState: MealQuickAddState = .idle

        var pendingLoadID: UUID?
        var pendingSubmissionID: UUID?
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

        public var isEmpty: Bool {
            guard case let .loaded(meals) = phase else { return false }
            return meals.isEmpty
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

        /// Includes the queued-delegate window; stale completions are excluded
        /// by the existing request-identity guard at every terminal action.
        public var isWriteInFlight: Bool {
            if hasPendingMutationDelivery {
                return true
            }
            if case .submitting = quickAddState {
                return true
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

    public enum Action: Sendable {
        case onAppear
        case loadIfNeeded
        case load
        case refresh
        case mealsReceived(context: MealsRequestContext, meals: [Meal])
        case loadFailed(context: MealsRequestContext, message: String)
        case loadUnauthorized(context: MealsRequestContext)
        case loadCancelled(context: MealsRequestContext)
        case dismissTransientError
        case openMeal(Meal)
        case createMeal
        case quickAdd(mealID: String, portion: NutritionQuantity?)
        case quickAddSubmitted(mealID: String, payload: MealsLoggedPayload)
        case dismissQuickAddMessage
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case openDetail(mealID: String, context: LibraryLogContext, generation: UInt64, presentationID: UUID)
        case openEditor(id: String, name: String, context: LibraryLogContext, generation: UInt64, presentationID: UUID)
        case logged(MealsLoggedPayload)
        case sessionExpired(generation: UInt64, presentationID: UUID)
    }

    @Dependency(\.mealsClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .onAppear, .loadIfNeeded:
                guard case .idle = state.phase else { return .none }
                return .send(.load)

            case .load:
                let hadContent = !state.meals.isEmpty
                state.phase = hadContent ? .refreshing(previous: state.meals) : .loading
                state.transientError = nil
                let requestID = uuid()
                state.pendingLoadID = requestID
                let request = state.context.requestContext(requestID: requestID)
                return .run { send in
                    do {
                        let meals = try await client.listMeals(request)
                        guard await Self.isCurrent(request, client: client) else { return }
                        await send(.mealsReceived(context: request, meals: meals))
                    } catch {
                        await Self.handleLoadError(error, request: request, send: send, client: client)
                    }
                }

            case .refresh:
                return .send(.load)

            case let .mealsReceived(request, meals):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                state.phase = .loaded(meals)
                state.transientError = nil
                return .none

            case let .loadFailed(request, message):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                if !state.meals.isEmpty {
                    state.phase = .loaded(state.meals)
                    state.transientError = message
                } else {
                    state.phase = .failed(message)
                }
                return .none

            case let .loadUnauthorized(request):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                state.transientError = nil
                state.phase = state.meals.isEmpty
                    ? .failed(String(localized: "meals.error.sessionExpired"))
                    : .loaded(state.meals)
                return .send(.delegate(.sessionExpired(
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .loadCancelled(request):
                guard Self.isAuthorized(state, request: request),
                      state.pendingLoadID == request.requestID else { return .none }
                state.pendingLoadID = nil
                if state.meals.isEmpty {
                    state.phase = .idle
                }
                return .none

            case .dismissTransientError:
                state.transientError = nil
                return .none

            case let .openMeal(meal):
                return .send(.delegate(.openDetail(
                    mealID: meal.id,
                    context: state.context.loggingContext(),
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case .createMeal:
                return .send(.delegate(.openEditor(
                    id: "",
                    name: "",
                    context: state.context.loggingContext(),
                    generation: state.context.generation,
                    presentationID: state.context.id,
                )))

            case let .quickAdd(mealID, portion):
                guard state.context.allowsLogging,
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
                state.pendingSubmissionID = requestID
                state.quickAddState = .submitting(mealID: mealID)
                return .run { send in
                    let result = await client.submitDraft(drafts, [meal.name], meal.name, request)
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
                      state.pendingSubmissionID == payload.requestID,
                      payload.accountID == state.context.accountID,
                      payload.generation == state.context.generation,
                      payload.presentationID == state.context.id else { return .none }
                state.pendingSubmissionID = nil
                switch payload.result {
                case .success:
                    state.quickAddState = .added(mealID: mealID)
                    // Keyed latch: the terminal row is durable, but the fanout
                    // delegate is still queued. Do not release the dismissal
                    // guard until that delegate is processed below.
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
                state.pendingSubmissionID = nil
                return .none

            case let .delegate(delegate):
                if case let .logged(payload) = delegate,
                   state.pendingDeliveryRequestID == payload.requestID
                {
                    state.pendingDeliveryRequestID = nil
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
        guard await isCurrent(request, client: client) else { return }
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
            ))
        }
    }
}

public extension MealList {
    struct Content: View {
        @Bindable private var store: StoreOf<MealList>
        private let showsAddButton: Bool
        /// Flow-level dismissal lock (in-flight write or queued fanout delegate).
        private let dismissalLocked: Bool

        public init(
            store: StoreOf<MealList>,
            showsAddButton: Bool = true,
            dismissalLocked: Bool = false,
        ) {
            self.store = store
            self.showsAddButton = showsAddButton
            self.dismissalLocked = dismissalLocked
        }

        /// A held quick-add must keep the user at the list root, where the flow's
        /// sheet-level dismissal guard applies. Pushing the editor would let that
        /// screen's own `interactiveDismissDisabled(false)` override the guard.
        private var isQuickAddInFlight: Bool {
            if dismissalLocked {
                return true
            }
            if store.isWriteInFlight {
                return true
            }
            return false
        }

        public var body: some View {
            Group {
                switch store.phase {
                case .idle, .loading:
                    ProgressView(String(localized: "meals.list.loading"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    failedView(message)
                case let .loaded(meals), let .refreshing(previous: meals):
                    if meals.isEmpty {
                        emptyView
                    } else {
                        mealList(meals)
                    }
                }
            }
            .navigationTitle("My Meals")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.large)
            #endif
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

        private var emptyView: some View {
            ContentUnavailableView {
                Label(String(localized: "meals.list.empty.title"), systemImage: "fork.knife")
            } description: {
                Text(String(localized: "meals.list.empty.message"))
            } actions: {
                Button {
                    store.send(.createMeal)
                } label: {
                    Text(String(localized: "meals.list.add"))
                }
                .buttonStyle(.borderedProminent)
                .disabled(isQuickAddInFlight)
                .accessibilityIdentifier("meals.list.empty.add")
            }
            .accessibilityIdentifier("meals.list.empty")
        }

        private func failedView(_ message: String) -> some View {
            ScrollView {
                VStack(spacing: 16) {
                    Label {
                        Text(message)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)

                    Button {
                        store.send(.refresh)
                    } label: {
                        Text(String(localized: "meals.list.retry"))
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("meals.list.retry")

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
                        HStack(alignment: .top, spacing: 8) {
                            Label {
                                Text(message)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "checkmark.circle")
                            }
                            .font(.footnote)
                            Spacer(minLength: 8)
                            Button {
                                store.send(.dismissQuickAddMessage)
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(String(localized: "meals.common.dismiss"))
                        }
                        .accessibilityIdentifier("meals.list.quickAdd.message")
                    }
                }

                if let message = store.transientError {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Label {
                                Text(message)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle")
                            }
                            .font(.footnote)
                            .foregroundStyle(.red)
                            Spacer(minLength: 8)
                            Button(String(localized: "meals.list.retry")) {
                                store.send(.refresh)
                            }
                            .font(.footnote)
                        }
                        .accessibilityIdentifier("meals.list.refreshError")
                    }
                }

                Section {
                    ForEach(meals) { meal in
                        mealRow(meal)
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #else
            .listStyle(.inset)
            #endif
            .refreshable { store.send(.refresh) }
            .overlay(alignment: .top) {
                if store.phase.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .padding(6)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityIdentifier("meals.list")
        }

        private func mealRow(_ meal: Meal) -> some View {
            HStack(alignment: .center, spacing: 12) {
                Button {
                    store.send(.openMeal(meal))
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(meal.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let details = rowDetails(meal) {
                                Text(details)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if meal.isDegraded {
                                Label(
                                    String(localized: "meals.list.missing"),
                                    systemImage: "exclamationmark.triangle.fill",
                                )
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("meals.list.missing.\(meal.id)")
                            }
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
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
                    .buttonStyle(.borderless)
                    .accessibilityLabel(
                        String(format: String(localized: "meals.list.quickAdd.a11y"), meal.name),
                    )
                    .accessibilityIdentifier("meals.list.quickAdd.\(meal.id)")
                    .disabled(store.quickAddMessage != nil)
                }
            }
            .padding(.vertical, 2)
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
