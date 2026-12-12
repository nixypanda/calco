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

    private var requestContext: RequestContext {
        RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )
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
    ) async {
        await store.receive(.loadCompleted(
            requestID: requestID,
            context: requestContext,
            result: .success(foods),
        )) {
            $0.foods = foods.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            $0.phase = .loaded
            $0.loadRequestID = requestID
        }
    }

    private func openAndLoadDetail(
        _ store: TestStore<Library.State, Library.Action>,
        food: CustomFood,
        detailPresentationID: UUID = UUID(0),
        loadRequestID: UUID = UUID(1),
        detailID: StackElementID = 0,
    ) async throws {
        let detailContext = RequestContext(
            accountID: accountID,
            generation: generation,
            presentationID: detailPresentationID,
        )
        await store.send(.openDetail(id: food.id)) {
            $0.path[id: detailID] = .detail(CustomFoodShow.State(
                foodID: food.id,
                accountID: self.accountID,
                generation: self.generation,
                presentationID: detailPresentationID,
            ))
        }
        await store.send(.path(.element(id: detailID, action: .detail(.load)))) {
            $0.path[id: detailID, case: \.detail]?.phase = .loading
            $0.path[id: detailID, case: \.detail]?.loadRequestID = loadRequestID
        }
        await store.receive(.path(.element(id: detailID, action: .detail(.loadCompleted(
            requestID: loadRequestID,
            context: detailContext,
            result: .success(food),
        ))))) {
            $0.path[id: detailID, case: \.detail]?.loadRequestID = nil
            $0.path[id: detailID, case: \.detail]?.phase = .loaded(food)
        }
    }

    private func openEditor(
        _ store: TestStore<Library.State, Library.Action>, food: CustomFood, base: Int = 0,
        detailID: StackElementID = 0, editorID: StackElementID = 1,
    ) async throws {
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(base), loadRequestID: UUID(base + 1),
            detailID: detailID,
        )
        await store.send(.path(.element(
            id: detailID, action: .detail(.delegate(.edit(id: food.id, generation: generation))),
        ))) {
            $0.path[id: editorID] = .editor(FoodEditor.State(
                mode: .edit(id: food.id), accountID: self.accountID, generation: self.generation,
                presentationID: UUID(base + 2),
            ))
        }
        XCTAssertNotEqual(
            store.state.path[id: editorID, case: \.editor]?.presentationID,
            store.state.path[id: detailID, case: \.detail]?.presentationID,
        )
        await store.send(.path(.element(id: editorID, action: .editor(.load)))) {
            $0.path[id: editorID, case: \.editor]?.loadRequestID = UUID(base + 3)
        }
        await store.receive(.path(.element(id: editorID, action: .editor(.loadCompleted(
            requestID: UUID(base + 3),
            context: store.state.path[id: editorID, case: \.editor]!.requestContext,
            result: .success(.init(definitions: LibraryTestFixtures.definitions, food: food)),
        ))))) {
            $0.path[id: editorID, case: \.editor]?.loadRequestID = nil
            $0.path[id: editorID, case: \.editor]?.loadPhase = .loaded
            $0.path[id: editorID, case: \.editor]?.name = food.name
            $0.path[id: editorID, case: \.editor]?.brand = food.brand ?? ""
            $0.path[id: editorID, case: \.editor]?.categoriesText = food.categories.joined(separator: ", ")
            $0.path[id: editorID, case: \.editor]?.defaultQuantity = food.defaultQuantity ?? ""
            $0.path[id: editorID, case: \.editor]?.defaultUnit = food.defaultUnit ?? ""
            $0.path[id: editorID, case: \.editor]?.nutrientEditor = .init(
                definitions: LibraryTestFixtures.definitions, initial: food.nutrientsPer100g,
            )
        }
    }

    func testLoadSortsFiltersAndIgnoresStaleCompletion() async {
        let foods = [
            LibraryTestFixtures.food(id: "z", name: "Zucchini"),
            LibraryTestFixtures.food(id: "a", name: "Almonds"),
        ]
        let store = makeStore(client: .init(
            list: { _ in foods },
            customFood: { _, id in foods.first { $0.id == id } ?? foods[0] },
            delete: { _, _ in },
        ))

        await load(store)
        await receiveLoad(store, requestID: UUID(0), foods: foods)
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "z"])

        await store.send(.searchChanged("alm")) { $0.searchText = "alm" }
        XCTAssertEqual(store.state.filteredFoods.map(\.id), ["a"])

        await store.send(.refresh) {
            $0.loadRequestID = UUID(1)
            $0.refreshError = nil
        }.finish()
        await store.receive(.loadCompleted(
            requestID: UUID(1), context: requestContext, result: .success(foods),
        ))
        await store.send(.loadCompleted(
            requestID: UUID(0), context: requestContext, result: .success([]),
        ))
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "z"])
    }

    func testLoadFailureKeepsRowsAndUnauthorizedExpiresSession() async {
        let first = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let attempts = LockIsolated(0)
        let refreshStore = makeStore(client: .init(
            list: { _ in
                let attempt = attempts.withValue { $0 += 1; return $0 }
                if attempt == 1 {
                    return [first]
                }
                throw CustomFoodServiceError.failed("offline")
            },
            customFood: { _, _ in first },
            delete: { _, _ in },
        ))

        await load(refreshStore)
        await receiveLoad(refreshStore, requestID: UUID(0), foods: [first])
        await refreshStore.send(.refresh) {
            $0.loadRequestID = UUID(1)
            $0.refreshError = nil
        }
        await refreshStore.receive(.loadCompleted(
            requestID: UUID(1), context: requestContext, result: .failure(.failed("offline")),
        )) {
            $0.refreshError = "offline"
        }
        XCTAssertEqual(refreshStore.state.foods.map(\.id), ["a"])
        XCTAssertEqual(refreshStore.state.refreshError, "offline")

        let unauthorizedStore = makeStore(client: .init(
            list: { _ in throw CustomFoodServiceError.unauthorized },
            customFood: { _, _ in throw CustomFoodServiceError.notFound("x") },
            delete: { _, _ in },
        ))
        await load(unauthorizedStore, requestID: UUID(0))
        await unauthorizedStore.receive(.loadCompleted(
            requestID: UUID(0), context: requestContext, result: .failure(.unauthorized),
        ))
        await unauthorizedStore.receive(.delegate(.sessionExpired(generation: generation)))
        XCTAssertEqual(unauthorizedStore.state.phase, .loading)
        XCTAssertEqual(unauthorizedStore.state.loadRequestID, UUID(0))
    }

    func testReloadAfterLoadedEmptyDoesNotEnterLoadingPhase() async {
        let food = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let attempts = LockIsolated(0)
        let store = makeStore(client: .init(
            list: { _ in
                let attempt = attempts.withValue { $0 += 1; return $0 }
                return attempt == 1 ? [] : [food]
            },
            customFood: { _, id in LibraryTestFixtures.food(id: id) },
            delete: { _, _ in },
        ))

        await load(store)
        await receiveLoad(store, requestID: UUID(0), foods: [])
        XCTAssertEqual(store.state.phase, .loaded)
        XCTAssertTrue(store.state.foods.isEmpty)

        // Reappearance reload of a loaded-but-empty list is a silent
        // refresh: the phase (and therefore the empty state, not the
        // spinner row) is preserved while the round trip runs.
        await store.send(.load) {
            $0.loadRequestID = UUID(1)
            $0.refreshError = nil
        }
        XCTAssertEqual(store.state.phase, .loaded)
        await store.receive(.loadCompleted(
            requestID: UUID(1), context: requestContext, result: .success([food]),
        )) {
            $0.foods = [food]
            $0.phase = .loaded
            $0.loadRequestID = UUID(1)
        }
        XCTAssertEqual(store.state.phase, .loaded)
        XCTAssertEqual(store.state.foods.map(\.id), ["a"])
    }

    func testEditorSaveRefreshesRootAndDiscardDoesNotWrite() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let renamed = LibraryTestFixtures.food(id: "food-1", name: "Renamed")
        let updates = LockIsolated<[CustomFoodWriteRequest]>([])
        let refreshes = LockIsolated(0)
        let saveStore = makeStore(client: .init(
            list: { _ in
                let call = refreshes.withValue { $0 += 1; return $0 }
                return call == 1 ? [food] : [renamed]
            },
            customFood: { _, _ in food }, delete: { _, _ in XCTFail("No delete") },
        ))
        let account = accountID
        let generation = generation
        saveStore.dependencies.customFoodEditorClient = .init(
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
        await load(saveStore)
        await receiveLoad(saveStore, requestID: UUID(0), foods: [food])
        let beforeSaveReads = refreshes.value
        try await openEditor(saveStore, food: food, base: 1)
        await saveStore.send(.path(.element(id: 1, action: .editor(.nameChanged("Renamed"))))) {
            $0.path[id: 1, case: \.editor]?.name = "Renamed"
            $0.path[id: 1, case: \.editor]?.isDirty = true
        }
        await saveStore.send(.path(.element(id: 1, action: .editor(.submit)))) {
            $0.path[id: 1, case: \.editor]?.isSaving = true
            $0.path[id: 1, case: \.editor]?.hasAttemptedSubmit = true
            $0.path[id: 1, case: \.editor]?.saveRequestID = UUID(5)
        }
        try await saveStore.receive(.path(.element(id: 1, action: .editor(.saveCompleted(
            requestID: UUID(5),
            context: XCTUnwrap(saveStore.state.path[id: 1, case: \.editor]?.requestContext),
            generation: generation, result: .success(food.id),
        ))))) {
            $0.path[id: 1, case: \.editor]?.isSaving = false
            $0.path[id: 1, case: \.editor]?.saveRequestID = nil
            $0.path[id: 1, case: \.editor]?.savedFoodID = food.id
            $0.path[id: 1, case: \.editor]?.isDirty = false
        }
        await saveStore.receive(.path(.element(id: 1, action: .editor(.delegate(.saved(
            id: food.id, generation: generation, presentationID: UUID(3),
        )))))) {
            $0.path[id: 0] = nil
            $0.path[id: 1] = nil
            $0.path[id: 2] = .detail(CustomFoodShow.State(
                foodID: food.id, accountID: self.accountID, generation: self.generation,
                presentationID: UUID(6),
            ))
        }
        await saveStore.receive(.refresh) { $0.loadRequestID = UUID(7) }
        await receiveLoad(saveStore, requestID: UUID(7), foods: [renamed])
        XCTAssertEqual(updates.value.map(\.name), ["Renamed"])
        XCTAssertEqual(refreshes.value, beforeSaveReads + 1)
        XCTAssertEqual(saveStore.state.path.count, 1)
        XCTAssertEqual(saveStore.state.path.ids.first, 2)
        XCTAssertEqual(saveStore.state.path[id: 2, case: \.detail]?.foodID, food.id)

        let discardStore = makeStore(client: .init(
            list: { _ in XCTFail("Discard must not refresh"); return [] },
            customFood: { _, _ in food }, delete: { _, _ in XCTFail("No delete") },
        ))
        discardStore.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { _, _, _ in XCTFail("No update"); return "wrong" },
        )
        // Stack IDs keep counting across stores in one test: the save store
        // above appended #0, #1 and the replacement #2.
        try await openEditor(discardStore, food: food, detailID: 3, editorID: 4)
        let detail = discardStore.state.path[id: 3]
        await discardStore.send(.path(.element(id: 4, action: .editor(.nameChanged("Discard"))))) {
            $0.path[id: 4, case: \.editor]?.name = "Discard"
            $0.path[id: 4, case: \.editor]?.isDirty = true
        }
        await discardStore.send(.path(.popFrom(id: 4)))
        await discardStore.send(.path(.popFrom(id: 3)))
        await discardStore.send(.path(.element(id: 4, action: .editor(.discardTapped))))
        await discardStore.receive(.path(.element(id: 4, action: .editor(.delegate(.discarded))))) {
            $0.path[id: 4] = nil
        }
        XCTAssertEqual(discardStore.state.path[id: 3], detail)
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
        await store.send(.path(.element(
            id: 1, action: .editor(.delegate(.sessionExpired(generation: generation + 1))),
        )))
        await store.send(.path(.element(
            id: 1, action: .editor(.delegate(.sessionExpired(generation: generation))),
        )))
        await store.receive(.delegate(.sessionExpired(generation: generation)))
        await store.send(.path(.element(id: 1, action: .editor(.submit)))) {
            $0.path[id: 1, case: \.editor]?.isSaving = true
            $0.path[id: 1, case: \.editor]?.hasAttemptedSubmit = true
            $0.path[id: 1, case: \.editor]?.saveRequestID = UUID(4)
        }
        // Queued delegates from an earlier presentation/generation cannot close
        // this still-live child.
        await store.send(.path(.element(id: 1, action: .editor(.delegate(.saved(
            id: food.id, generation: generation + 1, presentationID: UUID(2),
        ))))))
        await store.send(.path(.element(id: 1, action: .editor(.delegate(.saved(
            id: food.id, generation: generation, presentationID: UUID(900),
        ))))))
        release.finish()
        try await store.receive(.path(.element(id: 1, action: .editor(.saveCompleted(
            requestID: UUID(4),
            context: XCTUnwrap(store.state.path[id: 1, case: \.editor]?.requestContext),
            generation: generation, result: .success(food.id),
        ))))) {
            $0.path[id: 1, case: \.editor]?.isSaving = false
            $0.path[id: 1, case: \.editor]?.saveRequestID = nil
            $0.path[id: 1, case: \.editor]?.savedFoodID = food.id
        }
        await store.receive(.path(.element(id: 1, action: .editor(.delegate(.saved(
            id: food.id, generation: generation, presentationID: UUID(2),
        )))))) {
            $0.path[id: 0] = nil
            $0.path[id: 1] = nil
            $0.path[id: 2] = .detail(CustomFoodShow.State(
                foodID: food.id, accountID: self.accountID, generation: self.generation,
                presentationID: UUID(5),
            ))
        }
        await store.receive(.refresh) { $0.loadRequestID = UUID(6) }
        await receiveLoad(store, requestID: UUID(6), foods: [food])
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(store.state.path[id: 2, case: \.detail]?.foodID, food.id)
    }

    func testListDeleteConfirmCancelStaleCompletionsAndDeliveryLock() async {
        let almond = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let rice = LibraryTestFixtures.food(id: "b", name: "Rice")
        let deleteGate = LibraryDeleteGate()
        let listGate = LibraryDeleteGate()
        let listCalls = LockIsolated(0)
        let deleteCalls = LockIsolated(0)
        let client = Library.Client(
            list: { _ in
                listCalls.withValue { $0 += 1 }
                await listGate.markEntered()
                await listGate.wait()
                return [almond, rice]
            },
            customFood: { _, id in id == almond.id ? almond : rice },
            delete: { _, _ in
                deleteCalls.withValue { $0 += 1 }
                await deleteGate.markEntered()
                await deleteGate.wait()
            },
        )
        var initialState = Library.State(
            accountID: accountID, generation: generation, logContext: context,
            today: date, presentationID: presentationID,
        )
        initialState.phase = .loaded
        initialState.foods = [almond, rice]
        // A held DELETE success must not mutate the list until its delegate is
        // actually delivered to the parent.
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
        await store.send(.feature(.searchChanged("alm"))) { $0.searchText = "alm" }

        // Confirmation is reversible and issues no request.
        await store.send(.feature(.deleteRequested(id: "a"))) {
            $0.deleteError = nil
            $0.listDelete = .confirming(id: "a")
        }
        await store.send(.feature(.cancelListDelete)) { $0.listDelete = nil }
        XCTAssertEqual(deleteCalls.value, 0)
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
        XCTAssertEqual(store.state.filteredFoods.map(\.id), ["a"])

        // A GET already in flight is invalidated by the confirmed DELETE.
        await store.send(.feature(.refresh)) {
            $0.loadRequestID = UUID(0)
            $0.refreshError = nil
        }
        await listGate.entered()
        await store.send(.feature(.deleteRequested(id: "a"))) {
            $0.deleteError = nil
            $0.listDelete = .confirming(id: "a")
        }
        await store.send(.feature(.deleteRequested(id: "b")))
        await store.send(.feature(.load))
        await store.send(.feature(.refresh))
        await store.send(.feature(.openDetail(id: "b")))
        await store.send(.feature(.openCreation(entry: .assistant(purpose: .customFood))))
        await store.send(.feature(.openCreation(entry: .editor)))
        XCTAssertTrue(store.state.path.isEmpty)
        XCTAssertEqual(store.state.listDelete, .confirming(id: "a"))

        await store.send(.feature(.confirmListDelete)) {
            $0.loadRequestID = nil
            $0.listDelete = .deleting(id: "a", requestID: UUID(1))
        }
        await deleteGate.entered()
        await store.send(.feature(.confirmListDelete))
        await store.send(.feature(.deleteRequested(id: "b")))
        await store.send(.feature(.load))
        await store.send(.feature(.refresh))
        await store.send(.feature(.openDetail(id: "b")))
        await store.send(.feature(.openCreation(entry: .assistant(purpose: .customFood))))
        await store.send(.feature(.openCreation(entry: .editor)))
        XCTAssertTrue(store.state.path.isEmpty)

        // A GET already in flight and completions from another request or
        // session generation cannot describe the post-delete list.
        await store.send(.feature(.loadCompleted(
            requestID: UUID(0), context: requestContext, result: .success([rice]),
        )))
        await store.send(.feature(.listDeleteCompleted(
            requestID: UUID(0), context: requestContext,
            result: .success(LibraryDeleteSucceeded()),
        )))
        await store.send(.feature(.listDeleteCompleted(
            requestID: UUID(0), context: requestContext,
            result: .failure(.unauthorized),
        )))
        let staleContexts = [
            RequestContext(accountID: "other", generation: generation, presentationID: presentationID),
            RequestContext(accountID: accountID, generation: generation + 1, presentationID: presentationID),
            RequestContext(accountID: accountID, generation: generation, presentationID: UUID(9)),
        ]
        for context in staleContexts {
            await store.send(.feature(.listDeleteCompleted(
                requestID: UUID(1), context: context,
                result: .success(LibraryDeleteSucceeded()),
            )))
            await store.send(.feature(.listDeleteCompleted(
                requestID: UUID(1), context: context,
                result: .failure(.unauthorized),
            )))
        }
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
        XCTAssertEqual(store.state.listDelete, .deleting(id: "a", requestID: UUID(1)))

        await listGate.release()
        await store.receive(\.feature, .loadCompleted(
            requestID: UUID(0), context: requestContext, result: .success([almond, rice]),
        ))
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
        XCTAssertEqual(listCalls.value, 1)

        await deleteGate.release()
        await store.receive(\.feature, .listDeleteCompleted(
            requestID: UUID(1), context: requestContext,
            result: .success(LibraryDeleteSucceeded()),
        )) {
            $0.listDelete = .delivering(id: "a")
        }
        XCTAssertEqual(store.state.foods.map(\.id), ["a", "b"])
        await store.receive(\.mailbox, .delegate(.deleted(id: "a", generation: generation)))
        XCTAssertEqual(mailbox.value, .delegate(.deleted(id: "a", generation: generation)))

        // Entry points stay blocked while the raw success awaits delivery.
        await store.send(.feature(.confirmListDelete))
        await store.send(.feature(.deleteRequested(id: "b")))
        await store.send(.feature(.load))
        await store.send(.feature(.refresh))
        await store.send(.feature(.openDetail(id: "b")))
        await store.send(.feature(.openCreation(entry: .assistant(purpose: .customFood))))
        await store.send(.feature(.openCreation(entry: .editor)))
        XCTAssertTrue(store.state.path.isEmpty)
        XCTAssertEqual(store.state.listDelete, .delivering(id: "a"))
        XCTAssertEqual(deleteCalls.value, 1)

        await store.send(.replay) {
            $0.listDelete = nil
            $0.foods = [rice]
        }
        XCTAssertNil(mailbox.value)
        XCTAssertEqual(store.state.filteredFoods.map(\.id), [])
        XCTAssertEqual(store.state.foods.map(\.id), ["b"])

        // A duplicate completion after delivery is ignored.
        await store.send(.feature(.listDeleteCompleted(
            requestID: UUID(1), context: requestContext,
            result: .success(LibraryDeleteSucceeded()),
        )))
        XCTAssertEqual(store.state.foods.map(\.id), ["b"])
        XCTAssertNil(store.state.listDelete)
        await store.finish()

        // notFound is authoritative removal, like success.
        let gone = LibraryTestFixtures.food(id: "g", name: "Gone")
        let goneCalls = LockIsolated(0)
        let goneStore = makeStore(client: .init(
            list: { _ in [gone] },
            customFood: { _, _ in gone },
            delete: { _, _ in
                goneCalls.withValue { $0 += 1 }
                throw CustomFoodServiceError.notFound("gone")
            },
        ))
        await load(goneStore)
        await receiveLoad(goneStore, requestID: UUID(0), foods: [gone])
        await goneStore.send(.deleteRequested(id: "g")) {
            $0.deleteError = nil
            $0.listDelete = .confirming(id: "g")
        }
        await goneStore.send(.confirmListDelete) {
            $0.loadRequestID = nil
            $0.listDelete = .deleting(id: "g", requestID: UUID(1))
        }
        await goneStore.receive(.listDeleteCompleted(
            requestID: UUID(1), context: requestContext, result: .failure(.notFound("gone")),
        )) {
            $0.listDelete = .delivering(id: "g")
        }
        await goneStore.receive(.delegate(.deleted(id: "g", generation: generation))) {
            $0.listDelete = nil
            $0.foods = []
        }
        XCTAssertEqual(goneCalls.value, 1)
    }

    func testListDeleteFailuresKeepRowsAndUncertainRefreshes() async {
        let food = LibraryTestFixtures.food(id: "a", name: "Almonds")
        let rateLimitedMessage = LibraryFailure.rateLimited(1).message
        let uncertainMessage = String(localized: "library.delete.uncertain")
        let failures: [(CustomFoodServiceError, LibraryFailure, String?)] = [
            (.unauthorized, .unauthorized, nil),
            (.failed("offline"), .failed("offline"), "offline"),
            (.conflict("stale"), .conflict("stale"), "stale"),
            (.rateLimited(retryAfterSeconds: 1), .rateLimited(1), rateLimitedMessage),
            (.uncertain("unknown"), .uncertain("unknown"), uncertainMessage),
        ]

        for (error, failure, expectedError) in failures {
            let deleteCalls = LockIsolated(0)
            let listCalls = LockIsolated(0)
            let store = makeStore(client: .init(
                list: { _ in
                    listCalls.withValue { $0 += 1 }
                    return [food]
                },
                customFood: { _, _ in food },
                delete: { _, _ in
                    deleteCalls.withValue { $0 += 1 }
                    throw error
                },
            ))
            await load(store)
            await receiveLoad(store, requestID: UUID(0), foods: [food])
            await store.send(.deleteRequested(id: "a")) {
                $0.deleteError = nil
                $0.listDelete = .confirming(id: "a")
            }
            await store.send(.confirmListDelete) {
                $0.loadRequestID = nil
                $0.listDelete = .deleting(id: "a", requestID: UUID(1))
            }
            await store.receive(.listDeleteCompleted(
                requestID: UUID(1), context: requestContext, result: .failure(failure),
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
                XCTAssertEqual(listCalls.value, 1, "A failed DELETE must not auto-refresh.")
                await store.receive(.delegate(.sessionExpired(generation: generation)))
            } else if case .uncertain = failure {
                // The reducer asks for the authoritative list; it must not
                // repeat the DELETE or guess.
                await store.receive(.refresh) {
                    $0.loadRequestID = UUID(2)
                    $0.refreshError = nil
                }
                await store.receive(.loadCompleted(
                    requestID: UUID(2), context: requestContext, result: .success([food]),
                ))
                XCTAssertEqual(listCalls.value, 2, "An uncertain DELETE must re-read the list.")
                XCTAssertEqual(store.state.deleteError, uncertainMessage)
                await store.send(.clearListDeleteError) { $0.deleteError = nil }
            } else {
                XCTAssertEqual(store.state.deleteError, expectedError)
                XCTAssertEqual(listCalls.value, 1, "A failed DELETE must not auto-refresh.")
                await store.send(.refresh) {
                    $0.loadRequestID = UUID(2)
                    $0.refreshError = nil
                }
                await store.receive(.loadCompleted(
                    requestID: UUID(2), context: requestContext, result: .success([food]),
                ))
                XCTAssertEqual(
                    store.state.deleteError, expectedError,
                    "A successful refresh must not clear the delete error.",
                )
                await store.send(.clearListDeleteError) { $0.deleteError = nil }
            }
        }
    }

    func testDetailDeleteConfirmsRetriesAndBlocksDismissal() async throws {
        let food = LibraryTestFixtures.food(id: "food-z", name: "Rice")
        let deleteCalls = LockIsolated(0)
        let deleteGate = LibraryDeleteGate()
        let store = makeStore(client: .init(
            list: { _ in [] },
            customFood: { _, _ in food },
            delete: { _, _ in
                let attempt = deleteCalls.withValue { $0 += 1; return $0 }
                if attempt == 1 {
                    throw CustomFoodServiceError.failed("boom")
                }
                await deleteGate.markEntered()
                await deleteGate.wait()
            },
        ))
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(0), loadRequestID: UUID(1),
        )
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(0),
        )

        await store.send(.path(.element(id: 0, action: .detail(.delete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .confirming
        }
        XCTAssertEqual(deleteCalls.value, 0)
        await store.send(.path(.element(id: 0, action: .detail(.cancelDelete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .idle
        }
        XCTAssertEqual(deleteCalls.value, 0)

        await store.send(.path(.element(id: 0, action: .detail(.delete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .confirming
        }
        await store.send(.path(.element(id: 0, action: .detail(.confirmDelete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .deleting
            $0.path[id: 0, case: \.detail]?.deleteRequestID = UUID(2)
        }
        await store.receive(.path(.element(id: 0, action: .detail(.deleteCompleted(
            requestID: UUID(2), context: detailContext, generation: generation,
            result: .failure(.failed("boom")),
        ))))) {
            $0.path[id: 0, case: \.detail]?.deleteRequestID = nil
            $0.path[id: 0, case: \.detail]?.deletePhase = .failed("boom")
        }
        XCTAssertEqual(store.state.path[id: 0, case: \.detail]?.deleteErrorMessage, "boom")
        XCTAssertEqual(deleteCalls.value, 1)

        await store.send(.path(.element(id: 0, action: .detail(.clearDeleteError)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .idle
        }
        await store.send(.path(.element(id: 0, action: .detail(.delete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .confirming
        }
        await store.send(.path(.element(id: 0, action: .detail(.confirmDelete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .deleting
            $0.path[id: 0, case: \.detail]?.deleteRequestID = UUID(3)
        }
        XCTAssertEqual(deleteCalls.value, 2)
        await deleteGate.entered()

        // Dismissal is blocked both while the DELETE runs and after the raw
        // success but before the child delegate settles.
        await store.send(.path(.popFrom(id: 0)))
        XCTAssertNotNil(store.state.path[id: 0, case: \.detail])
        await deleteGate.release()
        var intermediateState: Library.State?
        await store.receive(.path(.element(id: 0, action: .detail(.deleteCompleted(
            requestID: UUID(3), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))))) {
            $0.path[id: 0, case: \.detail]?.deleteRequestID = nil
            intermediateState = $0
        }
        let capturedIntermediate = try XCTUnwrap(intermediateState)
        XCTAssertTrue(capturedIntermediate.path[id: 0, case: \.detail]?.isDeleting ?? false)
        XCTAssertNotNil(capturedIntermediate.path[id: 0, case: \.detail])

        // The raw success queues the child delegate, so dismissal is asserted on
        // the captured intermediate state before that delegate is delivered.
        let dismissedStore = TestStore(initialState: capturedIntermediate) { Library() }
        await dismissedStore.send(.path(.popFrom(id: 0)))
        XCTAssertNotNil(
            dismissedStore.state.path[id: 0, case: \.detail],
            "Dismissal after RAW success must not remove the child",
        )
        XCTAssertTrue(dismissedStore.state.path[id: 0, case: \.detail]?.isDeleting ?? false)

        await store.receive(.path(.element(
            id: 0, action: .detail(.delegate(.deleted(id: "food-z", generation: generation))),
        ))) {
            $0.path.removeAll()
        }
        await store.receive(.delegate(.deleted(id: "food-z", generation: generation)))
        XCTAssertTrue(store.state.path.isEmpty)
    }

    func testUncertainDetailDeleteConsultsAuthoritativeListBeforeSuccess() async throws {
        let food = LibraryTestFixtures.food(id: "food-x", name: "Oats")
        let listCalls = LockIsolated(0)
        let store = makeStore(client: .init(
            list: { _ in
                listCalls.withValue { $0 += 1 }
                return []
            },
            customFood: { _, _ in food },
            delete: { _, _ in throw CustomFoodServiceError.uncertain("unknown") },
        ))
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(0),
        )
        try await openAndLoadDetail(
            store, food: food, detailPresentationID: UUID(0), loadRequestID: UUID(1),
        )

        await store.send(.path(.element(id: 0, action: .detail(.delete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .confirming
        }
        XCTAssertFalse(store.state.path[id: 0, case: \.detail]?.isDeleting ?? true)
        await store.send(.path(.element(id: 0, action: .detail(.confirmDelete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .deleting
            $0.path[id: 0, case: \.detail]?.deleteRequestID = UUID(2)
        }
        await store.receive(.path(.element(id: 0, action: .detail(.deleteCompleted(
            requestID: UUID(2), context: detailContext, generation: generation,
            result: .failure(.uncertain("unknown")),
        ))))) {
            $0.path[id: 0, case: \.detail]?.deleteRequestID = UUID(3)
            $0.path[id: 0, case: \.detail]?.deletePhase = .deleting
        }
        await store.receive(.path(.element(id: 0, action: .detail(.uncertainDeleteResolved(
            requestID: UUID(3), context: detailContext, generation: generation, foods: [],
        ))))) {
            $0.path[id: 0, case: \.detail]?.deleteRequestID = nil
        }
        XCTAssertTrue(
            store.state.path[id: 0, case: \.detail]?.isDeleting ?? false,
            "Known success must stay busy until the child delegate lands",
        )
        await store.receive(.path(.element(
            id: 0, action: .detail(.delegate(.deleted(id: "food-x", generation: generation))),
        ))) {
            $0.path.removeAll()
        }
        await store.receive(.delegate(.deleted(id: "food-x", generation: generation)))

        XCTAssertEqual(listCalls.value, 1)
        XCTAssertTrue(store.state.path.isEmpty)
    }

    func testOpenDetailBlockedWhileEditorLeaveGuarded() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let store = makeStore(client: .init(
            list: { _ in [food] }, customFood: { _, _ in food }, delete: { _, _ in },
        ))
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { _, _, _ in XCTFail("No update"); return "wrong" },
        )
        await load(store)
        await receiveLoad(store, requestID: UUID(0), foods: [food])
        try await openEditor(store, food: food, base: 1)
        await store.send(.path(.element(id: 1, action: .editor(.nameChanged("Unsaved edit"))))) {
            $0.path[id: 1, case: \.editor]?.name = "Unsaved edit"
            $0.path[id: 1, case: \.editor]?.isDirty = true
        }

        // A dirty editor is never orphaned behind a reselection: the new
        // detail is deferred to a confirmation instead.
        await store.send(.openDetail(id: "food-2")) {
            $0.pendingOpen = .detail(id: "food-2")
        }
        XCTAssertEqual(store.state.path[id: 0, case: \.detail]?.foodID, food.id)
        XCTAssertEqual(store.state.path[id: 1, case: \.editor]?.name, "Unsaved edit")

        await store.send(.cancelPendingOpen) { $0.pendingOpen = nil }
        XCTAssertEqual(store.state.path[id: 1, case: \.editor]?.name, "Unsaved edit")
        XCTAssertEqual(store.state.path[id: 0, case: \.detail]?.foodID, food.id)

        await store.send(.openDetail(id: "food-2")) {
            $0.pendingOpen = .detail(id: "food-2")
        }
        await store.send(.confirmPendingOpen) {
            $0.pendingOpen = nil
            $0.path[id: 0] = nil
            $0.path[id: 1] = nil
            $0.path[id: 2] = .detail(CustomFoodShow.State(
                foodID: "food-2", accountID: self.accountID, generation: self.generation,
                presentationID: UUID(5),
            ))
        }
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(store.state.path[id: 2, case: \.detail]?.foodID, "food-2")
    }

    func testCleanEditorReselectionClearsEditorAndReplacesDetail() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let store = makeStore(client: .init(
            list: { _ in [food] }, customFood: { _, _ in food }, delete: { _, _ in },
        ))
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { _, _, _ in XCTFail("No update"); return "wrong" },
        )
        await load(store)
        await receiveLoad(store, requestID: UUID(0), foods: [food])
        try await openEditor(store, food: food, base: 1)

        await store.send(.openDetail(id: "food-2")) {
            $0.path[id: 0] = nil
            $0.path[id: 1] = nil
            $0.path[id: 2] = .detail(CustomFoodShow.State(
                foodID: "food-2", accountID: self.accountID, generation: self.generation,
                presentationID: UUID(5),
            ))
        }
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertNil(store.state.path[id: 2, case: \.editor])
    }

    func testCreationSaveRefreshesThenShowsDetailOnFinished() async throws {
        var creation = CustomFoodCreate.State(
            entry: .editor, accountID: accountID, generation: generation, today: date,
            logContext: context, presentationID: UUID(200),
        )
        creation.editor?.savedFoodID = "food-1"
        var initialState = Library.State(
            accountID: accountID, generation: generation, logContext: context,
            today: date, presentationID: presentationID,
        )
        initialState.phase = .loaded
        initialState.path.append(.creation(creation))
        let creationID = try XCTUnwrap(initialState.path.ids.first)
        let store = TestStore(initialState: initialState) { Library() } withDependencies: {
            $0.libraryClient = .init(
                list: { _ in [] },
                customFood: { _, _ in LibraryTestFixtures.food(id: "food-1") },
                delete: { _, _ in },
            )
            $0.uuid = .incrementing
        }

        await store.send(.path(.element(id: creationID, action: .creation(.delegate(.foodSaved(
            id: "food-1", generation: generation, presentationID: UUID(200),
        ))))))
        await store.receive(.refresh) { $0.loadRequestID = UUID(0) }
        await store.receive(.loadCompleted(
            requestID: UUID(0), context: requestContext, result: .success([]),
        ))
        // `.foodSaved` alone must not change the path: `.finished` is queued.
        XCTAssertNotNil(store.state.path[id: creationID, case: \.creation])

        await store.send(.path(.element(id: creationID, action: .creation(.delegate(.finished(
            generation: generation, presentationID: UUID(200),
        )))))) {
            $0.path.removeAll()
            $0.path.append(.detail(CustomFoodShow.State(
                foodID: "food-1", accountID: self.accountID, generation: self.generation,
                presentationID: UUID(1),
            )))
        }
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertNotEqual(store.state.path.ids.first, creationID)
        XCTAssertEqual(store.state.selectedFoodID, "food-1")
    }

    func testReselectingOpenFoodDoesNothing() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let store = makeStore(client: .init(
            list: { _ in [food] }, customFood: { _, _ in food }, delete: { _, _ in },
        ))
        try await openAndLoadDetail(store, food: food)

        await store.send(.openDetail(id: food.id))
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(store.state.path.ids.first, 0)
        XCTAssertEqual(store.state.path[id: 0, case: \.detail]?.phase, .loaded(food))
    }

    func testSelectingSecondFoodReplacesDetailWithNewElement() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")
        let store = makeStore(client: .init(
            list: { _ in [food] }, customFood: { _, _ in food }, delete: { _, _ in },
        ))
        try await openAndLoadDetail(store, food: food)

        await store.send(.openDetail(id: "food-2")) {
            $0.path[id: 0] = nil
            $0.path[id: 1] = .detail(CustomFoodShow.State(
                foodID: "food-2", accountID: self.accountID, generation: self.generation,
                presentationID: UUID(2),
            ))
        }
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(store.state.path.ids.first, 1)
        XCTAssertEqual(store.state.path[id: 1, case: \.detail]?.foodID, "food-2")
    }

    func testAssistantDraftAsksBeforeReplacement() async {
        let store = makeStore(client: .init(
            list: { _ in [] },
            customFood: { _, _ in LibraryTestFixtures.food(id: "food-9") },
            delete: { _, _ in },
        ))
        await store.send(.openCreation(entry: .assistant(purpose: .customFood))) {
            $0.path[id: 0] = .creation(CustomFoodCreate.State(
                entry: .assistant(purpose: .customFood), accountID: self.accountID,
                generation: self.generation, today: self.date, logContext: self.context,
                presentationID: UUID(0),
            ))
        }
        await store.send(.path(.element(
            id: 0, action: .creation(.assistant(.assistant(.composerChanged("rice")))),
        ))) {
            if var creation = $0.path[id: 0, case: \.creation] {
                creation.assistant?.assistant.composerText = "rice"
                $0.path[id: 0] = .creation(creation)
            }
        }

        await store.send(.openDetail(id: "food-9")) {
            $0.pendingOpen = .detail(id: "food-9")
        }
        XCTAssertEqual(
            store.state.path[id: 0, case: \.creation]?.assistant?.assistant.composerText, "rice",
        )

        await store.send(.cancelPendingOpen) { $0.pendingOpen = nil }
        XCTAssertEqual(
            store.state.path[id: 0, case: \.creation]?.assistant?.assistant.composerText, "rice",
        )

        await store.send(.openDetail(id: "food-9")) {
            $0.pendingOpen = .detail(id: "food-9")
        }
        await store.send(.confirmPendingOpen) {
            $0.pendingOpen = nil
            $0.path[id: 0] = nil
            $0.path[id: 1] = .detail(CustomFoodShow.State(
                foodID: "food-9", accountID: self.accountID, generation: self.generation,
                presentationID: UUID(1),
            ))
        }
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(store.state.path[id: 1, case: \.detail]?.foodID, "food-9")
    }

    func testPopIsRefusedWhileDeletingOrSaving() async throws {
        let food = LibraryTestFixtures.food(id: "food-1")

        let deleteGate = LibraryDeleteGate()
        let deletingStore = makeStore(client: .init(
            list: { _ in [] },
            customFood: { _, _ in food },
            delete: { _, _ in
                await deleteGate.markEntered()
                await deleteGate.wait()
            },
        ))
        try await openAndLoadDetail(deletingStore, food: food)
        let detailContext = RequestContext(
            accountID: accountID, generation: generation, presentationID: UUID(0),
        )
        await deletingStore.send(.path(.element(id: 0, action: .detail(.delete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .confirming
        }
        await deletingStore.send(.path(.element(id: 0, action: .detail(.confirmDelete)))) {
            $0.path[id: 0, case: \.detail]?.deletePhase = .deleting
            $0.path[id: 0, case: \.detail]?.deleteRequestID = UUID(2)
        }
        await deleteGate.entered()
        await deletingStore.send(.path(.popFrom(id: 0)))
        XCTAssertTrue(deletingStore.state.path[id: 0, case: \.detail]?.isDeleting ?? false)
        await deleteGate.release()
        await deletingStore.receive(.path(.element(id: 0, action: .detail(.deleteCompleted(
            requestID: UUID(2), context: detailContext, generation: generation,
            result: .success(LibraryDeleteSucceeded()),
        ))))) {
            $0.path[id: 0, case: \.detail]?.deleteRequestID = nil
        }
        await deletingStore.receive(.path(.element(
            id: 0, action: .detail(.delegate(.deleted(id: food.id, generation: generation))),
        ))) {
            $0.path.removeAll()
        }
        await deletingStore.receive(.delegate(.deleted(id: food.id, generation: generation)))

        let (gate, release) = AsyncStream<Void>.makeStream()
        let savingStore = makeStore(client: .init(
            list: { _ in [food] }, customFood: { _, _ in food }, delete: { _, _ in },
        ))
        savingStore.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions }, customFood: { _, _ in food },
            create: { _, _ in XCTFail("No create"); return "wrong" },
            update: { _, id, _ in
                for await _ in gate {
                    break
                }
                return id
            },
        )
        // The deleting store above appended #0; this store continues at #1.
        try await openEditor(savingStore, food: food, detailID: 1, editorID: 2)
        await savingStore.send(.path(.element(id: 2, action: .editor(.submit)))) {
            $0.path[id: 2, case: \.editor]?.isSaving = true
            $0.path[id: 2, case: \.editor]?.hasAttemptedSubmit = true
            $0.path[id: 2, case: \.editor]?.saveRequestID = UUID(4)
        }
        await savingStore.send(.path(.popFrom(id: 2)))
        await savingStore.send(.path(.popFrom(id: 1)))
        XCTAssertEqual(savingStore.state.path.count, 2)
        XCTAssertTrue(savingStore.state.path[id: 2, case: \.editor]?.isSaving ?? false)
        release.finish()
        try await savingStore.receive(.path(.element(id: 2, action: .editor(.saveCompleted(
            requestID: UUID(4),
            context: XCTUnwrap(savingStore.state.path[id: 2, case: \.editor]?.requestContext),
            generation: generation, result: .success(food.id),
        ))))) {
            $0.path[id: 2, case: \.editor]?.isSaving = false
            $0.path[id: 2, case: \.editor]?.saveRequestID = nil
            $0.path[id: 2, case: \.editor]?.savedFoodID = food.id
            $0.path[id: 2, case: \.editor]?.isDirty = false
        }
        await savingStore.receive(.path(.element(id: 2, action: .editor(.delegate(.saved(
            id: food.id, generation: generation, presentationID: UUID(2),
        )))))) {
            $0.path[id: 1] = nil
            $0.path[id: 2] = nil
            $0.path[id: 3] = .detail(CustomFoodShow.State(
                foodID: food.id, accountID: self.accountID, generation: self.generation,
                presentationID: UUID(5),
            ))
        }
        await savingStore.receive(.refresh) { $0.loadRequestID = UUID(6) }
        await receiveLoad(savingStore, requestID: UUID(6), foods: [food])
    }

    func testCreationAssistantReviewSubmitSavesThenShowsDetail() async throws {
        let created = LibraryTestFixtures.food(id: "food-ai", name: "Millet")
        var editor = FoodEditor.State(
            mode: .create, accountID: accountID, generation: generation,
            presentationID: UUID(200), isAssistantReview: true,
        )
        editor.loadPhase = .loaded
        editor.name = "Millet"
        editor.defaultQuantity = "100"
        editor.defaultUnit = "g"
        editor.nutrientEditor = .init(
            definitions: LibraryTestFixtures.definitions, initial: created.nutrientsPer100g,
        )
        var creation = CustomFoodCreate.State(
            entry: .assistant(purpose: .customFood), accountID: accountID, generation: generation,
            today: date, logContext: context, presentationID: UUID(200),
        )
        creation.editor = editor
        creation.isReviewPresented = true
        var initialState = Library.State(
            accountID: accountID, generation: generation, logContext: context,
            today: date, presentationID: presentationID,
        )
        initialState.phase = .loaded
        initialState.path.append(.creation(creation))
        let creationID = try XCTUnwrap(initialState.path.ids.first)

        let creates = LockIsolated(0)
        let lists = LockIsolated(0)
        let store = TestStore(initialState: initialState) { Library() } withDependencies: {
            $0.libraryClient = .init(
                list: { _ in lists.withValue { $0 += 1 }; return [created] },
                customFood: { _, _ in created },
                delete: { _, _ in },
            )
            $0.uuid = .incrementing
        }
        store.dependencies.customFoodEditorClient = .init(
            definitions: { _ in LibraryTestFixtures.definitions },
            customFood: { _, _ in created },
            create: { _, _ in creates.withValue { $0 += 1 }; return created.id },
            update: { _, _, _ in XCTFail("No update"); return "wrong" },
        )

        let editorContext = try XCTUnwrap(store.state.path[id: creationID, case: \.creation]?.editor?.requestContext)
        await store.send(.path(.element(id: creationID, action: .creation(.editor(.submit))))) {
            $0.path[id: creationID, case: \.creation]?.editor?.hasAttemptedSubmit = true
            $0.path[id: creationID, case: \.creation]?.editor?.isSaving = true
            $0.path[id: creationID, case: \.creation]?.editor?.saveRequestID = UUID(0)
        }
        await store.receive(.path(.element(id: creationID, action: .creation(.editor(.saveCompleted(
            requestID: UUID(0), context: editorContext, generation: generation, result: .success(created.id),
        )))))) {
            $0.path[id: creationID, case: \.creation]?.editor?.saveRequestID = nil
            $0.path[id: creationID, case: \.creation]?.editor?.isSaving = false
            $0.path[id: creationID, case: \.creation]?.editor?.savedFoodID = created.id
            $0.path[id: creationID, case: \.creation]?.editor?.isDirty = false
        }
        await store.receive(.path(.element(id: creationID, action: .creation(.editor(.delegate(.saved(
            id: created.id, generation: generation, presentationID: UUID(200),
        )))))))
        await store.receive(.path(.element(id: creationID, action: .creation(.delegate(.foodSaved(
            id: created.id, generation: generation, presentationID: UUID(200),
        ))))))
        await store.receive(.path(.element(id: creationID, action: .creation(.delegate(.finished(
            generation: generation, presentationID: UUID(200),
        )))))) {
            $0.path.removeAll()
            $0.path[id: 1] = .detail(CustomFoodShow.State(
                foodID: created.id, accountID: self.accountID, generation: self.generation,
                presentationID: UUID(1),
            ))
        }
        await store.receive(.refresh) { $0.loadRequestID = UUID(2) }
        await store.receive(.loadCompleted(
            requestID: UUID(2), context: requestContext, result: .success([created]),
        )) {
            $0.foods = [created]
            $0.phase = .loaded
            $0.loadRequestID = UUID(2)
        }
        XCTAssertEqual(creates.value, 1)
        XCTAssertEqual(lists.value, 1)
        XCTAssertEqual(store.state.path.count, 1)
        XCTAssertEqual(store.state.selectedFoodID, created.id)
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
