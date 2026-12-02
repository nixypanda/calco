@testable import CalCo
import ComposableArchitecture
import XCTest

@MainActor
final class BarcodeScanTests: XCTestCase {
    private let code = "0123456789012"

    func testConfirmedDetectionFillsExactCodeAndLooksUpOnce() async throws {
        let code = code
        let hit = try barcodeLookupFixture()
        let calls = LockIsolated<[String]>([])
        let store = TestStore(initialState: BarcodeScan.State(sessionGeneration: 7)) {
            BarcodeScan()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.barcodeCameraClient = BarcodeCameraClient { .ready }
            $0.barcodeClient = BarcodeClient { code in
                calls.withValue { $0.append(code) }
                return hit
            }
        }
        await store.send(.scanTapped) {
            $0 = .init(camera: .preparing(sessionID: UUID(0)), sessionGeneration: 7)
        }
        await store.receive(\.cameraPrepared) {
            $0 = .init(camera: .active(sessionID: UUID(0)), sessionGeneration: 7)
        }
        await store.send(.detected(code, sessionID: UUID(4)))
        await store.send(.detected(code, sessionID: UUID(0))) {
            $0 = .init(barcodeInput: code, lookup: .lookingUp(requestID: UUID(1), barcode: code), sessionGeneration: 7)
        }
        await store.receive(\.lookupResponse) {
            $0 = .init(barcodeInput: code, lookup: .opening(requestID: UUID(1)), sessionGeneration: 7)
        }
        await store.send(.detected(code, sessionID: UUID(0)))
        await store.send(.lookupSubmitted)
        XCTAssertEqual(calls.value, [code])
    }

    func testLeavingBarcodeScopeCancelsLookupAndScanner() async throws {
        let code = code
        let hit = try barcodeLookupFixture()
        let clock = TestClock()
        let store = TestStore(initialState: BarcodeScan.State(barcodeInput: code, sessionGeneration: 7)) {
            BarcodeScan()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.barcodeCameraClient = BarcodeCameraClient {
                try? await clock.sleep(for: .seconds(50))
                return .ready
            }
            $0.barcodeClient = BarcodeClient { _ in
                try await clock.sleep(for: .seconds(50))
                return hit
            }
        }
        await store.send(.scanTapped) {
            $0 = .init(barcodeInput: code, camera: .preparing(sessionID: UUID(0)), sessionGeneration: 7)
        }
        await store.send(.scopeLeft) { $0 = .init(barcodeInput: code, sessionGeneration: 7) }
        await store.send(.cameraPrepared(.ready, sessionID: UUID(0)))
        await store.send(.detected(code, sessionID: UUID(0)))
        await store.send(.lookupSubmitted) {
            $0 = .init(barcodeInput: code, lookup: .lookingUp(requestID: UUID(1), barcode: code), sessionGeneration: 7)
        }
        await store.send(.scopeLeft) { $0 = .init(barcodeInput: code, sessionGeneration: 7) }
        await store.send(.lookupResponse(requestID: UUID(1), barcode: code, .success(hit)))
        await store.finish()
    }

    func testScanStopsOnCancelDisappearanceAndBackgroundWithoutLookingUp() async {
        for action: BarcodeScan.Action in [.cancelScan, .disappeared, .backgrounded, .contextChanged] {
            let store = TestStore(initialState: BarcodeScan.State(barcodeInput: code, sessionGeneration: 7)) {
                BarcodeScan()
            } withDependencies: {
                $0.uuid = .incrementing
                $0.barcodeCameraClient = BarcodeCameraClient { .ready }
            }
            let code = code
            await store.send(.scanTapped) {
                $0 = .init(barcodeInput: code, camera: .preparing(sessionID: UUID(0)), sessionGeneration: 7)
            }
            await store.receive(\.cameraPrepared) {
                $0 = .init(barcodeInput: code, camera: .active(sessionID: UUID(0)), sessionGeneration: 7)
            }
            await store.send(action) { $0 = .init(barcodeInput: code, sessionGeneration: 7) }
            await store.send(.detected(code, sessionID: UUID(0)))
            await store.send(.cameraFailed(.couldNotStart, sessionID: UUID(0)))
        }
    }

    func testDeniedCameraStillAllowsTypedLookupAndExplicitRetry() async {
        let code = code
        let calls = LockIsolated(0)
        let store = TestStore(initialState: BarcodeScan.State(barcodeInput: code, sessionGeneration: 7)) {
            BarcodeScan()
        } withDependencies: {
            $0.uuid = .incrementing
            $0.barcodeCameraClient = BarcodeCameraClient { .denied }
            $0.barcodeClient = BarcodeClient { barcode in
                XCTAssertEqual(barcode, code)
                let count = calls.withValue { value in value += 1; return value }
                throw count == 1 ? BarcodeServiceError.networkUnavailable : .unauthorized
            }
        }
        await store.send(.scanTapped) {
            $0 = .init(barcodeInput: code, camera: .preparing(sessionID: UUID(0)), sessionGeneration: 7)
        }
        await store.receive(\.cameraPrepared) {
            $0 = .init(barcodeInput: code, camera: .failed(.denied), sessionGeneration: 7)
        }
        for (id, error) in [(UUID(1), BarcodeServiceError.networkUnavailable), (UUID(2), .unauthorized)] {
            await store.send(.lookupSubmitted) {
                $0 = .init(
                    barcodeInput: code,
                    lookup: .lookingUp(requestID: id, barcode: code), camera: .failed(.denied), sessionGeneration: 7,
                )
            }
            await store.receive(\.lookupResponse) {
                $0 = .init(
                    barcodeInput: code,
                    lookup: .failed(barcode: code, error: error),
                    camera: .failed(.denied),
                    sessionGeneration: 7,
                )
            }
        }
        await store.receive(\.delegate, .sessionExpired(reason: .expired, generation: 7))
        XCTAssertEqual(calls.value, 2)
    }

    func testMalformedDetectionDoesNotSanitizeIntoALookup() async {
        let store = TestStore(initialState: BarcodeScan.State(
            barcodeInput: code, camera: .active(sessionID: UUID(0)), sessionGeneration: 7,
        )) {
            BarcodeScan()
        }
        let code = code
        await store.send(.detected("012x345", sessionID: UUID(0))) {
            $0 = .init(barcodeInput: code, lookup: .invalid(.invalidCharacters), sessionGeneration: 7)
        }
        await store.send(.barcodeChanged("a٠012")) {
            $0 = .init(barcodeInput: "012", sessionGeneration: 7)
        }
        await store.send(.lookupSubmitted) {
            $0 = .init(barcodeInput: "012", lookup: .invalid(.invalidLength), sessionGeneration: 7)
        }
    }
}

func barcodeLookupFixture() throws -> BarcodeLookup {
    try JSONDecoder().decode(BarcodeLookup.self, from: Data("""
    {
      "id": "qa-apple", "name": "Native QA Apple", "source": "open_food_facts", "visibility": "public",
      "barcode": "0123456789012", "categories": [], "nutrition_summary": { "per_100g": {} },
      "nutrients": [], "servings": [], "allowed_units": [],
      "lookup": { "origin": "open_food_facts", "note": "Imported from Open Food Facts" }
    }
    """.utf8))
}
