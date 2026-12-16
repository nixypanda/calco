import ComposableArchitecture
import Foundation
import SwiftUI
import UIKit

/// Serving grams are stored at full wire precision (up to six decimals) and
/// shown rounded to two decimals only while the field is unfocused.
enum ServingAmountText {
    /// Preserves stored or drafted grams as canonical wire text for state.
    /// Parseable values are canonicalized at six decimals; invalid text is
    /// returned trimmed but otherwise unchanged so validation still blocks
    /// the save. Display formatting never mutates this stored value.
    static func preservedLoaded(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = CatalogDecimal.parseNonNegative(trimmed) else { return trimmed }
        return CatalogDecimal.canonical(value)
    }

    /// Validates a proposed serving-grams edit, keeping one typed decimal
    /// separator and at most six fractional digits. Invalid characters or a
    /// second separator reject the whole edit; separators such as ".5" and "1."
    /// are preserved. Empty text stays empty.
    static func sanitizedInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var result = ""
        var hasSeparator = false
        var fractionDigits = 0
        for character in trimmed {
            if character.isASCII, character.isNumber {
                if hasSeparator {
                    guard fractionDigits < 6 else { continue }
                    fractionDigits += 1
                }
                result.append(character)
            } else if character == "." || character == "," {
                guard !hasSeparator else { return nil }
                hasSeparator = true
                result.append(character)
            } else {
                return nil
            }
        }
        return result
    }
}

@Reducer
public struct FoodEditor {
    public struct LoadPayload: Equatable, Sendable {
        public let definitions: [NutrientDefinition]
        public let food: CustomFood?
    }

    @ObservableState
    public struct State: Equatable, Sendable {
        public let mode: CustomFoodEditorMode
        public let accountID: String
        public let sessionGeneration: UInt64
        public let presentationID: UUID
        public let initialAssistantDraft: AssistantReviewedDraft?
        public let isAssistantReview: Bool

        public var loadPhase: LibraryLoadState = .loading
        public var isSaving = false
        public var submitError: String?
        public var savedFoodID: String?
        public var isDirty = false
        public var hasAttemptedSubmit = false
        public var hasAppliedInitialAssistantDraft = false
        public var loadRequestID: UUID?
        public var saveRequestID: UUID?

        public var name = ""
        public var brand = ""
        public var categoriesText = ""
        public var defaultQuantity = ""
        public var defaultUnit = ""
        public var servings: [ServingEditorRow] = []
        public var nutrientEditor = NutrientEditorState(definitions: [])

        public init(
            mode: CustomFoodEditorMode,
            accountID: String,
            generation: UInt64,
            presentationID: UUID = UUID(),
            assistantDraft: AssistantReviewedDraft? = nil,
            isAssistantReview: Bool = false,
        ) {
            self.mode = mode
            self.accountID = accountID
            sessionGeneration = generation
            self.presentationID = presentationID
            initialAssistantDraft = assistantDraft
            self.isAssistantReview = isAssistantReview
        }

        public var foodID: String? {
            mode.foodID
        }

        public var titleKey: String {
            if isAssistantReview {
                return "library.editor.review.title"
            }
            return mode.isCreate ? "library.editor.create.title" : "library.editor.edit.title"
        }

        public var isLeaveGuarded: Bool {
            hasUnsavedChanges || isSaving || savedFoodID != nil
        }

        public var isFormEditable: Bool {
            if case .loaded = loadPhase {
                !isSaving && savedFoodID == nil
            } else {
                false
            }
        }

        public var hasUnsavedChanges: Bool {
            isDirty && savedFoodID == nil && !isSaving
        }

        public var canSubmit: Bool {
            isFormEditable && !isSaving
        }

        public var requestContext: RequestContext {
            RequestContext(
                accountID: accountID,
                generation: sessionGeneration,
                presentationID: presentationID,
            )
        }

