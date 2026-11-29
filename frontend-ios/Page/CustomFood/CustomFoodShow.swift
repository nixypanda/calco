import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public struct CustomFoodShow {
    public enum Phase: Equatable, Sendable {
        case loading
        case loaded(CustomFood)
        case removed
        case failed(String)
    }

    public enum DeletePhase: Equatable, Sendable {
        case idle
        /// Destructive intent acknowledged; no transport has been issued.
        case confirming
        case deleting
        case failed(String)
    }

    @ObservableState
    public struct State: Equatable {
        public let foodID: String
        public let accountID: String
        public let sessionGeneration: UInt64
        public let presentationID: UUID
        public var phase: Phase = .loading
        public var deletePhase: DeletePhase = .idle
        public var loadRequestID: UUID?
        public var deleteRequestID: UUID?

        public init(
            foodID: String,
            accountID: String,
            generation: UInt64,
            presentationID: UUID = UUID(),
        ) {
            self.foodID = foodID
            self.accountID = accountID
            sessionGeneration = generation
            self.presentationID = presentationID
        }

        public var food: CustomFood? {
            if case let .loaded(food) = phase {
                food
            } else {
                nil
            }
        }

        public var isDeleting: Bool {
            if case .deleting = deletePhase {
                true
            } else {
                false
            }
        }

        public var isConfirmingDelete: Bool {
            if case .confirming = deletePhase {
                true
            } else {
                false
            }
        }

        public var deleteErrorMessage: String? {
            if case let .failed(message) = deletePhase {
                message
            } else {
                nil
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
        case loadCompleted(requestID: UUID, context: RequestContext, result: Result<CustomFood, LibraryFailure>)
        /// First destructive tap: opens the final confirmation only.
        case delete
        case cancelDelete
        /// Explicit confirmation: issues exactly one guarded DELETE.
        case confirmDelete
        case deleteCompleted(
            requestID: UUID,
            context: RequestContext,
            generation: UInt64,
            result: Result<LibraryDeleteSucceeded, LibraryFailure>,
        )
        case uncertainDeleteResolved(requestID: UUID, context: RequestContext, generation: UInt64, foods: [CustomFood])
        case clearDeleteError
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case deleted(id: String, generation: UInt64)
        case edit(id: String, generation: UInt64)
        case sessionExpired(generation: UInt64)
    }

    @Dependency(\.libraryClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .load:
                let requestID = uuid()
                state.loadRequestID = requestID
                state.phase = .loading
                let context = state.requestContext
                let client = client
                let id = state.foodID
                return .run { send in
                    do {
                        let food = try await client.customFood(context, id)
                        await send(.loadCompleted(
                            requestID: requestID, context: context, result: .success(food),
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
                      context == state.requestContext,
                      case .loading = state.phase
                else {
                    return .none
                }
                state.loadRequestID = nil
                switch result {
                case let .success(food):
                    state.phase = .loaded(food)
                case let .failure(failure):
                    if case .unauthorized = failure {
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    }
                    if case .notFound = failure {
                        state.phase = .removed
                    } else {
                        state.phase = .failed(failure.message)
                    }
                }
                return .none

            case .delete:
                // First tap never reaches the service. Re-entry while a delete
                // is in flight is ignored; a failed delete can be reconfirmed.
                guard !state.isDeleting, !state.isConfirmingDelete,
                      state.food != nil else { return .none }
                state.deletePhase = .confirming
                return .none

            case .cancelDelete:
                guard state.isConfirmingDelete else { return .none }
                state.deletePhase = .idle
                return .none

            case .confirmDelete:
                guard state.isConfirmingDelete, !state.isDeleting,
                      state.food != nil else { return .none }
                state.deletePhase = .deleting
                let requestID = uuid()
                state.deleteRequestID = requestID
                let context = state.requestContext
                let client = client
                let id = state.foodID
                let generation = state.sessionGeneration
                return .run { send in
                    do {
                        try await client.delete(context, id)
                        await send(.deleteCompleted(
                            requestID: requestID, context: context,
                            generation: generation, result: .success(LibraryDeleteSucceeded()),
                        ))
                    } catch {
                        await send(.deleteCompleted(
                            requestID: requestID,
                            context: context,
                            generation: generation,
                            result: .failure(LibraryFailure.map(error)),
                        ))
                    }
                }

            case let .deleteCompleted(requestID, context, generation, result):
                guard requestID == state.deleteRequestID,
                      context == state.requestContext,
                      generation == state.sessionGeneration else { return .none }
                state.deleteRequestID = nil
                switch result {
                case .success:
                    // Retain `.deleting` until the delegate is processed; the
                    // cleared request ID already blocks stale/duplicate replies.
                    return .send(.delegate(.deleted(
                        id: state.foodID, generation: state.sessionGeneration,
                    )))
                case let .failure(failure):
                    switch failure {
                    case .unauthorized:
                        state.deletePhase = .failed(failure.message)
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    case .notFound:
                        // A repeated DELETE after a lost success is a success;
                        // keep the busy lifecycle through the delegate too.
                        return .send(.delegate(.deleted(
                            id: state.foodID, generation: state.sessionGeneration,
                        )))
                    case .uncertain:
                        // Refresh the authoritative list before offering another
                        // destructive action; never blindly retry the DELETE.
                        let resolutionID = uuid()
                        state.deleteRequestID = resolutionID
                        let client = client
                        let resolvedContext = state.requestContext
                        let resolvedGeneration = state.sessionGeneration
                        return .run { send in
                            let foods = try? await client.list(resolvedContext)
                            await send(.uncertainDeleteResolved(
                                requestID: resolutionID,
                                context: resolvedContext,
                                generation: resolvedGeneration,
                                foods: foods ?? [],
                            ))
                        }
                    case let .failed(message), let .conflict(message):
                        state.deletePhase = .failed(message)
                    case .rateLimited:
                        state.deletePhase = .failed(
                            String(localized: "foodDetail.error.rateLimited"),
                        )
                    }
                }
                return .none

            case let .uncertainDeleteResolved(requestID, context, generation, foods):
                guard requestID == state.deleteRequestID,
                      context == state.requestContext,
                      generation == state.sessionGeneration else { return .none }
                state.deleteRequestID = nil
                if foods.contains(where: { $0.id == state.foodID }) {
                    state.deletePhase = .failed(String(localized: "library.detail.deleteUncertain"))
                } else {
                    // Known success: stay busy until the delegate lands.
                    return .send(.delegate(.deleted(
                        id: state.foodID, generation: state.sessionGeneration,
                    )))
                }
                return .none

            case .clearDeleteError:
                if case .failed = state.deletePhase {
                    state.deletePhase = .idle
                }
                return .none

            case let .delegate(delegate):
                // Terminal success is released only here, atomically with the
                // parent consuming the deletion and removing this child.
                if case .deleted = delegate {
                    state.deletePhase = .idle
                }
                return .none
            }
        }
    }
}

public extension CustomFoodShow {
    struct Content: View {
        @Bindable public var store: StoreOf<CustomFoodShow>

        public var body: some View {
            Form {
                switch store.phase {
                case .loading:
                    HStack {
                        ProgressView()
                        Text(String(localized: "library.detail.loading"))
                    }
                case .removed:
                    Text(String(localized: "library.detail.removed"))
                case let .failed(message):
                    Text(message).foregroundStyle(.red)
                    Button(String(localized: "foodDetail.retry")) { store.send(.load) }
                case let .loaded(food):
                    loadedContent(food)
                }
            }
            .navigationTitle(store.food?.name ?? String(localized: "library.detail.title"))
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    if store.food != nil {
                        Button(String(localized: "library.detail.edit")) {
                            store.send(.delegate(.edit(
                                id: store.foodID, generation: store.sessionGeneration,
                            )))
                        }
                        .accessibilityIdentifier("library.detail.edit")
                    }
                }
            }
            .alert(
                String(localized: "library.detail.delete.confirmTitle"),
                isPresented: Binding(
                    get: { store.isConfirmingDelete },
                    set: {
                        if !$0 {
                            store.send(.cancelDelete)
                        }
                    },
                ),
            ) {
                Button(String(localized: "library.detail.delete.confirmAction"), role: .destructive) {
                    store.send(.confirmDelete)
                }
                .accessibilityIdentifier("library.detail.delete.confirm.action")
                Button(String(localized: "diary.common.cancel"), role: .cancel) {
                    store.send(.cancelDelete)
                }
                .accessibilityIdentifier("library.detail.delete.confirm.cancel")
            } message: {
                Text(String(localized: "library.detail.delete.confirmMessage"))
            }
            .accessibilityIdentifier("library.detail.delete.confirm")
            .onAppear { store.send(.load) }
            .accessibilityIdentifier("library.detail")
        }

        /// The title already carries the name; every section below shows only data
        /// actually present in the loaded DTO. Missing values are omitted and
        /// unparseable values render as "—" rather than a fabricated zero.
        @ViewBuilder
        private func loadedContent(_ food: CustomFood) -> some View {
            if let brand = food.brand, !brand.isEmpty {
                Section {
                    LabeledContent(String(localized: "library.adHoc.brand"), value: brand)
                }
            }
            if !food.categories.isEmpty {
                Section {
                    Text(food.categories.joined(separator: ", "))
                } header: {
                    Text(String(localized: "library.editor.categories"))
                }
            }
            if !food.nutrients.isEmpty {
                Section {
                    NutritionTable(rows: food.nutrients.map { nutrient in
                        NutritionTableRow(
                            id: nutrient.code,
                            name: logNutritionLabel(for: nutrient.code),
                            amount: DisplayNumberFormat.decimal(nutrient.amountPer100g),
                            unit: nutrient.unit,
                        )
                    })
                } header: {
                    Text(String(localized: "library.editor.nutrients"))
                }
                .accessibilityIdentifier("library.detail.nutrients")
            }
            if let quantity = food.defaultQuantity, let unit = food.defaultUnit,
               !quantity.isEmpty, !unit.isEmpty
            {
                Section {
                    LabeledContent(
                        String(localized: "library.detail.defaultPortion"),
                        value: "\(quantity) \(unit)",
                    )
                }
            }
            if !food.servings.isEmpty {
                Section {
                    ForEach(food.servings) { serving in
                        LabeledContent(
                            serving.unit,
                            value: String(
                                format: String(localized: "library.detail.gramsPerServing"),
                                DisplayNumberFormat.decimal(serving.gramsPerUnit),
                            ),
                        )
                    }
                } header: {
                    Text(String(localized: "library.detail.servings"))
                }
                .accessibilityIdentifier("library.detail.servings")
            }
            if !food.allowedUnits.isEmpty {
                Section {
                    ForEach(food.allowedUnits) { unit in
                        LabeledContent(unit.name, value: unit.code)
                    }
                } header: {
                    Text(String(localized: "library.editor.unit"))
                }
                .accessibilityIdentifier("library.detail.units")
            }
            Section {
                Button(String(localized: "library.detail.delete"), role: .destructive) {
                    store.send(.delete)
                }
                .disabled(store.isDeleting || store.isConfirmingDelete)
                .accessibilityIdentifier("library.detail.delete")
                if let error = store.deleteErrorMessage {
                    Text(error).foregroundStyle(.red)
                        .accessibilityIdentifier("library.detail.delete.error")
                    Button(String(localized: "diary.common.dismiss")) {
                        store.send(.clearDeleteError)
                    }
                }
            } header: {
                Text(String(localized: "library.detail.delete"))
            } footer: {
                Text(String(localized: "library.detail.delete.footnote"))
            }
        }
    }
}
