@testable import CalCo
import ComposableArchitecture
import Foundation
import Testing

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
@Suite(.isolatedDependencies)
final class FoodLogCreateTests {
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 17)
    private let accountID = "account-a"
    private let generation: UInt64 = 42
    private let baseURL = URL(string: "https://calco.example.com")
    private let loadRequestID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let presentationID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    private var expectedContext: RequestContext {
        RequestContext(accountID: accountID, generation: generation, presentationID: presentationID)
    }

    private func expectedLog(
        deviceTimeZone: String? = "America/New_York",
        slot: MealSlot? = nil,
        amount: String = "100",
        unit: String = "g",
        notes: String? = nil,
    ) -> FoodLog {
        FoodLog(
            id: "log-1",
            logDate: date,
            deviceTimeZone: deviceTimeZone,
            mealSlot: slot,
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Food", brand: nil)),
            quantity: NutritionQuantity(amount: amount, unit: unit),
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
        makeID: @escaping @Sendable () -> String = { "key-1" },
        createLog: (@Sendable (RequestContext, FoodLogCreateRequest) async throws -> CreatedFoodLog)? = nil,
        initialQuantity: NutritionQuantity? = nil,
        shortcuts: [NutritionQuantity] = [],
    ) -> TestStore<FoodLogCreate.State, FoodLogCreate.Action> {
        let resolvedRequestID = requestID ?? loadRequestID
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
                presentationID: presentationID,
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

    private func sendLoad(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        requestID: UUID? = nil,
    ) async {
        let expectedRequestID = requestID ?? loadRequestID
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
            $0.lastUsedRequestID = nil
        }
    }

    private func load(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        service: DetailServiceFake,
        requestID: UUID? = nil,
        slot: MealSlot? = nil,
    ) async {
        let expectedRequestID = requestID ?? loadRequestID
        await sendLoad(store, requestID: expectedRequestID)
        let initialQuantity = store.state.initialQuantity
        await store.receive(.loadCompleted(
            requestID: expectedRequestID,
            context: expectedContext,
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
                context: expectedContext,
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

    private func receiveSuccess(
        _ store: TestStore<FoodLogCreate.State, FoodLogCreate.Action>,
        log: FoodLog,
        submissionID: String,
        slot: MealSlot? = nil,
    ) async {
        await store.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .succeeded
            $0.lastSubmissionSuccess = FoodLogSubmissionSuccess(
                log: log,
                submissionID: submissionID,
                accountID: self.accountID,
                foodID: "food-1",
                foodName: log.item.name,
                date: self.date,
                mealSlot: slot,
                logID: log.id,
                replayed: false,
            )
            $0.hasPendingMutationDelivery = true
            $0.idempotencyKey = nil
        }
        await store.receive {
            guard case let .delegate(.logged(date, deliveredSlot, generation, submission)) = $0
            else { return false }
            return date == self.date && deliveredSlot == slot && generation == self.generation
                && submission.log == log
        } assert: {
            $0.hasPendingMutationDelivery = false
        }
    }

    @Test func submitSendsEditedPortionAndForwardsAuthoritativeLog() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1",
            name: "Tofu",
            brand: "CalCo",
            allowedUnits: [FoodUnit(code: "g", name: "Grams")],
        )
        let (makeID, makeIDCount) = makeCounter()
        let requests = LockIsolated<[FoodLogCreateRequest]>([])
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
            makeID: makeID,
            createLog: { _, request in
                requests.withValue { $0.append(request) }
                return CreatedFoodLog(
                    log: returnedLog,
                    id: returnedLog.id,
                    date: returnedLog.logDate,
                    mealSlot: returnedLog.mealSlot,
                )
            },
            initialQuantity: NutritionQuantity(amount: "75", unit: "g"),
            shortcuts: [NutritionQuantity(amount: "50", unit: "g")],
        )

        await load(store, service: service, slot: .dinner)
        #expect(store.state.amount == "75")
        await store.send(.shortcutSelected(NutritionQuantity(amount: "50", unit: "g"))) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "50"
            $0.unit = "g"
        }
        await store.send(.notesChanged("  after workout  ")) {
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.notes = "  after workout  "
        }

        await sendSubmit(store, requestID: loadRequestID)
        await receiveSuccess(store, log: returnedLog, submissionID: "key-1", slot: .dinner)

        #expect(requests.value.count == 1)
        #expect(requests.value.first?.date == date)
        #expect(requests.value.first?.mealSlot == .dinner)
        #expect(requests.value.first?.amount == "50")
        #expect(requests.value.first?.unit == "g")
        #expect(requests.value.first?.notes == "after workout")
        #expect(makeIDCount.value == 1)
        #expect(store.state.lastSubmissionSuccess?.log == returnedLog)
    }

    @Test func retryReusesKeyUntilEditStartsNewSubmission() async {
        let service = DetailServiceFake()
        service.units = [
            FoodUnit(code: "g", name: "Gram"),
            FoodUnit(code: "serving", name: "Serving"),
        ]
        let (makeID, makeIDCount) = makeCounter()
        let calls = LockIsolated(0)
        let requests = LockIsolated<[FoodLogCreateRequest]>([])
        let store = makeStore(
            slot: .lunch,
            service: service,
            makeID: makeID,
            createLog: { _, request in
                let count = calls.withValue { value -> Int in
                    value += 1
                    return value
                }
                requests.withValue { $0.append(request) }
                guard count > 2 else {
                    throw FoodDetailServiceError.failed("Network down")
                }
                let log = FoodLog(
                    id: "log-1",
                    logDate: request.date,
                    mealSlot: request.mealSlot,
                    item: .product(ProductLogItemSnapshot(id: request.foodID, name: service.food.name)),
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

        for _ in 0 ..< 2 {
            await sendSubmit(store, requestID: loadRequestID)
            await store.receive(\.settled) {
                $0.activeWriteRequestID = nil
                $0.submit = .failed("Network down")
            }
        }
        #expect(store.state.submitErrorMessage == "Network down")
        #expect(requests.value.map { $0.idempotencyKey ?? "" } == ["key-1", "key-1"])
        #expect(makeIDCount.value == 1)

        await store.send(.amountChanged("200")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "200"
        }
        await sendSubmit(store, requestID: loadRequestID, key: "key-2")
        let log = expectedLog(
            deviceTimeZone: nil, slot: .breakfast, amount: "200", unit: "serving", notes: "keep this",
        )
        await receiveSuccess(store, log: log, submissionID: "key-2", slot: .breakfast)

        #expect(makeIDCount.value == 2)
        #expect(requests.value.map { $0.idempotencyKey ?? "" } == ["key-1", "key-1", "key-2"])
        #expect(requests.value.map(\.amount) == ["150", "150", "200"])
        #expect(requests.value.map(\.unit) == ["serving", "serving", "serving"])
        #expect(requests.value.map(\.mealSlot) == [.breakfast, .breakfast, .breakfast])
        #expect(requests.value.map { $0.notes ?? "" } == ["keep this", "keep this", "keep this"])
    }

    @Test func invalidAmountBlocksSubmit() async {
        for (value, isValid) in [
            ("1", true), ("1.5", true), ("1.23", true), ("1.234", true), ("33.333333", true),
            ("33.3333333", false), ("1.1234567", false),
            ("1.500", true), ("", false), ("0", false), ("-1", false),
            ("abc", false), ("1.2.3", false), ("NaN", false), ("Infinity", false),
            ("1000000", true), ("1000000.000001", false),
        ] {
            #expect((validateLogAmount(value) == nil) == isValid, Comment(rawValue: value))
        }

        #expect(validateLogAmount("1000001") == .amountTooLarge)
        #expect(validateLogAmount("0") == .amountInvalid)

        let service = DetailServiceFake()
        let store = makeStore(service: service)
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

        #expect(store.state.submitErrorMessage == expectedMessage)
        #expect(service.requests.isEmpty)
    }

    @Test func logAmountDisplayFormattingCapsTwoFractionDigitsButValidationAllowsSix() {
        // Display-only formatting rounds to two decimals; stored state keeps
        // the raw wire string and validation accepts up to six decimals.
        #expect(FocusAwareAmountText.display("33.3333333", isFocused: false) == "33.33")
        #expect(FocusAwareAmountText.display("2.50", isFocused: false) == "2.5")
        #expect(FocusAwareAmountText.display("100", isFocused: false) == "100")
        #expect(FocusAwareAmountText.display("0.005", isFocused: false) == "0.01")
        #expect(FocusAwareAmountText.display("abc", isFocused: false) == "abc")
        #expect(!hasMoreThanSixFractionDigits("1.234"))
        #expect(!hasMoreThanSixFractionDigits("1.23"))
        #expect(!hasMoreThanSixFractionDigits("1.500"))
        #expect(!hasMoreThanSixFractionDigits("33.333333"))
        #expect(hasMoreThanSixFractionDigits("33.3333333"))
        #expect(hasMoreThanSixFractionDigits("1.1234567"))
        #expect(parsePositiveLogAmount("33.333333") != nil)
        #expect(parsePositiveLogAmount("33.3333333") == nil)
        #expect(DisplayNumberFormat.decimal("33.3333333") == "33.33")
        #expect(DisplayNumberFormat.decimal("28.349523") == "28.35")
        #expect(DisplayNumberFormat.decimal("0.000001") == "0")
    }

    @Test func loadResolvesDefaultsAcrossFoodShapes() async {
        let cases: [(food: FoodDetail, units: [FoodUnit], amount: String, unit: String, available: [String])] = [
            (
                FoodDetail(
                    id: "food-1", name: "Chicken", defaultQuantity: "2", defaultUnit: "serving",
                    allowedUnits: [FoodUnit(code: "serving", name: "Serving")],
                ),
                [FoodUnit(code: "serving", name: "Serving")], "2", "serving", ["serving"],
            ),
            (
                FoodDetail(
                    id: "food-2", name: "Rice",
                    servings: [FoodServing(unit: "cup", gramsPerUnit: "180")],
                ),
                [FoodUnit(code: "g", name: "Grams")], "1", "cup", ["g"],
            ),
            (
                FoodDetail(
                    id: "food-3", name: "Quantity only", defaultQuantity: "2",
                    servings: [FoodServing(unit: "cup", gramsPerUnit: "200")],
                ),
                [FoodUnit(code: "g", name: "Grams")], "1", "cup", ["g"],
            ),
            (
                FoodDetail(id: "food-4", name: "Unit only", defaultUnit: "serving"),
                [FoodUnit(code: "g", name: "Grams")], "100", "g", ["g"],
            ),
        ]

        for expected in cases {
            let service = DetailServiceFake()
            service.food = expected.food
            service.units = expected.units
            let store = makeStore(foodID: expected.food.id, slot: .lunch, service: service)
            await load(store, service: service, slot: .lunch)

            #expect(store.state.load == .loaded)
            #expect(store.state.food?.name == expected.food.name)
            #expect(store.state.amount == expected.amount)
            #expect(store.state.unit == expected.unit)
            #expect(store.state.mealSlot == .lunch)
            #expect(store.state.availableUnits.map(\.code) == expected.available)
        }
    }

    @Test func loadAndShortcutPreserveSixDecimalAmounts() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1", name: "Food", defaultQuantity: "33.333333", defaultUnit: "g",
            allowedUnits: [FoodUnit(code: "g", name: "Grams")],
        )
        service.units = [FoodUnit(code: "g", name: "Grams")]
        let store = makeStore(service: service)
        await load(store, service: service)
        #expect(store.state.amount == "33.333333")

        await store.send(.shortcutSelected(NutritionQuantity(amount: "28.349523", unit: "g"))) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.amount = "28.349523"
            $0.unit = "g"
        }
        #expect(store.state.amount == "28.349523")
        #expect(store.state.amountValidationMessage == nil)
    }

    @Test func lastUsedPrefillPreservesSixDecimalAmount() async {
        let service = DetailServiceFake()
        service.food = FoodDetail(
            id: "food-1", name: "Food", defaultQuantity: "100", defaultUnit: "g",
            allowedUnits: [FoodUnit(code: "g", name: "Grams")],
        )
        service.units = [FoodUnit(code: "g", name: "Grams")]
        service.lastUsed = RecentLogItem(
            item: .product(ProductLogItemSnapshot(id: "food-1", name: "Food")),
            lastUsedDate: date,
            mealSlot: .lunch,
            quantity: NutritionQuantity(amount: "28.349523", unit: "g"),
        )
        let store = makeStore(service: service)
        await sendLoad(store)
        await store.receive(.loadCompleted(
            requestID: loadRequestID,
            context: expectedContext,
            result: .success(FoodLogCreate.LoadPayload(food: service.food, units: service.units)),
        )) {
            $0.units = service.units
            $0.amount = "100"
            $0.unit = "g"
            $0.loadedFood = service.food
            $0.load = .loaded
            $0.lastUsedRequestID = self.loadRequestID
        }
        await store.receive(.lastUsedCompleted(
            requestID: loadRequestID,
            context: expectedContext,
            result: .success(service.lastUsed),
        )) {
            $0.amount = "28.349523"
            $0.unit = "g"
        }
        #expect(store.state.amount == "28.349523")
        #expect(store.state.amountValidationMessage == nil)
    }

    @Test func loadAndSubmitFailuresSurfaceErrorsAndUnauthorizedExpiresSession() async {
        let messageService = DetailServiceFake()
        messageService.foodError = FoodDetailServiceError.failed("boom")
        let messageStore = makeStore(service: messageService)
        await sendLoad(messageStore)
        await messageStore.receive(.loadCompleted(
            requestID: loadRequestID, context: expectedContext,
            result: .failure(.message("boom", pose: .serverError)),
        )) {
            $0.load = .failed("boom")
            $0.loadFailureMascot = .serverError
        }
        #expect(messageStore.state.load == .failed("boom"))
        #expect(messageStore.state.food == nil)

        let sessionMessage = String(localized: "foodDetail.error.sessionExpired")
        let loadUnauthorized = DetailServiceFake()
        loadUnauthorized.foodError = FoodDetailServiceError.unauthorized
        let loadStore = makeStore(service: loadUnauthorized)
        await sendLoad(loadStore)
        await loadStore.receive(.loadCompleted(
            requestID: loadRequestID, context: expectedContext,
            result: .failure(.unauthorized),
        )) {
            $0.load = .failed(sessionMessage)
            $0.loadFailureMascot = .signedOut
        }
        await loadStore.receive(.delegate(.sessionExpired(generation: generation)))
        #expect(loadStore.state.load == .failed(sessionMessage))

        let submitService = DetailServiceFake()
        submitService.createError = FoodDetailServiceError.unauthorized
        let submitStore = makeStore(service: submitService, makeID: { "key-1" })
        await load(submitStore, service: submitService)
        await sendSubmit(submitStore, requestID: loadRequestID)
        await submitStore.receive(\.settled) {
            $0.activeWriteRequestID = nil
            $0.submit = .failed(sessionMessage)
        }
        await submitStore.receive(.delegate(.sessionExpired(generation: generation)))
        #expect(submitService.requests.count == 1)
        #expect(submitStore.state.lastSubmissionSuccess == nil)
    }

    @Test func submitGuardBlocksDoubleSubmitAndLatchesUntilDelivery() async {
        var state = FoodLogCreate.State(
            foodID: "food-1", date: date, generation: generation, accountID: accountID,
        )
        #expect(!state.canSubmit, "The bar must be disabled before the food loads.")
        state.load = .failed("offline")
        #expect(!state.canSubmit, "A failed load must disable the bar.")
        state.load = .loaded
        state.loadedFood = .init(id: "food-1", name: "Food")
        state.amount = "100"
        state.unit = "g"
        #expect(state.canSubmit)
        state.submit = .succeeded
        #expect(!state.canSubmit, "A terminal success must keep the bar disabled.")

        let service = DetailServiceFake()
        let gate = PostGate()
        service.postGate = gate
        let store = makeStore(service: service, makeID: { "key-1" })
        await load(store, service: service)

        await sendSubmit(store, requestID: loadRequestID)
        await gate.entered()
        #expect(store.state.isBusy)
        #expect(!store.state.canSubmit)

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
        #expect(store.state.hasPendingMutationDelivery)
        #expect(store.state.isBusy)

        await store.receive {
            guard case .delegate(.logged) = $0 else { return false }
            return true
        } assert: {
            $0.hasPendingMutationDelivery = false
        }
        #expect(!store.state.hasPendingMutationDelivery)
        #expect(!store.state.isBusy)
        #expect(!store.state.canSubmit)
        #expect(service.requests.count == 1)
    }

    @Test func nutritionPreviewScalesAndRequiresValidAmount() async {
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
        #expect(preview?.count == 1)
        #expect(preview?.first?.code == "ENERGY_KCAL")
        #expect(preview?.first?.amount == "200.0")

        let emptyService = DetailServiceFake()
        emptyService.food = FoodDetail(id: "food-9", name: "Salt")
        let empty = makeStore(foodID: "food-9", service: emptyService)
        await load(empty, service: emptyService)
        await empty.send(.amountChanged("abc")) {
            $0.quantityWasEdited = true
            $0.formWasEdited = true
            $0.idempotencyKey = nil
            $0.submit = .idle
            $0.amount = "abc"
        }
        #expect(empty.state.nutritionPreview == nil)
    }
}