        public func formValues() -> CustomFoodFormValues {
            CustomFoodFormValues(
                name: name,
                brand: brand,
                categoriesText: categoriesText,
                defaultQuantity: defaultQuantity,
                defaultUnit: defaultUnit,
                servings: servings.map {
                    CustomFoodServingInput(unit: $0.unit, gramsPerUnit: $0.gramsPerUnit)
                },
                nutrientEditor: nutrientEditor,
            )
        }
    }

    public enum Action: Equatable, Sendable {
        case load
        case loadCompleted(requestID: UUID, context: RequestContext, result: Result<LoadPayload, LibraryFailure>)
        case submit
        case discardTapped
        case saveCompleted(
            requestID: UUID,
            context: RequestContext,
            generation: UInt64,
            result: Result<String, LibraryFailure>,
        )
        case nameChanged(String)
        case brandChanged(String)
        case categoriesChanged(String)
        case defaultQuantityChanged(String)
        case defaultUnitChanged(String)
        case servingAdded
        case servingRemoved(id: String)
        case servingUpdated(id: String, unit: String?, gramsPerUnit: String?)
        case nutrientAmountChanged(code: String, amount: String)
        case nutrientAdded(code: String)
        case nutrientRemoved(code: String)
        case clearSubmitError
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case discarded
        case saved(id: String, generation: UInt64, presentationID: UUID)
        case sessionExpired(generation: UInt64)
    }

    public struct Client: Sendable {
        public var definitions: @Sendable (RequestContext) async throws -> [NutrientDefinition]
        public var customFood: @Sendable (RequestContext, String) async throws -> CustomFood
        public var create: @Sendable (RequestContext, CustomFoodWriteRequest) async throws -> String
        public var update: @Sendable (RequestContext, String, CustomFoodWriteRequest) async throws -> String
        public static func live(
            service: any LibraryServicing,
            isCurrent: @escaping RequestContextGuard,
        ) -> Self {
            @Sendable func guardContext(_ context: RequestContext) async throws {
                guard await isCurrent(context) else { throw RequestContextError.stale }
            }
            return Self(
                definitions: { context in
                    try await guardContext(context)
                    return try await service.nutrientDefinitions()
                },
                customFood: { context, id in
                    try await guardContext(context)
                    return try await service.customFood(id: id)
                },
                create: { context, request in
                    try await guardContext(context)
                    return try await service.createCustomFood(request)
                },
                update: { context, id, request in
                    try await guardContext(context)
                    return try await service.updateCustomFood(id: id, request: request)
                },
            )
        }
    }

    @Dependency(\.customFoodEditorClient) private var client
    @Dependency(\.uuid) private var uuid

    public init() {}

