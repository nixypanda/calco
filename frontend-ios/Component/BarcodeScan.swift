import ComposableArchitecture
import Foundation
import SwiftUI

public struct BarcodeClient: Sendable {
    public var lookup: @Sendable (_ barcode: String) async throws -> BarcodeLookup
    public static func live(service: any BarcodeServicing) -> Self {
        Self { barcode in
            try await service.lookupBarcode(barcode)
        }
    }

    public static let unimplemented = Self(
        lookup: { _ in
            fatalError("Unimplemented: BarcodeClient.lookup")
        },
    )
}

private enum BarcodeClientKey: DependencyKey {
    static let liveValue: BarcodeClient = .unimplemented
    static let testValue: BarcodeClient = .unimplemented
}

public extension DependencyValues {
    var barcodeClient: BarcodeClient {
        get { self[BarcodeClientKey.self] }
        set { self[BarcodeClientKey.self] = newValue }
    }
}

@Reducer
public struct BarcodeScan: Sendable {
    @ObservableState
    public struct State: Equatable, Sendable {
        public fileprivate(set) var barcodeInput: String
        public fileprivate(set) var lookup: Lookup

        public let sessionGeneration: UInt64

        public init(barcodeInput: String = "", lookup: Lookup = .idle, sessionGeneration: UInt64) {
            self.barcodeInput = barcodeInput
            self.lookup = lookup
            self.sessionGeneration = sessionGeneration
        }

        public var isBusy: Bool {
            if case .lookingUp = lookup {
                true
            } else {
                false
            }
        }
    }

    public enum Lookup: Equatable, Sendable {
        case idle
        case invalid(BarcodeValidationError)
        case lookingUp(requestID: UUID, barcode: String)
        case found(BarcodeLookup)
        case notFound(barcode: String)
        case failed(barcode: String, error: BarcodeServiceError)
    }

    public enum Action: Sendable {
        case barcodeChanged(String)
        case lookupSubmitted
        case lookupResponse(requestID: UUID, barcode: String, Result<BarcodeLookup, BarcodeServiceError>)
        case foundProductSelected
        case createCustomFoodDraftSelected
        case retrySubmitted
        case cancelLookup
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case selectedProduct(BarcodeLookup, generation: UInt64)
        case createCustomFoodDraft(BarcodeCustomFoodDraft, generation: UInt64)
        case sessionExpired(reason: SessionUnavailableReason, generation: UInt64)
    }

    private enum CancelID {
        case lookup
    }

    @Dependency(\.barcodeClient) var barcodeClient
    @Dependency(\.uuid) var uuid

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in handle(&state, action: action) }
    }

    func handle(_ state: inout State, action: Action) -> Effect<Action> {
        switch action {
        case let .barcodeChanged(raw):
            let sanitized = BarcodeValidation.sanitizedInput(raw)
            guard sanitized != state.barcodeInput else { return .none }
            state.barcodeInput = sanitized
            state.lookup = .idle
            return .cancel(id: CancelID.lookup)

        case .lookupSubmitted:
            return submitLookup(&state)

        case .retrySubmitted:
            guard !state.isBusy else { return .none }
            return submitLookup(&state)

        case .cancelLookup:
            if case .lookingUp = state.lookup {
                state.lookup = .idle
            }
            return .cancel(id: CancelID.lookup)

        case let .lookupResponse(requestID, barcode, result):
            guard case let .lookingUp(currentRequestID, currentBarcode) = state.lookup,
                  currentRequestID == requestID,
                  currentBarcode == barcode
            else {
                return .none
            }

            switch result {
            case let .success(lookup):
                state.lookup = .found(lookup)
                return .none

            case let .failure(error):
                if error.isCancelled {
                    state.lookup = .idle
                    return .none
                }
                if error.isUnauthorized {
                    state.lookup = .failed(barcode: barcode, error: .unauthorized)
                    return .send(.delegate(.sessionExpired(reason: .expired, generation: state.sessionGeneration)))
                }
                if case let .notFound(missingBarcode) = error {
                    state.lookup = .notFound(barcode: missingBarcode)
                    return .none
                }
                state.lookup = .failed(barcode: barcode, error: error)
                return .none
            }

        case .foundProductSelected:
            guard case let .found(lookup) = state.lookup else { return .none }
            return .send(.delegate(.selectedProduct(lookup, generation: state.sessionGeneration)))

        case .createCustomFoodDraftSelected:
            guard case let .notFound(barcode) = state.lookup else { return .none }
            return .send(.delegate(.createCustomFoodDraft(
                BarcodeCustomFoodDraft(barcode: barcode),
                generation: state.sessionGeneration,
            )))

        case .delegate:
            return .none
        }
    }

    private func submitLookup(_ state: inout State) -> Effect<Action> {
        let value = state.barcodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        switch BarcodeValidation.validated(value) {
        case let .failure(validationError):
            state.lookup = .invalid(validationError)
            return .cancel(id: CancelID.lookup)

        case let .success(barcode):
            let requestID = uuid()
            state.lookup = .lookingUp(requestID: requestID, barcode: barcode)
            return .run { [barcodeClient, requestID, barcode] send in
                do {
                    let lookup = try await barcodeClient.lookup(barcode)
                    await send(.lookupResponse(requestID: requestID, barcode: barcode, .success(lookup)))
                } catch let error as BarcodeServiceError {
                    await send(.lookupResponse(requestID: requestID, barcode: barcode, .failure(error)))
                } catch is CancellationError {
                    await send(.lookupResponse(requestID: requestID, barcode: barcode, .failure(.cancelled)))
                } catch {
                    await send(.lookupResponse(
                        requestID: requestID,
                        barcode: barcode,
                        .failure(.server(error.localizedDescription)),
                    ))
                }
            }
            .cancellable(id: CancelID.lookup, cancelInFlight: true)
        }
    }
}

