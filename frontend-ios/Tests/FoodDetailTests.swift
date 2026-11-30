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

@MainActor
private final class DetailServiceFake: @unchecked Sendable {
    var food: FoodDetail = .init(id: "food-1", name: "Food")
    var units: [FoodUnit] = [FoodUnit(code: "g", name: "Gram")]
    var foodError: Error?
    var createError: Error?
    var lastUsed: RecentLogItem?
    var requests: [FoodLogCreateRequest] = []
    var postGate: PostGate?

    func fetch() async throws -> FoodDetail {
        if let foodError {
            throw foodError
        }
        return food
    }

    func create(_ request: FoodLogCreateRequest) async throws -> CreatedFoodLog {
        requests.append(request)
        if let postGate {
            await postGate.markEntered()
            await postGate.wait()
        }
        if let createError {
            throw createError
        }
        return CreatedFoodLog(id: "log-1", date: request.date, mealSlot: request.mealSlot)
    }
}

@MainActor
final class FoodDetailTests: XCTestCase {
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
    ) -> TestStore<FoodShow.State, FoodShow.Action> {
        let resolvedRequestID = requestID ?? loadRequestID
        let resolvedPresentationID = presentationID ?? self.presentationID
        let svc = service ?? DetailServiceFake()
        let units = svc.units
        let lastUsedItem = svc.lastUsed
        let create = createLog ?? { @Sendable _, request in try await svc.create(request) }
        return TestStore(
            initialState: FoodShow.State(
                foodID: foodID,
                date: date,
                slot: slot,
                generation: generation,
                accountID: accountID,
                presentationID: resolvedPresentationID,
                baseURL: baseURL,
            ),
        ) {
            FoodShow()
        } withDependencies: {
            $0.foodDetailClient = FoodShow.Client(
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
        _ store: TestStore<FoodShow.State, FoodShow.Action>,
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
        await store.receive(.loadCompleted(
            requestID: expectedRequestID,
            context: context,
            result: .success(FoodShow.LoadPayload(food: service.food, units: service.units)),
        )) {
            $0.units = service.units
            let defaults = service.food.defaultLogQuantity
            $0.amount = defaults.amount
            $0.unit = defaults.unit
            if $0.mealSlot == nil {
                $0.mealSlot = slot
            }
            $0.loadedFood = service.food
            $0.load = .loaded
            $0.lastUsedRequestID = expectedRequestID
        }
        await store.receive(.lastUsedCompleted(
            requestID: expectedRequestID,
            context: context,
            result: .success(service.lastUsed),
        ))
    }

    private func sendSubmit(
        _ store: TestStore<FoodShow.State, FoodShow.Action>,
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

    func testSubmitSuccess() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1", name: "Tofu", allowedUnits: [FoodUnit(code: "g", name: "Grams")],
        )
        let (makeID, makeIDCount) = makeCounter()
        let createLogCount = LockIsolated(0)
        let capturedKeys = LockIsolated<[String]>([])
        let store = makeStore(
            slot: .dinner,
            service: service,
            requestID: loadRequestID,
            makeID: makeID,
            createLog: { _, request in
                createLogCount.withValue { $0 += 1 }
                capturedKeys.withValue { $0.append(request.idempotencyKey ?? "") }
                return CreatedFoodLog(
                    id: "log-1",
                    date: LocalDiaryDate(year: 2026, month: 11, day: 17),
                    mealSlot: .dinner,
                )
            },
        )

        await load(store, service: service, slot: .dinner)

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
            guard case .delegate(.logged) = $0 else { return false }
            return true
        } assert: {
            $0.hasPendingMutationDelivery = false
        }

        XCTAssertEqual(createLogCount.value, 1)
        XCTAssertEqual(capturedKeys.value, ["key-1"])
        XCTAssertEqual(makeIDCount.value, 1)
        XCTAssertNil(store.state.idempotencyKey)
        XCTAssertEqual(store.state.submit, .succeeded)
    }

    func testSubmitFailureKeepsFormAndKey() async {
        let service = DetailServiceFake()
        let (makeID, _) = makeCounter()
        let capturedKeys = LockIsolated<[String]>([])
        let store = makeStore(
            slot: .lunch,
            service: service,
            requestID: loadRequestID,
            makeID: makeID,
            createLog: { _, request in
                capturedKeys.withValue { $0.append(request.idempotencyKey ?? "") }
                throw FoodDetailServiceError.failed("Network down")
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
        await store.send(.notesChanged("note")) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.notes = "note"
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

        XCTAssertEqual(store.state.submit, .failed("Network down"))
        XCTAssertEqual(store.state.amount, "150")
        XCTAssertEqual(store.state.unit, service.food.defaultLogQuantity.unit)
        XCTAssertEqual(store.state.notes, "note")
        XCTAssertEqual(store.state.mealSlot, .lunch)
        XCTAssertEqual(store.state.idempotencyKey, "key-1")
        XCTAssertEqual(capturedKeys.value, ["key-1"])
    }

    func testRetryAfterFailureReusesKey() async {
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

        await store.send(.submit) {
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = self.loadRequestID
        }
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed("Network down")
        }

        XCTAssertEqual(createLogCount.value, 2)
        XCTAssertEqual(capturedKeys.value, ["key-1", "key-1"])
        XCTAssertEqual(makeIDCount.value, 1)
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
                return CreatedFoodLog(id: "log-1", date: request.date)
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

    func testAmountValidationBlocksSubmit() async {
        let service = DetailServiceFake()
        let store = makeStore(service: service)
        await load(store, service: service)
        await store.send(.amountChanged("   ")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "   "
        }
        let message = validateLogAmount("   ")?.message ?? ""
        await store.send(.submit) {
            $0.submit = .failed(message)
        }
        XCTAssertEqual(store.state.submit, .failed(message))
        XCTAssertTrue(service.requests.isEmpty, "Invalid amount must never reach the service")
    }

    func testSubmitSuccessCallsCallbackWithContext() async throws {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1", name: "Tofu", allowedUnits: [FoodUnit(code: "g", name: "Grams")],
        )
        let requestID = loadRequestID
        let store = makeStore(slot: .dinner, service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)

        await store.send(.amountChanged("100")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "100"
        }
        await store.send(.notesChanged("note")) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.notes = "note"
        }
        await sendSubmit(store, requestID: requestID, key: "key-1")
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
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
            guard case .delegate(.logged) = $0 else { return false }
            return true
        } assert: {
            $0.hasPendingMutationDelivery = false
        }

        XCTAssertEqual(service.requests.count, 1)
        let request = try XCTUnwrap(service.requests.first)
        XCTAssertEqual(request.foodID, "food-1")
        XCTAssertEqual(request.date, date)
        XCTAssertEqual(request.mealSlot, .dinner)
        XCTAssertEqual(request.timeZone, "America/New_York")
        XCTAssertEqual(request.amount, "100")
        XCTAssertEqual(request.unit, "g")
        XCTAssertEqual(request.notes, "note")
        XCTAssertTrue(store.state.didSubmitSuccessfully)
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

    func testSubmitFailureIsExposedForDisplay() async {
        let service = DetailServiceFake()
        service.createError = FoodDetailServiceError.failed("Network down")
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)
        await sendSubmit(store, requestID: requestID, key: "key-1")
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed("Network down")
        }
        XCTAssertEqual(store.state.submit, .failed("Network down"))
        XCTAssertEqual(store.state.submitErrorMessage, "Network down")
        XCTAssertFalse(store.state.isSubmitting)
        XCTAssertNil(store.state.lastSubmissionSuccess)
    }

    func testSubmitFailureClearsWhenFieldEdited() async {
        let service = DetailServiceFake()
        service.createError = FoodDetailServiceError.failed("Try later")
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)
        await sendSubmit(store, requestID: requestID, key: "key-1")
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed("Try later")
        }
        XCTAssertNotNil(store.state.submitErrorMessage)
        await store.send(.amountChanged("11")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "11"
        }
        XCTAssertEqual(store.state.submit, .idle)
        XCTAssertNil(store.state.submitErrorMessage)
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

    func testSubmitIsIdempotentAfterSuccess() async {
        let service = DetailServiceFake()
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)
        await sendSubmit(store, requestID: requestID, key: "key-1")
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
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

        await store.send(.submit)
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertTrue(store.state.didSubmitSuccessfully)
    }

    func testSubmitTrimsNotes() async {
        let service = DetailServiceFake()
        let requestID = loadRequestID
        let store = makeStore(service: service, requestID: requestID, makeID: { "key-1" })
        await load(store, service: service, requestID: requestID)
        await store.send(.notesChanged("  note  ")) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.notes = "  note  "
        }
        await sendSubmit(store, requestID: requestID, key: "key-1")
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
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
        XCTAssertEqual(service.requests.first?.notes, "note")
    }

    func testEditedPayloadUsesNewIdempotencyKey() async {
        let (makeID, _) = makeCounter()
        let capturedKeys = LockIsolated<[String]>([])
        let createLogCount = LockIsolated(0)
        let service = DetailServiceFake()
        let requestID = loadRequestID
        let store = makeStore(
            service: service,
            requestID: requestID,
            makeID: makeID,
            createLog: { _, request in
                createLogCount.withValue { $0 += 1 }
                capturedKeys.withValue { $0.append(request.idempotencyKey ?? "") }
                if createLogCount.value == 1 {
                    throw FoodDetailServiceError.failed("Try later")
                }
                return CreatedFoodLog(id: "log-1", date: request.date, mealSlot: request.mealSlot)
            },
        )
        await load(store, service: service, requestID: requestID)

        await store.send(.submit) {
            $0.idempotencyKey = "key-1"
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = requestID
        }
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed("Try later")
        }

        await store.send(.amountChanged("11")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "11"
        }

        await store.send(.submit) {
            $0.idempotencyKey = "key-2"
            $0.hasAttemptedSubmission = true
            $0.submit = .submitting
            $0.activeWriteRequestID = requestID
        }
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                submissionID: "key-2",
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

        XCTAssertEqual(capturedKeys.value, ["key-1", "key-2"])
        XCTAssertEqual(createLogCount.value, 2)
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