    public var body: some Reducer<State, Action> {
        Reduce { state, action in
            switch action {
            case .load:
                guard !state.isSaving, state.savedFoodID == nil else { return .none }
                let requestID = uuid()
                state.loadRequestID = requestID
                state.loadPhase = .loading
                state.submitError = nil
                let context = state.requestContext
                let client = client
                let foodID = state.foodID
                return .run { send in
                    do {
                        async let definitions = client.definitions(context)
                        let food: CustomFood? = if let foodID {
                            try await client.customFood(context, foodID)
                        } else {
                            nil
                        }
                        let payload = try await (definitions, food)
                        await send(.loadCompleted(
                            requestID: requestID,
                            context: context,
                            result: .success(LoadPayload(
                                definitions: payload.0, food: payload.1,
                            )),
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
                state.loadRequestID = nil
                switch result {
                case let .success(payload):
                    if let food = payload.food {
                        state.name = food.name
                        state.brand = food.brand ?? ""
                        state.categoriesText = food.categories.joined(separator: ", ")
                        state.defaultQuantity = food.defaultQuantity ?? ""
                        state.defaultUnit = food.defaultUnit ?? ""
                        state.servings = food.servings.map {
                            ServingEditorRow(
                                id: uuid().uuidString.lowercased(),
                                unit: $0.unit,
                                gramsPerUnit: ServingAmountText.preservedLoaded($0.gramsPerUnit),
                            )
                        }
                        state.nutrientEditor = NutrientEditorState(
                            definitions: payload.definitions,
                            initial: food.nutrientsPer100g,
                        )
                    } else {
                        state.nutrientEditor = NutrientEditorState(
                            definitions: payload.definitions,
                        )
                    }
                    state.isDirty = false
                    state.hasAttemptedSubmit = false
                    state.loadPhase = .loaded

                    if let draft = state.initialAssistantDraft,
                       draft.purpose == .customFood,
                       !state.hasAppliedInitialAssistantDraft
                    {
                        state.hasAppliedInitialAssistantDraft = true
                        if !applyAssistantDraft(draft, state: &state) {
                            state.submitError = String(localized: "library.assistant.prefillFailed")
                        }
                    }

                case let .failure(failure):
                    if case .unauthorized = failure {
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    }
                    state.loadPhase = .failed(failure.message)
                }
                return .none
            case .discardTapped:
                guard !state.isSaving, state.savedFoodID == nil else { return .none }
                return .send(.delegate(.discarded))
            case .submit:
                guard state.canSubmit, case .loaded = state.loadPhase else { return .none }
                state.hasAttemptedSubmit = true
                state.submitError = nil
                let values = state.formValues()
                let request: CustomFoodWriteRequest
                switch values.validate() {
                case let .failure(error):
                    state.submitError = values.errorMessage(
                        error, definitions: state.nutrientEditor.definitions,
                    )
                    return .none
                case let .success(validated):
                    request = validated
                }

                state.isSaving = true
                let requestID = uuid()
                state.saveRequestID = requestID
                let context = state.requestContext
                let client = client
                let foodID = state.foodID
                let generation = state.sessionGeneration
                return .run { send in
                    do {
                        let id: String = if let foodID {
                            try await client.update(context, foodID, request)
                        } else {
                            try await client.create(context, request)
                        }
                        await send(.saveCompleted(
                            requestID: requestID, context: context,
                            generation: generation, result: .success(id),
                        ))
                    } catch {
                        await send(.saveCompleted(
                            requestID: requestID,
                            context: context,
                            generation: generation,
                            result: .failure(LibraryFailure.map(error)),
                        ))
                    }
                }
            case let .saveCompleted(requestID, context, generation, result):
                guard requestID == state.saveRequestID,
                      context == state.requestContext,
                      generation == state.sessionGeneration else { return .none }
                state.saveRequestID = nil
                state.isSaving = false
                var savedDelegate: Action?
                switch result {
                case let .success(id):
                    state.savedFoodID = id
                    state.isDirty = false
                    savedDelegate = .delegate(.saved(
                        id: id, generation: generation,
                        presentationID: state.presentationID,
                    ))
                case let .failure(failure):
                    if case .unauthorized = failure {
                        return .send(.delegate(.sessionExpired(generation: state.sessionGeneration)))
                    }
                    if case .uncertain = failure, state.mode.isCreate {
                        state.submitError = String(
                            localized: "library.editor.create.uncertain",
                            defaultValue: """
                            CalCo couldn't confirm whether this food was saved. \
                            Check the library before trying again.
                            """,
                        )
                    } else {
                        state.submitError = failure.message
                    }
                }
                return savedDelegate.map { .send($0) } ?? .none
            case let .nameChanged(value):
                guard state.isFormEditable else { return .none }
                markDirty(&state)
                state.name = value
            case let .brandChanged(value):
                guard state.isFormEditable else { return .none }
                markDirty(&state)
                state.brand = value
            case let .categoriesChanged(value):
                guard state.isFormEditable else { return .none }
                markDirty(&state)
                state.categoriesText = value
            case let .defaultQuantityChanged(value):
                guard state.isFormEditable else { return .none }
                markDirty(&state)
                state.defaultQuantity = value
            case let .defaultUnitChanged(value):
                guard state.isFormEditable else { return .none }
                markDirty(&state)
                state.defaultUnit = value
            case .servingAdded:
                guard state.isFormEditable else { return .none }
                state.servings.append(ServingEditorRow(id: uuid().uuidString.lowercased()))
                markDirty(&state)
            case let .servingRemoved(id):
                guard state.isFormEditable else { return .none }
                state.servings.removeAll { $0.id == id }
                markDirty(&state)
            case let .servingUpdated(id, unit, gramsPerUnit):
                guard state.isFormEditable,
                      let index = state.servings.firstIndex(where: { $0.id == id })
                else { return .none }
                var didChange = false
                if let unit, unit != state.servings[index].unit {
                    state.servings[index].unit = unit
                    didChange = true
                }
                if let gramsPerUnit,
                   let sanitized = ServingAmountText.sanitizedInput(gramsPerUnit),
                   sanitized != state.servings[index].gramsPerUnit
                {
                    state.servings[index].gramsPerUnit = sanitized
                    didChange = true
                }
                guard didChange else { return .none }
                markDirty(&state)
            case let .nutrientAmountChanged(code, amount):
                guard state.isFormEditable else { return .none }
                state.nutrientEditor.setAmount(amount, for: code)
                markDirty(&state)
            case let .nutrientAdded(code):
                guard state.isFormEditable else { return .none }
                state.nutrientEditor.addOptional(code: code)
                markDirty(&state)
            case let .nutrientRemoved(code):
                guard state.isFormEditable else { return .none }
                state.nutrientEditor.remove(code: code)
                markDirty(&state)
            case .clearSubmitError:
                if case .failed = state.loadPhase {
                    state.loadPhase = .loaded
                }
                state.submitError = nil
            case .delegate:
                return .none
            }
            return .none
        }
    }

    /// Applies a fully typed reviewed assistant draft.
    @discardableResult
    private func applyAssistantDraft(
        _ draft: AssistantReviewedDraft,
        state: inout State,
    ) -> Bool {
        guard state.mode.isCreate,
              draft.purpose == .customFood,
              state.isFormEditable else { return false }
        let unitsByCode = Dictionary(
            state.nutrientEditor.definitions.map { ($0.code, $0.unit) },
            uniquingKeysWith: { first, _ in first },
        )
        guard let nutrients = draft.per100gNutrients(unitsByCode: unitsByCode) else {
            return false
        }
        state.name = draft.name
        state.brand = draft.brand ?? ""
        state.categoriesText = draft.categories.joined(separator: ", ")
        state.defaultQuantity = draft.defaultQuantity ?? ""
        state.defaultUnit = draft.defaultUnit ?? ""
        state.servings = draft.servings.map {
            ServingEditorRow(
                id: uuid().uuidString.lowercased(),
                unit: $0.unit,
                gramsPerUnit: ServingAmountText.preservedLoaded($0.gramsPerUnit),
            )
        }
        state.nutrientEditor = NutrientEditorState(
            definitions: state.nutrientEditor.definitions,
            initial: nutrients,
        )
        state.isDirty = true
        return true
    }

    private func markDirty(_ state: inout State) {
        guard !state.isSaving else { return }
        state.isDirty = true
        state.submitError = nil
    }
}

public extension DependencyValues {
    var customFoodEditorClient: FoodEditor.Client {
        get { self[CustomFoodEditorClientKey.self] }
        set { self[CustomFoodEditorClientKey.self] = newValue }
    }
}

private enum CustomFoodEditorClientKey: DependencyKey {
    static let liveValue: FoodEditor.Client = .init(
        definitions: { _ in [] },
        customFood: { _, _ in throw CustomFoodServiceError.notFound("unimplemented") },
        create: { _, _ in throw CustomFoodServiceError.failed("unimplemented") },
        update: { _, _, _ in throw CustomFoodServiceError.failed("unimplemented") },
    )
    static let testValue = liveValue
}

public extension FoodEditor {
    struct Content: View {
        @Bindable public var store: StoreOf<FoodEditor>
        @SwiftUI.State private var isDiscardPresented = false
        @FocusState private var focusedServingID: String?
        @FocusState private var isDefaultQuantityFocused: Bool
        private let presentation: EditorPresentation

        public init(store: StoreOf<FoodEditor>, presentation: EditorPresentation = .page) {
            self.store = store
            self.presentation = presentation
        }

        public var body: some View {
            Form {
                switch store.loadPhase {
                case .loading:
                    ContentState(
                        kind: .loading(message: String(localized: "library.editor.loading")),
                        placement: .row,
                    )
                case let .failed(message):
                    Notice(message: message, tone: .error, font: .body)
                    Button(String(localized: "foodDetail.retry")) { store.send(.load) }
                case .loaded:
                    editorContent
                }
            }
            .navigationTitle(Text(LocalizedStringKey(store.titleKey)))
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(presentation.usesCancel || store.isLeaveGuarded)
            .toolbar {
                // Sheets and panes have no parent to go back to, so Cancel
                // reuses the same dirty-discard flow as the guarded Back.
                if presentation.usesCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "diary.common.cancel")) { requestClose() }
                            .disabled(store.isSaving || store.savedFoodID != nil)
                            .accessibilityIdentifier("library.editor.cancel")
                    }
                }
                if !presentation.usesCancel, store.isLeaveGuarded {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { requestClose() } label: {
                            Label(String(localized: "library.common.back"), systemImage: "chevron.left")
                        }
                        .disabled(store.isSaving || store.savedFoodID != nil)
                        .accessibilityIdentifier("library.editor.back")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { store.send(.submit) } label: {
                        HStack(spacing: 6) {
                            if store.isSaving {
                                ProgressView().controlSize(.small)
                            }
                            Text(String(localized: store.isSaving ? "diary.editor.saving" : "library.editor.save"))
                        }
                    }
                    .disabled(!store.canSubmit)
                    .accessibilityIdentifier("library.editor.save")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(String(localized: "library.common.done")) {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil, from: nil, for: nil,
                        )
                    }
                    .accessibilityIdentifier("library.editor.keyboard.done")
                }
            }
            .interactiveDismissDisabled(store.isLeaveGuarded)
            .alert(String(localized: "diary.editor.discard.title"), isPresented: $isDiscardPresented) {
                Button(String(localized: "diary.editor.discard.action"), role: .destructive) {
                    store.send(.discardTapped)
                }
                Button(String(localized: "diary.common.cancel"), role: .cancel) {}
            } message: {
                Text(String(localized: "editor.discard.message"))
            }
            .onAppear {
                guard case .loading = store.loadPhase, store.loadRequestID == nil else { return }
                store.send(.load)
            }
            .accessibilityIdentifier("library.editor")
        }

