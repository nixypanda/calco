@testable import CalCo
import ComposableArchitecture
import XCTest

private actor PostGate {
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

private final class DetailServiceFake: Sendable {
    private struct Storage: Sendable {
        var food: FoodDetail = .init(id: "food-1", name: "Food")
        var units: [FoodUnit] = [FoodUnit(code: "g", name: "Gram")]
        var foodError: Error?
        var createError: Error?
        var lastUsed: RecentLogItem?
        var requests: [FoodLogCreateRequest] = []
        var postGate: PostGate?
    }

    private let storage = LockIsolated(Storage())

    var food: FoodDetail {
        get { storage.withValue { $0.food } }
        set { storage.withValue { $0.food = newValue } }
    }

    var units: [FoodUnit] {
        get { storage.withValue { $0.units } }
        set { storage.withValue { $0.units = newValue } }
    }

    var foodError: Error? {
        get { storage.withValue { $0.foodError } }
        set { storage.withValue { $0.foodError = newValue } }
    }

    var createError: Error? {
        get { storage.withValue { $0.createError } }
        set { storage.withValue { $0.createError = newValue } }
    }

    var lastUsed: RecentLogItem? {
        get { storage.withValue { $0.lastUsed } }
        set { storage.withValue { $0.lastUsed = newValue } }
    }

    var requests: [FoodLogCreateRequest] {
        storage.withValue { $0.requests }
    }

    var postGate: PostGate? {
        get { storage.withValue { $0.postGate } }
        set { storage.withValue { $0.postGate = newValue } }
    }

    func fetch() async throws -> FoodDetail {
        if let foodError {
            throw foodError
        }
        return food
    }

    func create(_ request: FoodLogCreateRequest) async throws -> CreatedFoodLog {
        storage.withValue { $0.requests.append(request) }
        if let postGate {
            await postGate.markEntered()
            await postGate.wait()
        }
        if let createError {
            throw createError
        }
        let log = FoodLog(
            id: "log-1",
            logDate: request.date,
            deviceTimeZone: request.timeZone,
            mealSlot: request.mealSlot,
            item: .product(ProductLogItemSnapshot(
                id: request.foodID,
                name: food.name,
                brand: food.brand,
            )),
            quantity: NutritionQuantity(amount: request.amount, unit: request.unit),
            notes: request.notes,
        )
        return CreatedFoodLog(log: log, id: log.id, date: log.logDate, mealSlot: log.mealSlot)
    }
}

@MainActor
final class FoodLogCreateTests: XCTestCase {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let accountID = "account-a"
    private let generation: UInt64 = 42
    private let baseURL = URL(string: "https://calco.example.com")
    private let loadRequestID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let presentationID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    private var expectedContext: RequestContext {
        RequestContext(accountID: accountID, generation: generation, presentationID: presentationID)
    }

    private func food() -> FoodDetail {
        FoodDetail(id: "food-1", name: "Oats", defaultQuantity: "100", defaultUnit: "g", allowedUnits: [])
    }

    private func expectedLog(
        id: String = "log-1",
        date: LocalDiaryDate? = nil,
        deviceTimeZone: String? = "America/New_York",
        slot: MealSlot? = nil,
        foodID: String = "food-1",
        name: String = "Food",
        brand: String? = nil,
        amount: String = "100",
        unit: String = "g",
        notes: String? = nil,
        nutrients: [NutrientAmountValue] = [],
    ) -> FoodLog {
        FoodLog(
            id: id,
            logDate: date ?? self.date,
            deviceTimeZone: deviceTimeZone,
            mealSlot: slot,
            item: .product(ProductLogItemSnapshot(id: foodID, name: name, brand: brand)),
            quantity: NutritionQuantity(amount: amount, unit: unit),
            nutrients: nutrients,
            notes: notes,
        )
    }

    private func makeCounter() -> (makeID: @Sendable () -> String, count: LockIsolated<Int>) {
        let count = LockIsolated(0)
        let makeID: @Sendable () -> String = {
            count.withValue { value in
                value += 1
                return "key-\(value)"
            }
        }
        return (makeID, count)
    }

    private func makeStore(
        foodID: String = "food-1",
        slot: MealSlot? = nil,
        service: DetailServiceFake? = nil,
        requestID: UUID? = nil,
        presentationID: UUID? = nil,
        makeID: @escaping @Sendable () -> String = { "key-1" },
        createLog: (@Sendable (RequestContext, FoodLogCreateRequest) async throws -> CreatedFoodLog)? = nil,
        initialQuantity: NutritionQuantity? = nil,
        shortcuts: [NutritionQuantity] = [],
    ) -> TestStore<FoodLogCreate.State, FoodLogCreate.Action> {
        let resolvedRequestID = requestID ?? loadRequestID
        let resolvedPresentationID = presentationID ?? self.presentationID
        let svc = service ?? DetailServiceFake()
        let units = svc.units
        let lastUsedItem = svc.lastUsed
        let create = createLog ?? { @Sendable _, request in try await svc.create(request) }
        return TestStore(
            initialState: FoodLogCreate.State(
                foodID: foodID,
                date: date,
                slot: slot,
                generation: generation,
                accountID: accountID,
                presentationID: resolvedPresentationID,
                baseURL: baseURL,
                initialQuantity: initialQuantity,
                shortcuts: shortcuts,
            ),
        ) {
            FoodLogCreate()
        } withDependencies: {
            $0.foodLogCreateClient = FoodLogCreate.Client(
                fetchFood: { _, _ in try await svc.fetch() },
                fetchUnits: { _ in units },
                lastUsed: { _, _, _, _ in lastUsedItem },
                createLog: create,
                makeID: makeID,
                timeZoneIdentifier: { "America/New_York" },
            )
            $0.uuid = .constant(resolvedRequestID)
        }
    }

    private func load(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        service: DetailServiceFake,
        requestID: UUID? = nil,
        slot: MealSlot? = nil,
    ) async {
        let expectedRequestID = requestID ?? loadRequestID
        let context = expectedContext
        await store.send(.load) {
            $0.load = .loading
            $0.loadedFood = nil
            $0.lastUsedNotice = nil
            $0.quantityWasEdited = false
            $0.formWasEdited = false
            $0.hasAttemptedSubmission = false
            $0.submit = .idle
            $0.idempotencyKey = nil
            $0.loadRequestID = expectedRequestID
        }
        let initialQuantity = store.state.initialQuantity
        await store.receive(.loadCompleted(
            requestID: expectedRequestID,
            context: context,
            result: .success(FoodLogCreate.LoadPayload(food: service.food, units: service.units)),
        )) {
            $0.units = service.units
            let defaults = service.food.defaultLogQuantity
            $0.amount = initialQuantity?.amount ?? defaults.amount
            $0.unit = initialQuantity?.unit ?? defaults.unit
            if $0.mealSlot == nil {
                $0.mealSlot = slot
            }
            $0.loadedFood = service.food
            $0.load = .loaded
            if initialQuantity == nil {
                $0.lastUsedRequestID = expectedRequestID
            }
        }
        if initialQuantity == nil {
            await store.receive(.lastUsedCompleted(
                requestID: expectedRequestID,
                context: context,
                result: .success(service.lastUsed),
            ))
        }
    }

    private func sendSubmit(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        requestID: UUID,
        key: String = "key-1",
    ) async {
        await store.send(.submit) {
            $0.idempotencyKey = key
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = requestID
        }
    }

    // MARK: - Rewritten weak tests

    func testSuccessfulLogDeliversReturnedFoodLog() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1",
            name: "Tofu",
            brand: "CalCo",
            allowedUnits: [FoodUnit(code: "g", name: "Grams")],
        )
        let (makeID, makeIDCount) = makeCounter()
        let createLogCount = LockIsolated(0)
        let capturedKeys = LockIsolated<[String]>([])
        let capturedRequests = LockIsolated<[FoodLogCreateRequest]>([])
        let returnedLog = FoodLog(
            id: "log-1",
            logDate: date,
            deviceTimeZone: "America/New_York",
            mealSlot: .dinner,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Tofu", brand: "CalCo")),
            quantity: NutritionQuantity(amount: "125", unit: "g"),
            nutrients: [
                NutrientAmountValue(code: NutrientCodes.energyKcal, amount: "187.5", unit: "kcal"),
                NutrientAmountValue(code: NutrientCodes.proteinG, amount: "15", unit: "g"),
            ],
            notes: "after workout",
        )
        let store = makeStore(
            slot: .dinner,
            service: service,
            requestID: loadRequestID,
            makeID: makeID,
            createLog: { _, request in
                createLogCount.withValue { $0 += 1 }
                capturedKeys.withValue { $0.append(request.idempotencyKey ?? "") }
                capturedRequests.withValue { $0.append(request) }
                return CreatedFoodLog(
                    log: returnedLog,
                    id: returnedLog.id,
                    date: returnedLog.logDate,
                    mealSlot: returnedLog.mealSlot,
                )
            },
        )

        await load(store, service: service, slot: .dinner)
        await store.send(.amountChanged("125")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "125"
        }
        await store.send(.notesChanged("  after workout  ")) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.notes = "  after workout  "
        }

        await store.send(.submit) {
            $0.idempotencyKey = "key-1"
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = self.loadRequestID
        }

        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                log: returnedLog,
                submissionID: "key-1",
                accountID: self.accountID,
                foodID: "food-1",
                foodName: "Tofu",
                date: self.date,
                mealSlot: .dinner,
                logID: "log-1",
                replayed: false,
            )
            $0.hasPendingMutationDelivery = true
            $0.idempotencyKey = nil
        }
        await store.receive {
            guard case let .delegate(.logged(date, slot, generation, submission)) = $0 else { return false }
            return date == self.date && slot == .dinner && generation == self.generation
                && submission.log == returnedLog
        } assert: {
            $0.hasPendingMutationDelivery = false
        }

        XCTAssertEqual(createLogCount.value, 1)
        XCTAssertEqual(capturedKeys.value, ["key-1"])
        XCTAssertEqual(makeIDCount.value, 1)
        XCTAssertEqual(capturedRequests.value.first?.date, date)
        XCTAssertEqual(capturedRequests.value.first?.mealSlot, .dinner)
        XCTAssertEqual(capturedRequests.value.first?.amount, "125")
        XCTAssertEqual(capturedRequests.value.first?.unit, "g")
        XCTAssertEqual(capturedRequests.value.first?.notes, "after workout")
        XCTAssertEqual(store.state.lastSubmissionSuccess?.log, returnedLog)
        XCTAssertNil(store.state.idempotencyKey)
        XCTAssertEqual(store.state.submit, .succeeded)
    }

    func testRetryAfterFailureReusesKeyAndRetainsEditedPortion() async {
        let service = DetailServiceFake()
        service.units = [
            FoodUnit(code: "g", name: "Gram"),
            FoodUnit(code: "serving", name: "Serving"),
        ]
        let (makeID, makeIDCount) = makeCounter()
        let createLogCount = LockIsolated(0)
        let capturedKeys = LockIsolated<[String]>([])
        let capturedRequests = LockIsolated<[FoodLogCreateRequest]>([])
        let store = makeStore(
            slot: .lunch,
            service: service,
            requestID: loadRequestID,
            makeID: makeID,
            createLog: { _, request in
                let count = createLogCount.withValue { value -> Int in
                    value += 1
                    return value
                }
                capturedKeys.withValue { $0.append(request.idempotencyKey ?? "") }
                capturedRequests.withValue { $0.append(request) }
                if count == 1 {
                    throw FoodDetailServiceError.failed("Network down")
                }
                let log = FoodLog(
                    id: "log-1",
                    logDate: request.date,
                    mealSlot: request.mealSlot,
                    item: .product(ProductLogItemSnapshot(id: request.foodID, name: "Food")),
                    quantity: NutritionQuantity(amount: request.amount, unit: request.unit),
                    notes: request.notes,
                )
                return CreatedFoodLog(log: log, id: log.id, date: log.logDate, mealSlot: log.mealSlot)
            },
        )

        await load(store, service: service, slot: .lunch)
        await store.send(.amountChanged("150")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "150"
        }
        await store.send(.unitChanged("serving")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.unit = "serving"
        }
        await store.send(.mealSlotChanged(.breakfast)) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.mealSlot = .breakfast
        }
        await store.send(.notesChanged("  keep this  ")) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.notes = "  keep this  "
        }

        await store.send(.submit) {
            $0.idempotencyKey = "key-1"
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = self.loadRequestID
        }
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed("Network down")
        }
        XCTAssertEqual(store.state.amount, "150")
        XCTAssertEqual(store.state.unit, "serving")
        XCTAssertEqual(store.state.mealSlot, .breakfast)
        XCTAssertEqual(store.state.notes, "  keep this  ")
        XCTAssertEqual(store.state.submitErrorMessage, "Network down")

        await store.send(.submit) {
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = self.loadRequestID
        }
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                log: self.expectedLog(
                    deviceTimeZone: nil,
                    slot: .breakfast,
                    amount: "150",
                    unit: "serving",
                    notes: "keep this",
                ),
                submissionID: "key-1",
                accountID: self.accountID,
                foodID: "food-1",
                foodName: "Food",
                date: self.date,
                mealSlot: .breakfast,
                logID: "log-1",
                replayed: false,
            )
            $0.hasPendingMutationDelivery = true
            $0.idempotencyKey = nil
        }
        await store.receive {
            guard case let .delegate(.logged(_, _, _, submission)) = $0 else { return false }
            return submission.log == self.expectedLog(
                deviceTimeZone: nil,
                slot: .breakfast,
                amount: "150",
                unit: "serving",
                notes: "keep this",
            )
        } assert: {
            $0.hasPendingMutationDelivery = false
        }

        XCTAssertEqual(createLogCount.value, 2)
        XCTAssertEqual(capturedKeys.value, ["key-1", "key-1"])
        XCTAssertEqual(makeIDCount.value, 1)
        XCTAssertEqual(capturedRequests.value.count, 2)
        XCTAssertEqual(capturedRequests.value.map(\.amount), ["150", "150"])
        XCTAssertEqual(capturedRequests.value.map(\.unit), ["serving", "serving"])
        XCTAssertEqual(capturedRequests.value.map(\.mealSlot), [.breakfast, .breakfast])
        XCTAssertEqual(capturedRequests.value.map(\.notes), ["keep this", "keep this"])
        XCTAssertEqual(createLogCount.value, 2, "Retry must be explicit; no third call is made.")
    }

    func testEditAfterFailureUsesNewKey() async {
        let service = DetailServiceFake()
        let (makeID, makeIDCount) = makeCounter()
        let createLogCount = LockIsolated(0)
        let capturedKeys = LockIsolated<[String]>([])
        let store = makeStore(
            service: service,
            requestID: loadRequestID,
            makeID: makeID,
            createLog: { _, request in
                createLogCount.withValue { $0 += 1 }
                capturedKeys.withValue { $0.append(request.idempotencyKey ?? "") }
                throw FoodDetailServiceError.failed("Network down")
            },
        )

        await load(store, service: service)

        await store.send(.submit) {
            $0.idempotencyKey = "key-1"
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = self.loadRequestID
        }
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed("Network down")
        }

        await store.send(.amountChanged("200")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "200"
        }

        await store.send(.submit) {
            $0.idempotencyKey = "key-2"
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = self.loadRequestID
        }
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed("Network down")
        }

        XCTAssertEqual(createLogCount.value, 2)
        XCTAssertEqual(capturedKeys.value, ["key-1", "key-2"])
        XCTAssertEqual(makeIDCount.value, 2)
        XCTAssertEqual(store.state.idempotencyKey, "key-2")
    }

    func testInvalidAmountBlocksSubmit() async {
        let service = DetailServiceFake()
        let createLogCount = LockIsolated(0)
        let store = makeStore(
            service: service,
            requestID: loadRequestID,
            createLog: { _, request in
                createLogCount.withValue { $0 += 1 }
                let log = FoodLog(
                    id: "log-1",
                    logDate: request.date,
                    mealSlot: request.mealSlot,
                    item: .product(ProductLogItemSnapshot(id: request.foodID, name: "Food")),
                    quantity: NutritionQuantity(amount: request.amount, unit: request.unit),
                    notes: request.notes,
                )
                return CreatedFoodLog(log: log, id: log.id, date: log.logDate, mealSlot: log.mealSlot)
            },
        )

        await load(store, service: service)
        await store.send(.amountChanged("")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = ""
        }

        let expectedMessage = validateLogAmount("")?.message ?? ""
        await store.send(.submit) {
            $0.submit = .failed(expectedMessage)
        }

        XCTAssertEqual(store.state.submit, .failed(expectedMessage))
        XCTAssertEqual(createLogCount.value, 0)
    }

    // MARK: - Restored live tests

    func testSubmitIsDisabledUntilFoodLoadsAndWhileBusy() {
        var state = FoodLogCreate.State(
            foodID: "food-1", date: date, generation: generation, accountID: accountID,
        )
        XCTAssertFalse(state.canSubmit, "The bar must be disabled before the food loads.")

        state.load = .loaded
        state.loadedFood = FoodDetail(id: "food-1", name: "Oats")
        state.amount = "100"
        state.unit = "g"
        XCTAssertTrue(state.canSubmit)

        state.submit = .submitting
        XCTAssertFalse(state.canSubmit, "A submission must disable the bar.")

        state.submit = .succeeded
        XCTAssertFalse(state.canSubmit, "A terminal success must keep the bar disabled.")

        state.submit = .idle
        state.load = .failed("offline")
        XCTAssertFalse(state.canSubmit, "A failed load must disable the bar.")
    }

    func testValidateLogAmountRejectsInvalidValues() {
        XCTAssertNil(validateLogAmount("1"))
        XCTAssertNil(validateLogAmount("1.5"))
        XCTAssertNotNil(validateLogAmount(""))
        XCTAssertNotNil(validateLogAmount("0"))
        XCTAssertNotNil(validateLogAmount("-1"))
        XCTAssertNotNil(validateLogAmount("abc"))
        XCTAssertNotNil(validateLogAmount("1.2.3"))
        XCTAssertNotNil(validateLogAmount("NaN"))
        XCTAssertNotNil(validateLogAmount("Infinity"))
    }

    func testInitialQuantityOverridesFoodDefaultAndShortcutIsExplicit() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1",
            name: "Oats",
            defaultQuantity: "100",
            defaultUnit: "g",
            nutrients: [FoodNutrient(code: NutrientCodes.energyKcal, amountPer100g: "400", unit: "kcal")],
            servings: [FoodServing(unit: "g", gramsPerUnit: "1")],
        )
        let shortcut = NutritionQuantity(amount: "50", unit: "g")
        let (makeID, makeIDCount) = makeCounter()
        let store = makeStore(
            slot: .breakfast,
            service: service,
            requestID: loadRequestID,
            makeID: makeID,
            initialQuantity: NutritionQuantity(amount: "75", unit: "g"),
            shortcuts: [shortcut],
        )

        await load(store, service: service, slot: .breakfast)
        XCTAssertEqual(store.state.amount, "75")
        XCTAssertEqual(store.state.unit, "g")

        await store.send(.shortcutSelected(shortcut)) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "50"
            $0.unit = "g"
        }
        XCTAssertTrue(service.requests.isEmpty, "Selecting a shortcut only edits the portion.")

        await store.send(.notesChanged("  snack  ")) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.notes = "  snack  "
        }
        await store.send(.submit) {
            $0.idempotencyKey = "key-1"
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = self.loadRequestID
        }
        let log = expectedLog(
            slot: .breakfast,
            name: "Oats",
            amount: "50",
            unit: "g",
            notes: "snack",
        )
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                log: log,
                submissionID: "key-1",
                accountID: self.accountID,
                foodID: "food-1",
                foodName: "Oats",
                date: self.date,
                mealSlot: .breakfast,
                logID: "log-1",
                replayed: false,
            )
            $0.hasPendingMutationDelivery = true
            $0.idempotencyKey = nil
        }
        await store.receive {
            guard case let .delegate(.logged(_, _, _, submission)) = $0 else { return false }
            return submission.log == log
        } assert: {
            $0.hasPendingMutationDelivery = false
        }

        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(service.requests.first?.date, date)
        XCTAssertEqual(service.requests.first?.mealSlot, .breakfast)
        XCTAssertEqual(service.requests.first?.amount, "50")
        XCTAssertEqual(service.requests.first?.unit, "g")
        XCTAssertEqual(service.requests.first?.notes, "snack")
        XCTAssertEqual(service.requests.first?.idempotencyKey, "key-1")
        XCTAssertEqual(makeIDCount.value, 1)
    }

    func testLoadSuccessAppliesDefaults() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1", name: "Chicken", defaultQuantity: "2", defaultUnit: "serving",
            nutrients: [FoodNutrient(code: "ENERGY_KCAL", amountPer100g: "200", unit: "kcal")],
            servings: [FoodServing(unit: "serving", gramsPerUnit: "100")],
            allowedUnits: [FoodUnit(code: "serving", name: "Serving")],
        )
        let store = makeStore(slot: .lunch, service: service)
        await load(store, service: service, slot: .lunch)
        XCTAssertEqual(store.state.load, .loaded)
        XCTAssertEqual(store.state.food?.name, "Chicken")
        XCTAssertEqual(store.state.amount, "2")
        XCTAssertEqual(store.state.unit, "serving")
        XCTAssertEqual(store.state.mealSlot, .lunch)
        XCTAssertEqual(store.state.availableUnits.map(\.code), ["serving"])
        XCTAssertNil(store.state.lastSubmissionSuccess)
    }

    func testLoadFallsBackToFirstServing() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-2", name: "Rice", servings: [FoodServing(unit: "cup", gramsPerUnit: "180")],
        )
        service.units = [FoodUnit(code: "g", name: "Grams")]
        let store = makeStore(foodID: "food-2", service: service)
        await load(store, service: service)
        XCTAssertEqual(store.state.amount, "1")
        XCTAssertEqual(store.state.unit, "cup")
        XCTAssertEqual(store.state.availableUnits.map(\.code), ["g"])
    }

    func testLoadHalfDefaultNeverMixesFields() async {
        let quantityService = DetailServiceFake()
        quantityService.food = FoodDetail(
            id: "food-half-quantity", name: "Quantity only", defaultQuantity: "2",
            servings: [FoodServing(unit: "cup", gramsPerUnit: "200")],
        )
        let first = makeStore(foodID: "food-half-quantity", service: quantityService)
        await load(first, service: quantityService)
        XCTAssertEqual(first.state.amount, "1")
        XCTAssertEqual(first.state.unit, "cup")

        let unitService = DetailServiceFake()
        unitService.food = FoodDetail(id: "food-half-unit", name: "Unit only", defaultUnit: "serving")
        let second = makeStore(foodID: "food-half-unit", service: unitService)
        await load(second, service: unitService)
        XCTAssertEqual(second.state.amount, "100")
        XCTAssertEqual(second.state.unit, "g")
    }

    func testLoadFailure() async {
        let service = DetailServiceFake()
        service.foodError = FoodDetailServiceError.failed("boom")
        let store = makeStore(service: service)
        let requestID = loadRequestID
        let context = expectedContext
        await store.send(.load) {
            $0.load = .loading
            $0.loadedFood = nil
            $0.lastUsedNotice = nil
            $0.quantityWasEdited = false
            $0.formWasEdited = false
            $0.hasAttemptedSubmission = false
            $0.submit = .idle
            $0.idempotencyKey = nil
            $0.loadRequestID = requestID
        }
        await store.receive(.loadCompleted(
            requestID: requestID, context: context,
            result: .failure(.message("boom")),
        )) {
            $0.load = .failed("boom")
        }
        XCTAssertNil(store.state.food)
        XCTAssertEqual(store.state.load, .failed("boom"))
    }

    func testLoadUnauthorizedCallsSessionExpired() async {
        let service = DetailServiceFake()
        service.foodError = FoodDetailServiceError.unauthorized
        let store = makeStore(service: service)
        let requestID = loadRequestID
        let context = expectedContext
        await store.send(.load) {
            $0.load = .loading
            $0.loadedFood = nil
            $0.lastUsedNotice = nil
            $0.quantityWasEdited = false
            $0.formWasEdited = false
            $0.hasAttemptedSubmission = false
            $0.submit = .idle
            $0.idempotencyKey = nil
            $0.loadRequestID = requestID
        }
        await store.receive(.loadCompleted(
            requestID: requestID, context: context,
            result: .failure(.unauthorized),
        )) {
            $0.load = .failed(String(localized: "foodDetail.error.sessionExpired"))
        }
        await store.receive { guard case .delegate(.sessionExpired) = $0 else { return false }; return true }
        XCTAssertEqual(store.state.load, .failed(String(localized: "foodDetail.error.sessionExpired")))
    }

    func testSubmitUnauthorizedCallsSessionExpired() async {
        let service = DetailServiceFake()
        service.createError = FoodDetailServiceError.unauthorized
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)
        await sendSubmit(store, requestID: requestID, key: "key-1")
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed(String(localized: "foodDetail.error.sessionExpired"))
        }
        await store.receive { guard case .delegate(.sessionExpired) = $0 else { return false }; return true }
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertNil(store.state.lastSubmissionSuccess)
    }

    func testBusyRemainsLatchedBetweenSettlementAndLoggedDelegate() async {
        let service = DetailServiceFake()
        let gate = PostGate()
        service.postGate = gate
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)

        await sendSubmit(store, requestID: requestID, key: "key-1")
        await gate.entered()
        XCTAssertTrue(store.state.isBusy)

        service.postGate = nil
        await gate.release()

        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                log: self.expectedLog(),
                submissionID: "key-1",
                accountID: self.accountID,
                foodID: "food-1",
                foodName: "Food",
                date: self.date,
                mealSlot: nil,
                logID: "log-1",
                replayed: false,
            )
            $0.hasPendingMutationDelivery = true
            $0.idempotencyKey = nil
        }
        XCTAssertTrue(store.state.hasPendingMutationDelivery)
        XCTAssertTrue(store.state.isBusy)

        await store.receive {
            guard case .delegate(.logged) = $0 else { return false }
            return true
        } assert: {
            $0.hasPendingMutationDelivery = false
        }
        XCTAssertFalse(store.state.hasPendingMutationDelivery)
        XCTAssertFalse(store.state.isBusy)
    }

    func testConcurrentSubmitIsGuardedWhileInFlight() async {
        let service = DetailServiceFake()
        let gate = PostGate()
        service.postGate = gate
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)

        await sendSubmit(store, requestID: requestID, key: "key-1")
        await gate.entered()
        XCTAssertTrue(store.state.isBusy)
        XCTAssertEqual(store.state.activeWriteRequestID, requestID)

        await store.send(.submit)
        await store.send(.submit)

        service.postGate = nil
        await gate.release()

        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                log: self.expectedLog(),
                submissionID: "key-1",
                accountID: self.accountID,
                foodID: "food-1",
                foodName: "Food",
                date: self.date,
                mealSlot: nil,
                logID: "log-1",
                replayed: false,
            )
            $0.hasPendingMutationDelivery = true
            $0.idempotencyKey = nil
        }
        await store.receive {
            guard case .delegate(.logged) = $0 else { return false }
            return true
        } assert: {
            $0.hasPendingMutationDelivery = false
        }

        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(service.requests.first?.idempotencyKey, "key-1")
        XCTAssertFalse(store.state.isBusy)
        XCTAssertNil(store.state.activeWriteRequestID)
    }

    func testNutritionPreviewWhenDataSufficient() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-8", name: "Oats",
            nutrients: [FoodNutrient(code: "ENERGY_KCAL", amountPer100g: "400", unit: "kcal")],
            servings: [FoodServing(unit: "g", gramsPerUnit: "1")],
        )
        let store = makeStore(foodID: "food-8", service: service)
        await load(store, service: service)
        await store.send(.amountChanged("50")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "50"
        }
        let preview = store.state.nutritionPreview
        XCTAssertEqual(preview?.count, 1)
        XCTAssertEqual(preview?.first?.code, "ENERGY_KCAL")
        XCTAssertEqual(preview?.first?.amount, "200.0")
    }

    func testNutritionPreviewNilWhenInsufficient() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(id: "food-9", name: "Salt")
        let store = makeStore(foodID: "food-9", service: service)
        await load(store, service: service)
        await store.send(.amountChanged("abc")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "abc"
        }
        XCTAssertNil(store.state.nutritionPreview)
    }

    func testLoadWhileSubmittingIsNoOpAndSettlementApplies() async {
        let service = DetailServiceFake()
        let gate = PostGate()
        service.postGate = gate
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)

        await sendSubmit(store, requestID: requestID, key: "key-1")
        await gate.entered()

        await store.send(.load)

        service.postGate = nil
        await gate.release()

        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                log: self.expectedLog(),
                submissionID: "key-1",
                accountID: self.accountID,
                foodID: "food-1",
                foodName: "Food",
                date: self.date,
                mealSlot: nil,
                logID: "log-1",
                replayed: false,
            )
            $0.hasPendingMutationDelivery = true
            $0.idempotencyKey = nil
        }
        await store.receive {
            guard case .delegate(.logged) = $0 else { return false }
            return true
        } assert: {
            $0.hasPendingMutationDelivery = false
        }
    }
}
