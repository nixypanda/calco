@testable import CalCo
import ComposableArchitecture
import XCTest

private final class OfflineURLProtocol: URLProtocol {
    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }

    override func stopLoading() {}
}

/// Runs real adapters against a refused connection: what each page is told
/// decides whether it can say "Can't reach your server".
final class UnreachableServerTests: XCTestCase {
    private let offlineMessage = String(localized: "diary.error.network")

    private func makeClient() -> CalCoAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineURLProtocol.self]
        return CalCoAPIClient(
            baseURL: URL(string: "http://127.0.0.1:3002")!,
            session: URLSession(configuration: configuration),
        )
    }

    private func failure(_ operation: () async throws -> Any) async -> Error? {
        do {
            _ = try await operation()
            return nil
        } catch {
            return error
        }
    }

    func testLibraryReadsAreUnreachableButWritesStayUncertain() async throws {
        let adapter = CalCoLibraryServiceAdapter(client: makeClient())
        let reads = await [
            failure { try await adapter.listCustomFoods() },
            failure { try await adapter.customFood(id: "food-1") },
            failure { try await adapter.nutrientDefinitions() },
            failure { try await adapter.units() },
        ]
        for read in reads {
            let error: Error = try XCTUnwrap(read)
            let mapped = LibraryFailure.map(error)
            XCTAssertEqual(mapped, .unreachable)
            XCTAssertEqual(mapped.message, offlineMessage)
            XCTAssertEqual(RingoFailurePose.from(mapped), .unreachable)
        }

        let delete = await failure { try await adapter.deleteCustomFood(id: "food-1") }
        let deleteError: Error = try XCTUnwrap(delete)
        XCTAssertEqual(
            LibraryFailure.map(deleteError),
            .uncertain(String(localized: "library.error.uncertain")),
        )
    }

    func testSearchFailureReadsAsOfflineNotAsARawError() {
        let mapped = CalCoStoreMapping.foodSearchError(from: CalCoAPIError.network("raw transport text"))
        XCTAssertEqual(foodSearchErrorMessage(mapped), offlineMessage)
        XCTAssertEqual(RingoFailurePose.from(mapped), .unreachable)
        XCTAssertFalse(isCancelledFoodSearchError(mapped))
    }

    func testCancelledSearchIsStillRecognisedAfterMapping() {
        XCTAssertTrue(isCancelledFoodSearchError(CalCoStoreMapping.foodSearchError(from: CalCoAPIError.cancelled)))
    }

    func testFoodDetailReadIsUnreachable() {
        let mapped = CalCoStoreMapping.foodDetailError(from: CalCoAPIError.timeout)
        XCTAssertEqual(mapped, .unreachable)
        XCTAssertEqual(foodDetailErrorMessage(mapped), offlineMessage)
    }

    func testSettingsLoadIsUnreachableButSaveStaysAmbiguous() {
        XCTAssertEqual(DiarySettings.mapLoadFailure(DiarySettingsServiceError.networkUnavailable), .unreachable)
        XCTAssertEqual(
            DiarySettings.mapFailure(DiarySettingsServiceError.networkUnavailable),
            .ambiguous(offlineMessage),
        )
    }

    @MainActor
    func testOfflineDeleteIsNeverReportedAsDeleted() async {
        var state = CustomFoodShow.State(foodID: "food-1", accountID: "account", generation: 1)
        state.phase = .loaded(LibraryTestFixtures.food(id: "food-1"))
        state.deletePhase = .confirming
        let store = TestStore(initialState: state) { CustomFoodShow() } withDependencies: {
            $0.uuid = .incrementing
            $0.libraryClient = .init(
                list: { _ in throw CustomFoodServiceError.unreachable },
                customFood: { _, _ in throw CustomFoodServiceError.unreachable },
                delete: { _, _ in throw CustomFoodServiceError.uncertain("unknown") },
            )
        }
        store.exhaustivity = .off

        await store.send(.confirmDelete)
        await store.receive(\.uncertainDeleteResolved)
        XCTAssertEqual(store.state.deletePhase, .failed(String(localized: "library.detail.deleteUncertain")))
        await store.finish()
    }
}