        private func requestClose() {
            guard !store.isSaving, store.savedFoodID == nil else { return }
            if store.hasUnsavedChanges {
                isDiscardPresented = true
            } else {
                store.send(.discardTapped)
            }
        }

        @ViewBuilder
        private var editorContent: some View {
            Section {
                TextField(String(localized: "library.editor.name"), text: Binding(
                    get: { store.name },
                    set: { store.send(.nameChanged($0)) },
                ))
                .disabled(!store.isFormEditable)
                .accessibilityIdentifier("library.editor.name")
                TextField(String(localized: "library.editor.brand"), text: Binding(
                    get: { store.brand },
                    set: { store.send(.brandChanged($0)) },
                ))
                .disabled(!store.isFormEditable)
                TextField(String(localized: "library.editor.categories"), text: Binding(
                    get: { store.categoriesText },
                    set: { store.send(.categoriesChanged($0)) },
                ))
                .disabled(!store.isFormEditable)
            }

            Section {
                TextField(String(localized: "library.editor.quantity"), text: Binding(
                    get: {
                        FocusAwareAmountText.display(
                            store.defaultQuantity,
                            isFocused: isDefaultQuantityFocused,
                        )
                    },
                    set: {
                        if FocusAwareAmountText.shouldStore(
                            incoming: $0, current: store.defaultQuantity,
                            isFocused: isDefaultQuantityFocused,
                        ) {
                            store.send(.defaultQuantityChanged($0))
                        }
                    },
                ))
                .focused($isDefaultQuantityFocused)
                .accessibilityIdentifier("library.editor.quantity")
                .keyboardType(.decimalPad)
                .disabled(!store.isFormEditable)
                TextField(String(localized: "library.editor.unit"), text: Binding(
                    get: { store.defaultUnit },
                    set: { store.send(.defaultUnitChanged($0)) },
                ))
                .disabled(!store.isFormEditable)
            }

            if !store.mode.isCreate {
                Section {
                    ForEach(store.servings) { row in
                        servingRow(row)
                    }
                    Button(String(localized: "library.editor.serving.add")) {
                        store.send(.servingAdded)
                    }
                    .disabled(!store.isFormEditable)
                } header: {
                    Text(String(localized: "library.editor.servings"))
                }
            }

            NutrientEditor(
                title: String(localized: "library.editor.nutrients"),
                state: store.nutrientEditor,
                isDisabled: !store.isFormEditable,
                onAmountChange: { amount, code in
                    store.send(.nutrientAmountChanged(code: code, amount: amount))
                },
                onAddOptional: { store.send(.nutrientAdded(code: $0)) },
                onRemove: { store.send(.nutrientRemoved(code: $0)) },
            )

            Section {
                if let error = store.submitError {
                    Notice(
                        message: error,
                        tone: .error,
                        font: .body,
                        messageIdentifier: "library.editor.error",
                    )
                }
                if let id = store.savedFoodID {
                    Text(String(format: String(localized: "library.editor.saved"), id))
                }
            }
        }

