import ComposableArchitecture
import Foundation
import SwiftUI

@Reducer
public struct CustomFoodShow {
    public enum Phase: Equatable, Sendable {
        case loading
        case loaded(CustomFood)
        case removed
        case failed(String, pose: RingoFailurePose? = nil)
    }

    public enum DeletePhase: Equatable, Sendable {
        case idle
        case confirming
        case deleting
        case failed(String)
    }

    @ObservableState
    public struct State: Equatable, Sendable {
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
        case delete
        case cancelDelete
        case confirmDelete
        case deleteCompleted(
            requestID: UUID,
            context: RequestContext,
            generation: UInt64,
            result: Result<LibraryDeleteSucceeded, LibraryFailure>,
        )
        /// `foods` is nil when the check itself failed: the delete stays unresolved.
        case uncertainDeleteResolved(requestID: UUID, context: RequestContext, generation: UInt64, foods: [CustomFood]?)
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
                        state.phase = .failed(failure.message, pose: .from(failure))
                    }
                }
                return .none

            case .delete:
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
                    return .send(.delegate(.deleted(
                        id: state.foodID, generation: state.sessionGeneration,
                    )))
                case let .failure(failure):
                    switch failure {
                    case .unauthorized:
                        state.deletePhase = .failed(failure.message)
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    case .notFound:
                        return .send(.delegate(.deleted(
                            id: state.foodID, generation: state.sessionGeneration,
                        )))
                    case .uncertain:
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
                                foods: foods,
                            ))
                        }
                    case let .failed(message), let .conflict(message):
                        state.deletePhase = .failed(message)
                    case .rateLimited:
                        state.deletePhase = .failed(
                            String(localized: "foodDetail.error.rateLimited"),
                        )
                    case .unreachable:
                        state.deletePhase = .failed(failure.message)
                    }
                }
                return .none

            case let .uncertainDeleteResolved(requestID, context, generation, foods):
                guard requestID == state.deleteRequestID,
                      context == state.requestContext,
                      generation == state.sessionGeneration else { return .none }
                state.deleteRequestID = nil
                if foods?.contains(where: { $0.id == state.foodID }) ?? true {
                    state.deletePhase = .failed(String(localized: "library.detail.deleteUncertain"))
                } else {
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
                    ContentState(
                        kind: .loading(message: String(localized: "library.detail.loading")),
                        placement: .row,
                    )
                    .listRowBackground(FamilyPalette.card)
                case .removed:
                    Text(String(localized: "library.detail.removed"))
                        .listRowBackground(FamilyPalette.card)
                case let .failed(message, pose):
                    ContentState.loadFailure(
                        message: message,
                        pose: pose,
                        retry: UiAction(String(localized: "foodDetail.retry")) { store.send(.load) },
                    )
                    .listRowBackground(FamilyPalette.card)
                case let .loaded(food):
                    loadedContent(food)
                }
            }
            .scrollContentBackground(.hidden)
            .background(FamilyPalette.paper)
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
                .listRowBackground(FamilyPalette.card)
            }
            if let url = FoodSourceLink.url(food.sourceURL), let host = FoodSourceLink.host(url) {
                Section {
                    Link(destination: url) {
                        LabeledContent(String(localized: "library.detail.foundOnline")) {
                            Text(verbatim: host)
                        }
                    }
                    .accessibilityIdentifier("library.detail.foundOnline")
                }
                .listRowBackground(FamilyPalette.card)
            }
            if !food.categories.isEmpty {
                Section {
                    Text(food.categories.joined(separator: ", "))
                } header: {
                    Text(String(localized: "library.editor.categories"))
                }
                .listRowBackground(FamilyPalette.card)
            }
            if !food.nutrients.isEmpty {
                Section {
                    MacroBreakdown { code in
                        food.nutrients.first { $0.code.caseInsensitiveCompare(code) == .orderedSame }?.amountPer100g
                    }
                    .accessibilityIdentifier("library.detail.macros")
                    NutritionTable(rows: food.nutrients.map { nutrient in
                        NutritionTableRow(
                            id: nutrient.code,
                            name: logNutritionLabel(for: nutrient.code),
                            amount: DisplayNumberFormat.decimal(nutrient.amountPer100g),
                            unit: nutrient.unit,
                        )
                    }, accessibilityScope: "library.detail.nutrients")
                } header: {
                    Text(String(localized: "library.editor.nutrients"))
                }
                .listRowBackground(FamilyPalette.card)
            }
            if let quantity = food.defaultQuantity, let unit = food.defaultUnit,
               !quantity.isEmpty, !unit.isEmpty
            {
                Section {
                    LabeledContent {
                        Text("\(quantity) \(unit)")
                            .numeral(.body)
                    } label: {
                        Text(String(localized: "library.detail.defaultPortion"))
                    }
                }
                .listRowBackground(FamilyPalette.card)
            }
            if !food.servings.isEmpty {
                Section {
                    ForEach(food.servings) { serving in
                        LabeledContent {
                            Text(String(
                                format: String(localized: "library.detail.gramsPerServing"),
                                DisplayNumberFormat.decimal(serving.gramsPerUnit),
                            ))
                            .numeral(.body)
                        } label: {
                            Text(serving.unit)
                        }
                    }
                } header: {
                    Text(String(localized: "library.detail.servings"))
                }
                .listRowBackground(FamilyPalette.card)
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
                .listRowBackground(FamilyPalette.card)
                .accessibilityIdentifier("library.detail.units")
            }
            Section {
                Button(String(localized: "library.detail.delete"), role: .destructive) {
                    store.send(.delete)
                }
                .disabled(store.isDeleting || store.isConfirmingDelete)
                .accessibilityIdentifier("library.detail.delete")
                if let error = store.deleteErrorMessage {
                    Notice(
                        message: error,
                        tone: .error,
                        font: .body,
                        messageIdentifier: "library.detail.delete.error",
                    )
                    Button(String(localized: "diary.common.dismiss")) {
                        store.send(.clearDeleteError)
                    }
                }
            }
            .listRowBackground(FamilyPalette.card)
        }
    }
}
