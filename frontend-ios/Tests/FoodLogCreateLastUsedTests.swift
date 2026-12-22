@testable import CalCo
import ComposableArchitecture
import XCTest

private actor LastUsedGate {
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var didEnter = false
    private var released = false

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
        if released {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters = []
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class LastUsedServiceFake: Sendable {
    struct Call: Equatable, Sendable {
        let item: LogSubmissionItem
        let date: LocalDiaryDate
        let mealSlot: MealSlot?
    }

    private struct Storage: Sendable {
        var result: Result<RecentLogItem?, Error> = .success(nil)
        var calls: [Call] = []
        var gate: LastUsedGate?
    }

    private let storage = LockIsolated(Storage())

    var result: Result<RecentLogItem?, Error> {
        get { storage.withValue { $0.result } }
        set { storage.withValue { $0.result = newValue } }
    }

    var calls: [Call] {
        storage.withValue { $0.calls }
    }

    var gate: LastUsedGate? {
        get { storage.withValue { $0.gate } }
        set { storage.withValue { $0.gate = newValue } }
    }

    func lastUsed(
        _ item: LogSubmissionItem,
        _ date: LocalDiaryDate,
        _ slot: MealSlot?,
    ) async throws -> RecentLogItem? {
        storage.withValue { $0.calls.append(Call(item: item, date: date, mealSlot: slot)) }
        if let gate {
            await gate.markEntered()
            await gate.wait()
        }
        return try result.get()
    }
}

@MainActor
final class FoodLogCreateLastUsedTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let generation: UInt64 = 42
    private let accountID = "account-a"
    private let presentationID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    private func unit(_ code: String) -> FoodUnit {
        FoodUnit(code: code, name: code)
    }

    private func recent(amount: String, unit: String) -> RecentLogItem {
        RecentLogItem(
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
            lastUsedDate: date.addingDays(-1),
            mealSlot: .lunch,
            quantity: NutritionQuantity(amount: amount, unit: unit),
        )
    }

    private func makeService() -> LastUsedServiceFake {
        let service = LastUsedServiceFake()
        service.result = .success(nil)
        return service
    }

    private func makeStore(
        service: LastUsedServiceFake,
        allowedUnits: [FoodUnit],
        slot: MealSlot? = nil,
        requestID: UUID = UUID(),
        presentationID: UUID? = nil,
        initialQuantity: NutritionQuantity? = nil,
    ) -> TestStore<FoodLogCreate.State, FoodLogCreate.Action> {
        let food = FoodDetail(
            id: "food-1", name: "Oats",
            defaultQuantity: "100", defaultUnit: "g",
            allowedUnits: allowedUnits,
        )
        let capturedDate = date
        return TestStore(
            initialState: FoodLogCreate.State(
                foodID: "food-1", date: date, slot: slot,
                generation: generation, accountID: accountID,
                presentationID: presentationID ?? self.presentationID,
                initialQuantity: initialQuantity,
            ),
        ) {
            FoodLogCreate()
        } withDependencies: {
            $0.foodLogCreateClient = FoodLogCreate.Client(
                fetchFood: { _, _ in food },
                fetchUnits: { _ in allowedUnits },
                lastUsed: { _, item, day, slot in
                    try await service.lastUsed(item, day, slot)
                },
                createLog: { _, _ in
                    let log = FoodLog(
                        id: "log-1",
                        logDate: capturedDate,
                        item: .product(ProductLogItemSnapshot(id: "food-1", name: "Oats")),
                        quantity: NutritionQuantity(amount: "100", unit: "g"),
                    )
                    return CreatedFoodLog(log: log, id: log.id, date: log.logDate)
                },
            )
            $0.uuid = .constant(requestID)
        }
    }

    private var expectedContext: RequestContext {
        RequestContext(
            accountID: accountID, generation: generation, presentationID: presentationID,
        )
    }

    private func sendLoad(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        requestID: UUID,
    ) async {
        await store.send(FoodLogCreate.Action.load) {
            $0.load = .loading
            $0.loadedFood = nil
            $0.lastUsedNotice = nil
            $0.quantityWasEdited = false
            $0.formWasEdited = false
            $0.lastUsedRequestID = nil
            $0.hasAttemptedSubmission = false
            $0.submit = .idle
            $0.loadRequestID = requestID
        }
    }

    private func receiveLoad(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        allowedUnits: [FoodUnit],
        requestID: UUID,
        slot: MealSlot? = nil,
        initialQuantity: NutritionQuantity? = nil,
    ) async throws {
        let food = FoodDetail(
            id: "food-1", name: "Oats",
            defaultQuantity: "100", defaultUnit: "g",
            allowedUnits: allowedUnits,
        )
        await store.receive(.loadCompleted(
            requestID: requestID,
            context: expectedContext,
            result: .success(FoodLogCreate.LoadPayload(food: food, units: allowedUnits)),
        )) {
            $0.units = allowedUnits
            let defaults = food.defaultLogQuantity
            $0.amount = initialQuantity?.amount ?? defaults.amount
            $0.unit = initialQuantity?.unit ?? defaults.unit
            if $0.mealSlot == nil {
                $0.mealSlot = slot
            }
            $0.loadedFood = food
            $0.load = .loaded
            if initialQuantity == nil {
                $0.lastUsedRequestID = requestID
            }
        }
    }

    private func receiveLastUsed(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        result: Result<RecentLogItem?, FoodDetailLoadFailure>,
        requestID: UUID,
        mutation: ((inout FoodLogCreate.State) -> Void)? = nil,
    ) async {
        if let mutation {
            await store.receive(.lastUsedCompleted(
                requestID: requestID, context: expectedContext, result: result,
            )) { mutation(&$0) }
        } else {
            await store.receive(.lastUsedCompleted(
                requestID: requestID, context: expectedContext, result: result,
            ))
        }
    }

    func testLastUsedPrefillsAfterFoodLoadsUnlessInitialQuantity() async throws {
        let units = [unit("g"), unit("serving")]
        let service = makeService()
        service.result = .success(recent(amount: "250", unit: "g"))
        let requestID = UUID()
        let store = makeStore(service: service, allowedUnits: units, slot: .lunch, requestID: requestID)

        await sendLoad(store, requestID: requestID)
        try await receiveLoad(store, allowedUnits: units, requestID: requestID, slot: .lunch)
        await receiveLastUsed(store, result: .success(recent(amount: "250", unit: "g")), requestID: requestID) {
            $0.amount = "250"
            $0.unit = "g"
        }

        XCTAssertEqual(store.state.load, .loaded)
        XCTAssertEqual(store.state.amount, "250")
        XCTAssertEqual(store.state.unit, "g")
        XCTAssertNil(store.state.lastUsedNotice)
        XCTAssertEqual(service.calls.map(\.item), [.product(id: "food-1")])
        XCTAssertEqual(service.calls.map(\.date), [date])
        XCTAssertEqual(service.calls.map(\.mealSlot), [.lunch])

        let skippedService = makeService()
        skippedService.result = .success(recent(amount: "250", unit: "g"))
        let initialQuantity = NutritionQuantity(amount: "2", unit: "serving")
        let skippedRequestID = UUID()
        let skipped = makeStore(
            service: skippedService,
            allowedUnits: units,
            slot: .lunch,
            requestID: skippedRequestID,
            initialQuantity: initialQuantity,
        )
        await sendLoad(skipped, requestID: skippedRequestID)
        try await receiveLoad(
            skipped, allowedUnits: units, requestID: skippedRequestID,
            slot: .lunch, initialQuantity: initialQuantity,
        )
        XCTAssertEqual(skipped.state.amount, "2")
        XCTAssertEqual(skipped.state.unit, "serving")
        XCTAssertTrue(skippedService.calls.isEmpty)
        await skipped.finish()
    }

    func testLastUsedSideEffectFailuresNeverBlockDetailOrDefaults() async throws {
        let unavailable = recent(amount: "2", unit: "cup")
        let network = URLError(.notConnectedToInternet)
        let cases: [(
            name: String,
            serviceResult: Result<RecentLogItem?, Error>,
            completion: Result<RecentLogItem?, FoodDetailLoadFailure>,
            notice: String?,
            expires: Bool,
        )] = [
            (
                "unavailable unit", .success(unavailable), .success(unavailable),
                String(localized: "foodDetail.lastUsed.unavailableUnit"), false,
            ),
            (
                "network failure", .failure(network), .failure(.message(
                    network.localizedDescription,
                    pose: .from(network),
                )),
                nil, false,
            ),
            (
                "unauthorized", .failure(FoodDetailServiceError.unauthorized), .failure(.unauthorized),
                nil, true,
            ),
        ]

        for expected in cases {
            let units = [unit("g")]
            let service = makeService()
            service.result = expected.serviceResult
            let requestID = UUID()
            let store = makeStore(service: service, allowedUnits: units, requestID: requestID)

            await sendLoad(store, requestID: requestID)
            try await receiveLoad(store, allowedUnits: units, requestID: requestID)
            if let notice = expected.notice {
                await receiveLastUsed(store, result: expected.completion, requestID: requestID) { state in
                    state.lastUsedNotice = notice
                }
            } else {
                await receiveLastUsed(store, result: expected.completion, requestID: requestID)
            }
            if expected.expires {
                await store.receive(.delegate(.sessionExpired(generation: generation)))
            }

            XCTAssertEqual(store.state.load, .loaded, expected.name)
            XCTAssertEqual(store.state.amount, "100", expected.name)
            XCTAssertEqual(store.state.unit, "g", expected.name)
            XCTAssertEqual(store.state.lastUsedNotice, expected.notice, expected.name)
            XCTAssertEqual(service.calls.count, 1, expected.name)
        }
    }

    func testHeldLastUsedResponseDoesNotOverwriteAnyUserEdit() async throws {
        let units = [unit("g"), unit("serving")]
        let gate = LastUsedGate()
        let service = makeService()
        service.gate = gate
        service.result = .success(recent(amount: "250", unit: "g"))
        let requestID = UUID()
        let store = makeStore(service: service, allowedUnits: units, requestID: requestID)

        await sendLoad(store, requestID: requestID)
        try await receiveLoad(store, allowedUnits: units, requestID: requestID)
        await gate.entered()
        XCTAssertEqual(store.state.amount, "100")

        await store.send(.amountChanged("175")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.submit = .idle
            $0.amount = "175"
        }
        await store.send(.unitChanged("serving")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.submit = .idle
            $0.unit = "serving"
        }
        await store.send(.mealSlotChanged(.dinner)) {
            $0.formWasEdited = true
            $0.submit = .idle
            $0.mealSlot = .dinner
        }
        await store.send(.notesChanged("extra sauce")) {
            $0.formWasEdited = true
            $0.submit = .idle
            $0.notes = "extra sauce"
        }
        await gate.release()
        await receiveLastUsed(store, result: .success(recent(amount: "250", unit: "g")), requestID: requestID)

        XCTAssertEqual(store.state.amount, "175")
        XCTAssertEqual(store.state.unit, "serving")
        XCTAssertEqual(store.state.mealSlot, .dinner)
        XCTAssertEqual(store.state.notes, "extra sauce")
        XCTAssertNil(store.state.lastUsedNotice)
    }
}