        /// Focused editing shows the raw stored grams; unfocused shows the
        /// two-decimal display formatting without mutating stored state.
        private func servingGramsText(_ row: ServingEditorRow) -> String {
            FocusAwareAmountText.display(
                row.gramsPerUnit,
                isFocused: focusedServingID == row.id,
            )
        }

        @ViewBuilder
        private func servingRow(_ row: ServingEditorRow) -> some View {
            let content = HStack {
                TextField(String(localized: "library.editor.serving.unit"), text: Binding(
                    get: { row.unit },
                    set: { store.send(.servingUpdated(id: row.id, unit: $0, gramsPerUnit: nil)) },
                ))
                TextField(String(localized: "library.editor.serving.grams"), text: Binding(
                    get: { servingGramsText(row) },
                    set: {
                        if FocusAwareAmountText.shouldStore(
                            incoming: $0, current: row.gramsPerUnit,
                            isFocused: focusedServingID == row.id,
                        ) {
                            store.send(.servingUpdated(id: row.id, unit: nil, gramsPerUnit: $0))
                        }
                    },
                ))
                .focused($focusedServingID, equals: row.id)
                .keyboardType(.decimalPad)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if store.isFormEditable {
                    Button(role: .destructive) {
                        store.send(.servingRemoved(id: row.id))
                    } label: {
                        Label(
                            String(localized: "library.editor.serving.remove"),
                            systemImage: "trash",
                        )
                    }
                }
            }

            if store.isFormEditable {
                content.accessibilityAction(
                    named: Text(String(localized: "library.editor.serving.remove")),
                ) {
                    store.send(.servingRemoved(id: row.id))
                }
            } else {
                content
            }
        }
    }
}
