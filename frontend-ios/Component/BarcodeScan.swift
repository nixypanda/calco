import ComposableArchitecture
import Foundation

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

private enum BarcodeCameraClientKey: DependencyKey {
    static let liveValue = BarcodeCameraClient.live
    static let testValue = BarcodeCameraClient {
        reportIssue("Unimplemented: BarcodeCameraClient.prepare")
        return .unsupported
    }
}

public extension DependencyValues {
    var barcodeCameraClient: BarcodeCameraClient {
        get { self[BarcodeCameraClientKey.self] }
        set { self[BarcodeCameraClientKey.self] = newValue }
    }
}

@Reducer
public struct BarcodeScan: Sendable {
    @ObservableState
    public struct State: Equatable, Sendable {
        public fileprivate(set) var barcodeInput: String
        public fileprivate(set) var lookup: Lookup
        public fileprivate(set) var camera: Camera
        public let sessionGeneration: UInt64
        /// Hands over the number instead of looking it up.
        let onlyCaptures: Bool

        public init(
            barcodeInput: String = "",
            lookup: Lookup = .idle,
            camera: Camera = .idle,
            sessionGeneration: UInt64,
            onlyCaptures: Bool = false,
        ) {
            self.barcodeInput = barcodeInput
            self.lookup = lookup
            self.camera = camera
            self.sessionGeneration = sessionGeneration
            self.onlyCaptures = onlyCaptures
        }

        public var isBusy: Bool {
            switch lookup {
            case .lookingUp, .opening: true
            default: false
            }
        }

        public var isScanning: Bool {
            switch camera {
            case .preparing, .active: true
            default: false
            }
        }

        var activeWorkID: UUID? {
            switch camera {
            case let .preparing(id), let .active(id): return id
            default: break
            }
            switch lookup {
            case let .lookingUp(id, _), let .opening(id): return id
            default: return nil
            }
        }

        mutating func consumeHit(requestID: UUID) -> Bool {
            guard lookup == .opening(requestID: requestID) else { return false }
            lookup = .idle
            return true
        }
    }

    public enum Lookup: Equatable, Sendable {
        case idle
        case invalid(BarcodeValidationError)
        case lookingUp(requestID: UUID, barcode: String)
        // The hosting tab consumes this in the response's reducer turn.
        case opening(requestID: UUID)
        case notFound(barcode: String)
        case failed(barcode: String, error: BarcodeServiceError)
    }

    public enum Camera: Equatable, Sendable {
        case idle
        case preparing(sessionID: UUID)
        case active(sessionID: UUID)
        case failed(CameraProblem)
    }

    public enum CameraProblem: Equatable, Sendable {
        case unsupported, unavailable, denied, restricted
        case scanner(BarcodeCameraFailure)
    }

    public enum Action: Equatable, Sendable {
        case barcodeChanged(String)
        case lookupSubmitted
        case lookupResponse(requestID: UUID, barcode: String, Result<BarcodeLookup, BarcodeServiceError>)
        case scanTapped
        case cameraPrepared(BarcodeCameraAvailability, sessionID: UUID)
        case detected(String, sessionID: UUID)
        case cameraFailed(BarcodeCameraFailure, sessionID: UUID)
        case cancelScan
        case disappeared
        case backgrounded
        case contextChanged
        case enterManually
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case captured(String)
        case sessionExpired(reason: SessionUnavailableReason, generation: UInt64)
    }

    private enum CancelID: Hashable {
        case prepareCamera(UUID)
        case lookup(UUID)
    }

    @Dependency(\.barcodeClient) private var barcodeClient
    @Dependency(\.barcodeCameraClient) private var barcodeCameraClient
    @Dependency(\.uuid) private var uuid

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
            return clearLookup(&state)

        case .lookupSubmitted:
            guard !state.isBusy, !state.barcodeInput.isEmpty else { return .none }
            let stop = stopCamera(&state)
            return .merge(stop, submitLookup(&state))

