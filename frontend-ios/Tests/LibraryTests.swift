@testable import CalCo
import ComposableArchitecture
import XCTest

private actor LibraryDeleteGate {
    private var didEnter = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func markEntered() {
        didEnter = true
        let pending = enteredWaiters
        enteredWaiters = []
        for waiter in pending {
            waiter.resume()
        }
    }

    func entered() async {
        if didEnter {
            return
        }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func wait() async {
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume()
        }
    }
}

@MainActor
final class LibraryTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 24)
    private let generation: UInt64 = 42
    private let accountID = "account-a"
    private let presentationID = UUID(100)

    private var context: LibraryLogContext {
        LibraryLogContext(date: date, mealSlot: .lunch)
    }

    private func makeStore(
        client: Library.Client,
    ) -> TestStore<Library.State, Library.Action> {
        TestStore(
            initialState: Library.State(
                accountID: accountID,
                generation: generation,
                logContext: context,
                today: date,
                presentationID: presentationID,
            ),
        ) {
            Library()
        } withDependencies: {
            $0.libraryClient = client
            $0.uuid = .incrementing
        }
    }

    private func load(
        _ store: TestStore<Library.State, Library.Action>,
        requestID: UUID = UUID(0),
    ) async {
        await store.send(.load) {
            $0.phase = .loading
            $0.loadRequestID = requestID
            $0.refreshError = nil
        }
    }

    private func receiveLoad(
        _ store: TestStore<Library.State, Library.Action>,
        requestID: UUID,
        foods: [CustomFood],
        sortedFoods: [CustomFood],
    ) async {
        await store.receive(.loadCompleted(
            requestID: requestID,
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .success(foods),
        )) {
            $0.foods = sortedFoods
            $0.phase = .loaded
            $0.loadRequestID = requestID
        }
    }

    private func openAndLoadDetail(
        _ store: TestStore<Library.State, Library.Action>,
        food: CustomFood,
        detailPresentationID: UUID = UUID(0),
        loadRequestID: UUID = UUID(1),
    ) async throws {
        let detailContext = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: detailPresentationID,
        )
        await store.send(.openDetail(id: food.id)) {
            $0.detail = CustomFoodShow.State(
                foodID: food.id,
                accountID: self.accountID,
                generation: self.generation,
                presentationID: detailPresentationID,
            )
        }
        await store.send(.detail(.load)) {
            $0.detail?.phase = .loading
            $0.detail?.loadRequestID = loadRequestID
        }
        await store.receive(.detail(.loadCompleted(
            requestID: loadRequestID,
            context: detailContext,
            result: .success(food),
        ))) {
            $0.detail?.loadRequestID = nil
            $0.detail?.phase = .loaded(food)
        }
    }

    func testLoadSortsFiltersAndIgnoresStaleCompletion() async {
        let foods = [
            LibraryTestFixtures.food(id: "z", name: "Zucchini"),
            LibraryTestFixtures.food(id: "a", name: "Almonds"),
        ]
        let sortedFoods = [foods[1], foods[0]]
        let client = Library.Client(
            list: { _ in foods },
            customFood: { _, id in foods.first { $0.id == id } ?? foods[0] },
            delete: { _, _ in },
        )
        let store = makeStore(client: client)

        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: foods, sortedFoods: sortedFoods)
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "z"])

        await store.send(.searchChanged("alm")) {
            $0.searchText = "alm"
        }
        XCTAssertEqual(store.state.filteredFoods.map(\.id), ["a"])

        await store.send(.refresh) {
            $0.loadRequestID = UUID(1)
            $0.refreshError = nil
        }.finish()
        await store.receive(.loadCompleted(
            requestID: UUID(1),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .success(foods),
        ))
        await store.send(.loadCompleted(
            requestID: UUID(0),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .success([]),
        ))
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "z"])
        XCTAssertEqual(store.state.loadRequestID, UUID(1))
    }

    private func openEditor(
        _ store: TestStore<Library.State, Library.Action>, food: CustomFood, base: Int = 0,
    ) async throws {
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(base), loadRequestID: UUID(base + 1),
        )
        await store.send(.detail(.delegate(.edit(id: food.id, generation: generation)))) {
            $0.editor = FoodEditor.State(
                mode: .edit(id: food.id), accountID: self.accountID, generation: self.generation,
                presentationID: UUID(base + 2),
            )
        }
        XCTAssertNotEqual(store.state.editor?.presentationID, store.state.detail?.presentationID)
        await store.send(.editor(.load)) { $0.editor?.loadRequestID = UUID(base + 3) }
        await store.receive(.editor(.loadCompleted(
            requestID: UUID(base + 3), context: store.state.editor!.requestContext,
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: food)),
        ))) {
            $0.editor?.loadRequestID = nil
            $0.editor?.loadPhase = .loaded
            $0.editor?.name = food.name
            $0.editor?.brand = food.brand ?? ""
            $0.editor?.categoriesText = food.categories.joined(separator: ", ")
            $0.editor?.defaultQuantity = food.defaultQuantity ?? ""
            $0.editor?.defaultUnit = food.defaultUnit ?? ""
            $0.editor?.nutrientEditor = .init(
                definitions: LibraryTestFixtures.definitions, initial: food.nutrientsPer100g,
            )
        }
    }

    func testDetailEditPushesEditorAndSaveRefreshesFoodsRoot() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let renamed = LibraryTestFixtures.food(id: "food-1", name: "Renamed")
        let updates = LockIsolated<[CustomFoodWriteRequest]>([])
        let refreshes = LockIsolated(0)
        let store = makeStore(client: .init(
            list: { _ in
                let call = refreshes.withValue { $0 += 1; return $0 }
                return call == 1 ? [food] : [renamed]
            },
            customFood: { _, _ in food }, delete: { _, _ in XCTFail("No delete") },
        ))
        let account = accountID
        let generation = generation
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { context, id, request in
                XCTAssertEqual(context.accountID, account)
                XCTAssertEqual(context.generation, generation)
                XCTAssertEqual(context.presentationID, UUID(3))
                XCTAssertEqual(id, food.id)
                updates.withValue { $0.append(request) }
                return id
            },
        )
        await load(store)
        await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
        let beforeSaveReads = refreshes.value
        try await openEditor(store, food: food, base: 1)
        XCTAssertEqual(store.state.logContext, context)
        await store.send(.editor(.nameChanged("Renamed"))) {
            $0.editor?.name = "Renamed"
            $0.editor?.isDirty = true
        }
        await store.send(.editor(.submit)) {
            $0.editor?.isSaving = true
            $0.editor?.hasAttemptedSubmit = true
            $0.editor?.saveRequestID = UUID(5)
        }
        try await store.receive(.editor(.saveCompleted(
            requestID: UUID(5), context: XCTUnwrap(store.state.editor?.requestContext),
            generation: generation, result: .success(food.id),
        ))) {
            $0.editor?.isSaving = false
            $0.editor?.saveRequestID = nil
            $0.editor?.savedFoodID = food.id
            $0.editor?.isDirty = false
        }
        await store.receive(.editor(.delegate(.saved(
            id: food.id, generation: generation, presentationID: UUID(3),
        )))) { $0.editor = nil }
        await store.receive(.foodSaved(id: food.id)) { $0.detail = nil }
        await store.receive(.refresh) { $0.loadRequestID = UUID(6) }
        await receiveLoad(store, requestID: UUID(6), foods: [renamed], sortedFoods: [renamed])
        XCTAssertEqual(updates.value.map(\.name), ["Renamed"])
        XCTAssertEqual(refreshes.value, beforeSaveReads + 1)
    }

    func testEditorDiscardReturnsToDetailWithoutRefreshingOrWriting() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let store = makeStore(client: .init(
            list: { _ in XCTFail("Discard must not refresh"); return [] },
            customFood: { _, _ in food }, delete: { _, _ in XCTFail("No delete") },
        ))
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { _, _, _ in XCTFail("No update"); return "wrong" },
        )
        try await openEditor(store, food: food)
        let detail = store.state.detail
        await store.send(.editor(.nameChanged("Discard"))) {
            $0.editor?.name = "Discard"
            $0.editor?.isDirty = true
        }
        await store.send(.editorDismissed)
        await store.send(.detailDismissed)
        await store.send(.editor(.discardTapped))
        await store.receive(.editor(.delegate(.discarded))) { $0.editor = nil }
        XCTAssertEqual(store.state.detail, detail)
    }

    func testEditorSavedIdentityAndSessionExpiryAreGuarded() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let store = makeStore(client: .init(
            list: { _ in [food] }, customFood: { _, _ in food }, delete: { _, _ in },
        ))
        let (gate, release) = AsyncStream<Void>.makeStream()
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { _, id, _ in for await _ in gate {
                break
            }; return id },
        )
        try await openEditor(store, food: food)
        await store.send(.editor(.delegate(.sessionExpired(generation: generation + 1))))
        await store.send(.editor(.delegate(.sessionExpired(generation: generation))))
        await store.receive(.delegate(.sessionExpired(generation: generation)))
        await store.send(.editor(.submit)) {
            $0.editor?.isSaving = true
            $0.editor?.hasAttemptedSubmit = true
            $0.editor?.saveRequestID = UUID(4)
        }
        // Queued delegates from an earlier presentation/generation cannot close
        // this still-live child.
        await store.send(.editor(.delegate(.saved(
            id: food.id, generation: generation + 1, presentationID: UUID(2),
        ))))
        await store.send(.editor(.delegate(.saved(
            id: food.id, generation: generation, presentationID: UUID(900),
        ))))
        release.finish()
        try await store.receive(.editor(.saveCompleted(
            requestID: UUID(4), context: XCTUnwrap(store.state.editor?.requestContext),
            generation: generation, result: .success(food.id),
        ))) {
            $0.editor?.isSaving = false
            $0.editor?.saveRequestID = nil
            $0.editor?.savedFoodID = food.id
        }
        await store.receive(.editor(.delegate(.saved(
            id: food.id, generation: generation, presentationID: UUID(2),
        )))) { $0.editor = nil }
        await store.receive(.foodSaved(id: food.id)) { $0.detail = nil }
        await store.receive(.refresh) { $0.loadRequestID = UUID(5) }
        await receiveLoad(store, requestID: UUID(5), foods: [food], sortedFoods: [food])
    }

    func testRefreshFailureKeepsExistingRowsAndShowsRefreshError() async {
        let first = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let attempts = LockIsolated(0)
        let client = Library.Client(
            list: { _ in
                let attempt = attempts.withValue { $0 += 1; return $0 }
                if attempt == 1 {
                    return [first]
                }
                throw CustomFoodServiceError.failed("offline")
            },
            customFood: { _, _ in first },
            delete: { _, _ in },
        )
        let store = makeStore(client: client)

        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: [first], sortedFoods: [first])
        await store.send(.refresh) {
            $0.loadRequestID = UUID(1)
            $0.refreshError = nil
        }
        await store.receive(.loadCompleted(
            requestID: UUID(1),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .failure(.failed("offline")),
        )) {
            $0.foods = [first]
            $0.phase = .loaded
            $0.refreshError = "offline"
            $0.loadRequestID = UUID(1)
        }
        XCTAssertEqual(store.state.foods.map(\.id), ["a"])
        XCTAssertEqual(store.state.refreshError, "offline")
    }

    func testUnauthorizedListLoadExpiresSession() async {
        let client = Library.Client(
            list: { _ in throw CustomFoodServiceError.unauthorized },
            customFood: { _, _ in throw CustomFoodServiceError.notFound("x") },
            delete: { _, _ in },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await store.receive(.loadCompleted(
            requestID: UUID(0),
            context: RequestContext(
                accountID: accountID,
                generation: generation,
                presentationID: presentationID,
            ),
            result: .failure(.unauthorized),
        ))
        await store.receive(.delegate(.sessionExpired(generation: generation)))
        XCTAssertEqual(store.state.phase, .loading)
        XCTAssertEqual(store.state.loadRequestID, UUID(0))
    }

    func testListDeleteCancelThenConfirmRemovesOnce() async {
        let almond = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let rice = LibraryTestFixtures.food(id: "b", name: "Rice")
        let requestContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )

        for notFound in [false, true] {
            let deleteCalls = LockIsolated(0)
            let client = Library.Client(
                list: { _ in [almond, rice] },
                customFood: { _, id in id == almond.id ? almond : rice },
                delete: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    if notFound {
                        throw CustomFoodServiceError.notFound("gone")
                    }
                },
            )
            let store = makeStore(client: client)

            await load(store, requestID: UUID(0))
            await receiveLoad(
                store, requestID: UUID(0),
                foods: [almond, rice], sortedFoods: [almond, rice],
            )
            await store.send(.searchChanged("alm")) {
                $0.searchText = "alm"
            }
            await store.send(.deleteRequested(id: "a")) {
                $0.deleteError = nil
                $0.listDelete = .confirming(id: "a")
            }
            await store.send(.cancelListDelete) {
                $0.listDelete = nil
            }
            XCTAssertEqual(deleteCalls.value, 0)
            XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
            XCTAssertEqual(store.state.filteredFoods.map(\.id), ["a"])

            await store.send(.deleteRequested(id: "a")) {
                $0.deleteError = nil
                $0.listDelete = .confirming(id: "a")
            }
            await store.send(.confirmListDelete) {
                $0.loadRequestID = nil
                $0.listDelete = .deleting(id: "a", requestID: UUID(1))
            }

            let result: Result<LibraryDeleteSucceeded, LibraryFailure> = notFound
                ? .failure(.notFound("gone"))
                : .success(LibraryDeleteSucceeded())
            await store.receive(.listDeleteCompleted(
                requestID: UUID(1), context: requestContext, result: result,
            )) {
                $0.listDelete = .delivering(id: "a")
            }
            XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"],
                           "The row must remain until the delivery delegate is processed.")
            await store.receive(.delegate(.deleted(id: "a", generation: generation))) {
                $0.listDelete = nil
                $0.foods = [rice]
            }
            await store.send(.confirmListDelete)
            XCTAssertEqual(deleteCalls.value, 1)
            XCTAssertEqual(store.state.filteredFoods.map(\.id), [],
                           "The search query must survive the list deletion.")
            XCTAssertEqual(store.state.foods.map(\.id), ["b"])

            await store.send(.listDeleteCompleted(
                requestID: UUID(1), context: requestContext, result: result,
            ))
            XCTAssertEqual(store.state.foods.map(\.id), ["b"])
            XCTAssertNil(store.state.listDelete)
        }
    }

    func testListDeleteRejectsStaleCompletionsAndConcurrentRequests() async {
        let almond = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let rice = LibraryTestFixtures.food(id: "b", name: "Rice")
        let requestContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )
        let gate = LibraryDeleteGate()
        let deleteCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in [almond, rice] },
            customFood: { _, id in id == almond.id ? almond : rice },
            delete: { _, _ in
                deleteCalls.withValue { $0 += 1 }
                await gate.markEntered()
                await gate.wait()
            },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await receiveLoad(
            store, requestID: UUID(0),
            foods: [almond, rice], sortedFoods: [almond, rice],
        )

        await store.send(.deleteRequested(id: "a")) {
            $0.deleteError = nil
            $0.listDelete = .confirming(id: "a")
        }
        await store.send(.deleteRequested(id: "b"))
        await store.send(.load)
        await store.send(.refresh)
        await store.send(.openDetail(id: "b"))
        await store.send(.openCustomFoodEditor)
        await store.send(.openCreation(entry: .editor))
        XCTAssertNil(store.state.detail)
        XCTAssertEqual(store.state.listDelete, .confirming(id: "a"))

        await store.send(.confirmListDelete) {
            $0.loadRequestID = nil
            $0.listDelete = .deleting(id: "a", requestID: UUID(1))
        }
        await gate.entered()
        await store.send(.confirmListDelete)
        await store.send(.deleteRequested(id: "b"))
        await store.send(.load)
        await store.send(.refresh)
        await store.send(.openDetail(id: "b"))
        await store.send(.openCustomFoodEditor)
        await store.send(.openCreation(entry: .editor))
        XCTAssertNil(store.state.detail)

        await store.send(.loadCompleted(
            requestID: UUID(0), context: requestContext,
            result: .success([rice]),
        ))
        await store.send(.listDeleteCompleted(
            requestID: UUID(0), context: requestContext,
            result: .success(LibraryDeleteSucceeded()),
        ))
        await store.send(.listDeleteCompleted(
            requestID: UUID(0), context: requestContext,
            result: .failure(.unauthorized),
        ))
        let staleContexts = [
            RequestContext(accountID: "other", generation: generation, presentationID: presentationID),
            RequestContext(accountID: accountID, generation: generation + 1, presentationID: presentationID),
            RequestContext(accountID: accountID, generation: generation, presentationID: UUID(9)),
        ]
        for context in staleContexts {
            await store.send(.listDeleteCompleted(
                requestID: UUID(1), context: context,
                result: .success(LibraryDeleteSucceeded()),
            ))
            await store.send(.listDeleteCompleted(
                requestID: UUID(1), context: context,
                result: .failure(.unauthorized),
            ))
        }
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
        XCTAssertEqual(store.state.listDelete, .deleting(id: "a", requestID: UUID(1)))

        await gate.release()
        await store.receive(.listDeleteCompleted(
            requestID: UUID(1), context: requestContext,
            result: .success(LibraryDeleteSucceeded()),
        )) {
            $0.listDelete = .delivering(id: "a")
        }
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
        await store.receive(.delegate(.deleted(id: "a", generation: generation))) {
            $0.listDelete = nil
            $0.foods = [rice]
        }
        XCTAssertEqual(deleteCalls.value, 1)
        XCTAssertNil(store.state.listDelete)
    }

    func testListDeleteUnauthorizedAndFailureNeverRemoveRows() async {
        let food = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let requestContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )
        let rateLimitedMessage = LibraryFailure.rateLimited(1).message
        let failures: [(CustomFoodServiceError, LibraryFailure, String?)] = [
            (.unauthorized, .unauthorized, nil),
            (.failed("offline"), .failed("offline"), "offline"),
            (.conflict("stale"), .conflict("stale"), "stale"),
            (.rateLimited(retryAfterSeconds: 1), .rateLimited(1), rateLimitedMessage),
        ]

        for (index, entry) in failures.enumerated() {
            let (error, failure, expectedError) = entry
            let deleteCalls = LockIsolated(0)
            let client = Library.Client(
                list: { _ in [food] },
                customFood: { _, _ in food },
                delete: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    throw error
                },
            )
            let store = makeStore(client: client)
            await load(store, requestID: UUID(0))
            await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
            await store.send(.deleteRequested(id: "a")) {
                $0.deleteError = nil
                $0.listDelete = .confirming(id: "a")
            }
            await store.send(.confirmListDelete) {
                $0.loadRequestID = nil
                $0.listDelete = .deleting(id: "a", requestID: UUID(1))
            }
            await store.receive(.listDeleteCompleted(
                requestID: UUID(1), context: requestContext,
                result: .failure(failure),
            )) {
                $0.listDelete = nil
                if let expectedError {
                    $0.deleteError = expectedError
                }
            }
            XCTAssertEqual(store.state.foods.map(\.id), ["a"])
            XCTAssertEqual(deleteCalls.value, 1)

            if case .unauthorized = failure {
                XCTAssertNil(store.state.deleteError)
                await store.receive(.delegate(.sessionExpired(generation: generation)))
            } else {
                XCTAssertEqual(store.state.deleteError, expectedError)
                await store.send(.refresh) {
                    $0.loadRequestID = UUID(2)
                    $0.refreshError = nil
                }
                await store.receive(.loadCompleted(
                    requestID: UUID(2), context: requestContext,
                    result: .success([food]),
                ))
                XCTAssertEqual(store.state.deleteError, expectedError,
                               "A successful refresh must not clear the delete error.")
                if index % 2 == 1 {
                    await store.send(.clearListDeleteError) {
                        $0.deleteError = nil
                    }
                } else {
                    await store.send(.deleteRequested(id: "a")) {
                        $0.deleteError = nil
                        $0.listDelete = .confirming(id: "a")
                    }
                    await store.send(.cancelListDelete) {
                        $0.listDelete = nil
                    }
                }
            }
            XCTAssertEqual(deleteCalls.value, 1, "A failure must not retry the DELETE.")
        }
    }

    func testListDeleteUncertainRefreshesWithoutRepeatingDelete() async {
        let food = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let requestContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )
        let uncertainMessage = String(localized: "library.delete.uncertain")

        for authoritativeContainsFood in [true, false] {
            let refreshGate = LibraryDeleteGate()
            let listCalls = LockIsolated(0)
            let deleteCalls = LockIsolated(0)
            let client = Library.Client(
                list: { _ in
                    let call = listCalls.withValue { $0 += 1; return $0 }
                    if call == 1 {
                        return [food]
                    }
                    if call == 2 {
                        await refreshGate.markEntered()
                        await refreshGate.wait()
                    }
                    return authoritativeContainsFood ? [food] : []
                },
                customFood: { _, _ in food },
                delete: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    throw CustomFoodServiceError.uncertain("unknown")
                },
            )
            let store = makeStore(client: client)
            await load(store, requestID: UUID(0))
            await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
            await store.send(.deleteRequested(id: "a")) {
                $0.deleteError = nil
                $0.listDelete = .confirming(id: "a")
            }
            await store.send(.confirmListDelete) {
                $0.loadRequestID = nil
                $0.listDelete = .deleting(id: "a", requestID: UUID(1))
            }
            await store.receive(.listDeleteCompleted(
                requestID: UUID(1), context: requestContext,
                result: .failure(.uncertain("unknown")),
            )) {
                $0.listDelete = nil
                $0.deleteError = uncertainMessage
            }
            await store.receive(.refresh) {
                $0.loadRequestID = UUID(2)
                $0.refreshError = nil
            }
            await refreshGate.entered()
            XCTAssertEqual(store.state.deleteError, uncertainMessage)
            XCTAssertEqual(store.state.foods, [food])
            XCTAssertEqual(deleteCalls.value, 1)
            await refreshGate.release()
            if authoritativeContainsFood {
                await store.receive(.loadCompleted(
                    requestID: UUID(2), context: requestContext,
                    result: .success([food]),
                ))
            } else {
                await store.receive(.loadCompleted(
                    requestID: UUID(2), context: requestContext,
                    result: .success([]),
                )) {
                    $0.foods = []
                }
            }
            XCTAssertEqual(store.state.deleteError, uncertainMessage,
                           "The uncertain notice must survive the authoritative refresh.")
            XCTAssertEqual(store.state.foods.map(\.id), authoritativeContainsFood ? ["a"] : [])
            XCTAssertEqual(deleteCalls.value, 1)
            XCTAssertEqual(listCalls.value, 2)

            await store.send(.refresh) {
                $0.loadRequestID = UUID(3)
                $0.refreshError = nil
                if $0.foods.isEmpty {
                    $0.phase = .loading
                }
            }
            if authoritativeContainsFood {
                await store.receive(.loadCompleted(
                    requestID: UUID(3), context: requestContext,
                    result: .success([food]),
                ))
            } else {
                await store.receive(.loadCompleted(
                    requestID: UUID(3), context: requestContext,
                    result: .success([]),
                )) {
                    $0.phase = .loaded
                }
            }
            XCTAssertEqual(store.state.deleteError, uncertainMessage)
            XCTAssertEqual(listCalls.value, 3)
            XCTAssertEqual(deleteCalls.value, 1)
            await store.send(.clearListDeleteError) {
                $0.deleteError = nil
            }
        }
    }

    func testListDeleteInvalidatesOldLoadsAndLocksThroughDelegateDelivery() async {
        let almond = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let rice = LibraryTestFixtures.food(id: "b", name: "Rice")
        let requestContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )

        for notFound in [false, true] {
            let listGate = LibraryDeleteGate()
            let deleteGate = LibraryDeleteGate()
            let listCalls = LockIsolated(0)
            let deleteCalls = LockIsolated(0)
            let client = Library.Client(
                list: { _ in
                    let call = listCalls.withValue { $0 += 1; return $0 }
                    if call == 2 {
                        await listGate.markEntered()
                        await listGate.wait()
                        return [almond, rice]
                    }
                    return call == 1 ? [almond, rice] : [rice]
                },
                customFood: { _, id in id == almond.id ? almond : rice },
                delete: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    await deleteGate.markEntered()
                    await deleteGate.wait()
                    if notFound {
                        throw CustomFoodServiceError.notFound("gone")
                    }
                },
            )
            var initialState = Library.State(
                accountID: accountID, generation: generation, logContext: context,
                today: date, presentationID: presentationID,
            )
            initialState.phase = .loaded
            initialState.foods = [almond, rice]
            // The first GET is the pre-delete baseline; the second is held.
            let mailbox = LockIsolated<Library.Action?>(nil)
            let store = TestStore(initialState: initialState) {
                DeliveryMailbox(feature: Library(), mailbox: mailbox) {
                    if case .delegate(.deleted) = $0 {
                        true
                    } else {
                        false
                    }
                }
            } withDependencies: {
                $0.libraryClient = client
                $0.uuid = .incrementing
            }
            await store.send(.feature(.load)) {
                $0.loadRequestID = UUID(0)
            }
            await store.receive(\.feature, .loadCompleted(
                requestID: UUID(0), context: requestContext, result: .success([almond, rice]),
            ))
            await store.send(.feature(.refresh)) {
                $0.loadRequestID = UUID(1)
                $0.refreshError = nil
            }
            await listGate.entered()

            await store.send(.feature(.deleteRequested(id: "a"))) {
                $0.deleteError = nil
                $0.listDelete = .confirming(id: "a")
            }
            await store.send(.feature(.confirmListDelete)) {
                $0.loadRequestID = nil
                $0.listDelete = .deleting(id: "a", requestID: UUID(2))
            }
            await deleteGate.entered()
            await store.send(.feature(.confirmListDelete))
            XCTAssertNil(store.state.loadRequestID)

            await listGate.release()
            await store.receive(\.feature, .loadCompleted(
                requestID: UUID(1), context: requestContext,
                result: .success([almond, rice]),
            ))
            XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])

            await deleteGate.release()
            let result: Result<LibraryDeleteSucceeded, LibraryFailure> = notFound
                ? .failure(.notFound("gone"))
                : .success(LibraryDeleteSucceeded())
            await store.receive(\.feature, .listDeleteCompleted(
                requestID: UUID(2), context: requestContext, result: result,
            )) {
                $0.listDelete = .delivering(id: "a")
            }
            XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
            await store.receive(\.mailbox, .delegate(.deleted(id: "a", generation: generation)))
            XCTAssertEqual(mailbox.value, .delegate(.deleted(id: "a", generation: generation)))
            await store.send(.feature(.loadCompleted(
                requestID: UUID(1), context: requestContext,
                result: .success([almond, rice]),
            )))
            await store.send(.feature(.load))
            await store.send(.feature(.refresh))
            await store.send(.feature(.openDetail(id: "b")))
            await store.send(.feature(.openCustomFoodEditor))
            await store.send(.feature(.openCreation(entry: .editor)))
            await store.send(.feature(.deleteRequested(id: "b")))
            XCTAssertNil(store.state.detail)
            XCTAssertEqual(store.state.listDelete, .delivering(id: "a"))
            XCTAssertEqual(listCalls.value, 2)
            await store.send(.replay) {
                $0.listDelete = nil
                $0.foods = [rice]
            }
            XCTAssertEqual(deleteCalls.value, 1)

            await store.send(.feature(.refresh)) {
                $0.loadRequestID = UUID(3)
                $0.refreshError = nil
            }
            await store.receive(\.feature, .loadCompleted(
                requestID: UUID(3), context: requestContext,
                result: .success([rice]),
            ))
            await store.send(.feature(.loadCompleted(
                requestID: UUID(1), context: requestContext,
                result: .success([almond, rice]),
            )))
            XCTAssertEqual(store.state.foods.map(\.id), ["b"])
            XCTAssertNil(store.state.listDelete)
            XCTAssertNil(mailbox.value)
            await store.finish()
        }
    }

    func testUncertainDeleteConsultsAuthoritativeListBeforeSuccess() async throws {
        let food = LibraryTestFixtures.food(id: "food-x", name: "Oats")
        let listCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in
                listCalls.withValue { $0 += 1 }
                return []
            },
            customFood: { _, _ in food },
            delete: { _, _ in throw CustomFoodServiceError.uncertain("unknown") },
        )
        let detailPresentationID = UUID(0)
        let detailContext = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: detailPresentationID,
        )
        let store = makeStore(client: client)

        try await openAndLoadDetail(
            store,
            food: food,
            detailPresentationID: detailPresentationID,
            loadRequestID: UUID(1),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        XCTAssertFalse(store.state.detail?.isDeleting ?? true)
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(2)
        }.finish()

        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(2),
            context: detailContext,
            generation: generation,
            result: .failure(.uncertain("unknown")),
        ))) {
            $0.detail?.deleteRequestID = UUID(3)
            $0.detail?.deletePhase = .deleting
        }
        await store.receive(.detail(.uncertainDeleteResolved(
            requestID: UUID(3),
            context: detailContext,
            generation: generation,
            foods: [],
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        XCTAssertTrue(store.state.detail?.isDeleting ?? false,
                      "Known success must stay busy until the child delegate lands")
        await store.receive(.detail(.delegate(.deleted(id: "food-x", generation: generation)))) {
            $0.detail = nil
        }
        await store.receive(.delegate(.deleted(id: "food-x", generation: generation)))

        XCTAssertEqual(listCalls.value, 1)
        XCTAssertNil(store.state.detail)
    }

    func testDeleteRequiresExplicitConfirmationBeforeAnyRequest() async throws {
        let food = LibraryTestFixtures.food(id: "food-y", name: "Oats")
        let deleteCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in [food] },
            customFood: { _, _ in food },
            delete: { _, _ in deleteCalls.withValue { $0 += 1 } },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(1), loadRequestID: UUID(2),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(1),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        XCTAssertEqual(deleteCalls.value, 0)
        XCTAssertEqual(store.state.foods.map(\.id), ["food-y"])
        XCTAssertTrue(store.state.detail?.isConfirmingDelete ?? false)

        await store.send(.detail(.cancelDelete)) {
            $0.detail?.deletePhase = .idle
        }
        XCTAssertEqual(deleteCalls.value, 0)
        XCTAssertEqual(store.state.detail?.food?.id, "food-y")

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(3)
        }
        XCTAssertEqual(deleteCalls.value, 1)

        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        XCTAssertTrue(store.state.detail?.isDeleting ?? false)
        await store.receive(.detail(.delegate(.deleted(id: "food-y", generation: generation)))) {
            $0.detail = nil
            $0.foods = []
        }
        await store.receive(.delegate(.deleted(id: "food-y", generation: generation)))
        XCTAssertEqual(deleteCalls.value, 1)
    }

    func testDeleteFailureClearsThenRequiresReconfirmBeforeRetry() async throws {
        let food = LibraryTestFixtures.food(id: "food-z", name: "Rice")
        let deleteCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in [] },
            customFood: { _, _ in food },
            delete: { _, _ in
                let attempt = deleteCalls.withValue { $0 += 1; return $0 }
                if attempt == 1 {
                    throw CustomFoodServiceError.failed("boom")
                }
            },
        )
        let store = makeStore(client: client)
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(0), loadRequestID: UUID(1),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(0),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(2)
        }
        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(2), context: detailContext, generation: generation,
            result: .failure(.failed("boom")),
        ))) {
            $0.detail?.deleteRequestID = nil
            $0.detail?.deletePhase = .failed("boom")
        }
        XCTAssertEqual(deleteCalls.value, 1)
        XCTAssertEqual(store.state.detail?.deleteErrorMessage, "boom")

        await store.send(.detail(.clearDeleteError)) {
            $0.detail?.deletePhase = .idle
        }
        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(3)
        }
        XCTAssertEqual(deleteCalls.value, 2)
        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        XCTAssertTrue(store.state.detail?.isDeleting ?? false)
        await store.receive(.detail(.delegate(.deleted(id: "food-z", generation: generation)))) {
            $0.detail = nil
        }
        await store.receive(.delegate(.deleted(id: "food-z", generation: generation)))
    }

    func testDetailDismissedDuringDeletePreservesFanout() async throws {
        let gate = LibraryDeleteGate()
        let food = LibraryTestFixtures.food(id: "food-g", name: "Beans")
        let client = Library.Client(
            list: { _ in [food] },
            customFood: { _, _ in food },
            delete: { _, _ in
                await gate.markEntered()
                await gate.wait()
            },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(1), loadRequestID: UUID(2),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(1),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(3)
        }
        await gate.entered()
        await store.send(.detailDismissed)
        XCTAssertNotNil(store.state.detail)

        await gate.release()
        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))) {
            $0.detail?.deleteRequestID = nil
        }
        XCTAssertTrue(store.state.detail?.isDeleting ?? false)
        XCTAssertEqual(store.state.foods.map(\.id), ["food-g"])

        await store.receive(.detail(.delegate(.deleted(id: "food-g", generation: generation)))) {
            $0.detail = nil
            $0.foods = []
        }
        await store.receive(.delegate(.deleted(id: "food-g", generation: generation)))
        XCTAssertTrue(store.state.foods.isEmpty)
        XCTAssertNil(store.state.detail)
    }

    func testDetailDismissedAfterRawDeleteSuccessIsRejected() async throws {
        let food = LibraryTestFixtures.food(id: "food-raw", name: "Beans")
        let client = Library.Client(
            list: { _ in [food] },
            customFood: { _, _ in food },
            delete: { _, _ in },
        )
        let store = makeStore(client: client)
        await load(store, requestID: UUID(0))
        await receiveLoad(store, requestID: UUID(0), foods: [food], sortedFoods: [food])
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(1), loadRequestID: UUID(2),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(1),
        )

        await store.send(.detail(.delete)) {
            $0.detail?.deletePhase = .confirming
        }
        await store.send(.detail(.confirmDelete)) {
            $0.detail?.deletePhase = .deleting
            $0.detail?.deleteRequestID = UUID(3)
        }

        var intermediateState: Library.State?
        await store.receive(.detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))) {
            $0.detail?.deleteRequestID = nil
            intermediateState = $0
        }
        let capturedIntermediate = try XCTUnwrap(intermediateState)
        XCTAssertTrue(capturedIntermediate.detail?.isDeleting ?? false)
        XCTAssertEqual(capturedIntermediate.foods.map(\.id), ["food-raw"])

        await store.receive(.detail(.delegate(.deleted(id: "food-raw", generation: generation)))) {
            $0.detail = nil
            $0.foods = []
        }
        await store.receive(.delegate(.deleted(id: "food-raw", generation: generation)))

        let dismissedStore = TestStore(initialState: capturedIntermediate) { Library() }
        await dismissedStore.send(.detailDismissed)
        XCTAssertNotNil(dismissedStore.state.detail, "Dismissal after RAW success must not remove the child")
        XCTAssertTrue(dismissedStore.state.detail?.isDeleting ?? false)
        XCTAssertEqual(dismissedStore.state.foods.map(\.id), ["food-raw"])
    }
}

/// Only selected emitted actions enter the mailbox. Replay consumes the exact
/// captured action in the same running feature; all other effects route normally.
struct DeliveryMailbox<Feature: Reducer>: Reducer where Feature.Action: Sendable {
    typealias State = Feature.State

    @CasePathable
    enum Action: Sendable {
        case feature(Feature.Action)
        case mailbox(Feature.Action)
        case replay
    }

    let feature: Feature
    let mailbox: LockIsolated<Feature.Action?>
    let intercept: @Sendable (Feature.Action) -> Bool

    func reduce(into state: inout State, action: Action) -> Effect<Action> {
        let featureAction: Feature.Action
        switch action {
        case let .mailbox(action):
            mailbox.setValue(action)
            return .none
        case .replay:
            guard let action = mailbox.withValue({ value in
                defer { value = nil }
                return value
            }) else { return .none }
            featureAction = action
        case let .feature(action):
            featureAction = action
        }
        return feature.reduce(into: &state, action: featureAction).map { action in
            intercept(action) ? .mailbox(action) : .feature(action)
        }
    }
}