private extension BarcodeServiceError {
    var isCancelled: Bool {
        if case .cancelled = self {
            true
        } else {
            false
        }
    }

    var isUnauthorized: Bool {
        if case .unauthorized = self {
            true
        } else {
            false
        }
    }
}

public extension BarcodeScan {
    struct Content: View {
        private let store: StoreOf<BarcodeScan>
        @FocusState private var isFieldFocused: Bool

        public init(store: StoreOf<BarcodeScan>) {
            self.store = store
        }

        public var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(String(localized: "barcode.intro"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    inputRow
                    content
                }
                .padding()
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(String(localized: "barcode.title"))
            .onAppear {
                isFieldFocused = true
            }
        }

        private var barcodeBinding: Binding<String> {
            Binding(
                get: { store.barcodeInput },
                set: { store.send(.barcodeChanged($0)) },
            )
        }

        private var inputRow: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "barcode")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(String(localized: "barcode.field"), text: barcodeBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospacedDigit())
                        .focused($isFieldFocused)
                        .submitLabel(.search)
                        .onSubmit { store.send(.lookupSubmitted) }
                        .modifier(BarcodeKeyboardModifier())
                        .accessibilityIdentifier("barcode.field")
                        .accessibilityLabel(String(localized: "barcode.field"))

                    Button(String(localized: "barcode.lookup")) {
                        store.send(.lookupSubmitted)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || store.barcodeInput.isEmpty)
                    .accessibilityIdentifier("barcode.lookup")
                }
                Text(String(localized: "barcode.lengthHint"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }

        @ViewBuilder
        private var content: some View {
            switch store.lookup {
            case .idle:
                EmptyView()

            case let .invalid(error):
                errorCard(message: error.message, canRetry: false)

            case .lookingUp:
                HStack(spacing: 12) {
                    ProgressView()
                    Text(String(localized: "barcode.loading"))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "barcode.cancel"), role: .cancel) {
                        store.send(.cancelLookup)
                    }
                    .accessibilityIdentifier("barcode.cancel")
                }
                .accessibilityIdentifier("barcode.loading")

            case let .found(lookup):
                resultCard(lookup)

            case let .notFound(barcode):
                notFoundCard(barcode)

            case let .failed(_, error):
                errorCard(message: error.message, canRetry: error.canRetry)
            }
        }

        private func resultCard(_ lookup: BarcodeLookup) -> some View {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text(lookup.product.name)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    if let brand = lookup.product.brand, !brand.isEmpty {
                        Text(brand)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text(originText(lookup.lookup))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("barcode.result.origin")
                    if let barcode = lookup.product.barcode {
                        Text(barcode)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    nutrientLine(lookup.product.nutritionSummary.per100g)
                    Button {
                        store.send(.foundProductSelected)
                    } label: {
                        Label(String(localized: "barcode.result.log"), systemImage: "plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("barcode.result.log")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("barcode.result")
        }

        private func originText(_ meta: BarcodeLookupMeta) -> String {
            switch meta.origin {
            case .local: String(localized: "barcode.result.origin.local")
            case .openFoodFacts: meta.note ?? String(localized: "barcode.result.origin.openFoodFacts")
            }
        }

        private func nutrientLine(_ summary: NutritionSummary) -> some View {
            let values = [
                (NutrientCodes.energyKcal, summary.energyKcal, "kcal"),
                (NutrientCodes.proteinG, summary.proteinG, "g"),
                (NutrientCodes.carbsG, summary.carbsG, "g"),
                (NutrientCodes.fatG, summary.fatG, "g"),
            ].compactMap { entry -> String? in
                let (code, amount, unit) = entry
                guard let amount, !amount.isEmpty else { return nil }
                let label = switch code {
                case NutrientCodes.energyKcal:
                    String(localized: "barcode.nutrient.energy")
                case NutrientCodes.proteinG:
                    String(localized: "barcode.nutrient.protein")
                case NutrientCodes.carbsG:
                    String(localized: "barcode.nutrient.carbs")
                default:
                    String(localized: "barcode.nutrient.fat")
                }
                return "\(label) \(DisplayNumberFormat.decimal(amount)) \(unit)"
            }
            return Text(verbatim: values.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("barcode.result.nutrients")
        }

        private func notFoundCard(_ barcode: String) -> some View {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        String(localized: "barcode.notFound.title"),
                        systemImage: "barcode",
                    )
                    .font(.headline)
                    Text(String(localized: "barcode.notFound.message"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(barcode)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Button {
                        store.send(.createCustomFoodDraftSelected)
                    } label: {
                        Label(
                            String(localized: "barcode.notFound.create"),
                            systemImage: "square.and.pencil",
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("barcode.notFound.create")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("barcode.notFound")
        }

        private func errorCard(message: String, canRetry: Bool) -> some View {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        String(localized: "barcode.error.title"),
                        systemImage: "exclamationmark.triangle",
                    )
                    .font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if canRetry {
                        Button(String(localized: "barcode.retry")) {
                            store.send(.retrySubmitted)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("barcode.retry")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("barcode.error")
        }
    }
}

private struct BarcodeKeyboardModifier: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
            content
                .keyboardType(.numberPad)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        #else
            content
        #endif
    }
}