        case .scanTapped:
            guard !state.isScanning else { return .none }
            let cancel = clearLookup(&state)
            let id = uuid()
            state.camera = .preparing(sessionID: id)
            return .merge(cancel, .run { [barcodeCameraClient] send in
                guard !Task.isCancelled else { return }
                let availability = await barcodeCameraClient.prepare()
                guard !Task.isCancelled else { return }
                await send(.cameraPrepared(availability, sessionID: id))
            }
            .cancellable(id: CancelID.prepareCamera(id)))

        case let .cameraPrepared(availability, id):
            guard state.camera == .preparing(sessionID: id) else { return .none }
            state.camera = switch availability {
            case .ready: .active(sessionID: id)
            case .unsupported: .failed(.unsupported)
            case .unavailable: .failed(.unavailable)
            case .denied: .failed(.denied)
            case .restricted: .failed(.restricted)
            }
            return .none

        case let .detected(raw, id):
            guard state.camera == .active(sessionID: id) else { return .none }
            state.camera = .idle
            switch BarcodeValidation.validated(raw) {
            case let .success(code):
                state.barcodeInput = code
                return submitLookup(&state)
            case let .failure(error):
                state.lookup = .invalid(error)
                return .none
            }

        case let .cameraFailed(failure, id):
            guard state.camera == .active(sessionID: id) else { return .none }
            state.camera = .failed(.scanner(failure))
            return .none

        case .cancelScan:
            let effect = stopCamera(&state)
            state.camera = .idle
            return effect

        case .disappeared, .backgrounded, .contextChanged:
            return stopWork(&state)

        case let .lookupResponse(id, barcode, result):
            guard state.lookup == .lookingUp(requestID: id, barcode: barcode) else { return .none }
            switch result {
            case .success:
                state.lookup = .opening(requestID: id)
            case .failure(.cancelled):
                state.lookup = .idle
            case .failure(.unauthorized):
                state.lookup = .failed(barcode: barcode, error: .unauthorized)
                return .send(.delegate(.sessionExpired(reason: .expired, generation: state.sessionGeneration)))
            case .failure(.notFound):
                state.lookup = .notFound(barcode: barcode)
            case let .failure(error):
                state.lookup = .failed(barcode: barcode, error: error)
            }
            return .none

        case .enterManually, .delegate:
            return .none
        }
    }

    func stopWork(_ state: inout State, clearSettled: Bool = false) -> Effect<Action> {
        let camera = stopCamera(&state)
        let lookup = clearSettled || state.isBusy ? clearLookup(&state) : .none
        return .merge(camera, lookup)
    }

    private func stopCamera(_ state: inout State) -> Effect<Action> {
        let previous = state.camera
        if state.isScanning {
            state.camera = .idle
        }
        guard case let .preparing(id) = previous else { return .none }
        return .cancel(id: CancelID.prepareCamera(id))
    }

    private func clearLookup(_ state: inout State) -> Effect<Action> {
        let previous = state.lookup
        state.lookup = .idle
        guard case let .lookingUp(id, _) = previous else { return .none }
        return .cancel(id: CancelID.lookup(id))
    }

    private func submitLookup(_ state: inout State) -> Effect<Action> {
        switch BarcodeValidation.validated(state.barcodeInput) {
        case let .failure(error):
            state.lookup = .invalid(error)
            return .none

        case let .success(barcode) where state.onlyCaptures:
            return .send(.delegate(.captured(barcode)))

        case let .success(barcode):
            let requestID = uuid()
            state.lookup = .lookingUp(requestID: requestID, barcode: barcode)
            return .run { [barcodeClient] send in
                let result: Result<BarcodeLookup, BarcodeServiceError>
                do {
                    result = try await .success(barcodeClient.lookup(barcode))
                } catch let error as BarcodeServiceError {
                    result = .failure(error)
                } catch is CancellationError {
                    result = .failure(.cancelled)
                } catch {
                    result = .failure(.server(error.localizedDescription))
                }
                guard !Task.isCancelled else { return }
                await send(.lookupResponse(requestID: requestID, barcode: barcode, result))
            }
            .cancellable(id: CancelID.lookup(requestID))
        }
    }
}
