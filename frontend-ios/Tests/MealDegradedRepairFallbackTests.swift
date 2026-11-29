@testable import CalCo
import ComposableArchitecture
import XCTest

/// Regression coverage for degraded-recipe reads: when the detail/edit fetch
/// fails with a structured missing-components error, both reducers fall back to
/// the list row with the *exact* meal ID and rebuild a degraded `Meal` carrying
/// every recipe field, so the user can still inspect and repair the recipe.
@MainActor
final class MealDegradedRepairFallbackTests: XCTestCase {
    private let generation: UInt64 = 77
    private let accountID = "degraded-account"
    private let presentationID = UUID(770)
    private let date = LocalDiaryDate(year: 2026, month: 11, day: 28)
    private let mealID = "meal-degraded"

    private var context: MealsCaptureContext {
        MealsCaptureContext(
            id: presentationID, date: date, accountID: accountID,
            generation: generation, origin: .sheet,
        )
    }

    private func request(_ id: UUID) -> MealsRequestContext {
        MealsRequestContext(
            accountID: accountID, generation: generation,
            ownerID: presentationID, requestID: id,
        )
    }

    private var gram: ProductUnit {
        ProductUnit(code: "g", name: "Gram", kind: "mass")
    }

    /// A list row with a full recipe. The row is deliberately *not* flagged as
    /// degraded, so the fallback's forced `hasMissingComponents: true` is
    /// observable rather than merely copied from the list payload.
    private var degradedRow: Meal {
        Meal(
            id: mealID,
            name: "Degraded Stew",
            notes: "Sunday batch",
            totalQuantity: NutritionQuantity(amount: "500", unit: "g"),
            nutritionSummary: NutritionSummary(
                energyKcal: "640", proteinG: "28", carbsG: "61", fatG: "22",
            ),
            components: [
                MealComponent(
                    id: "component-onion",
                    item: ItemReference(itemType: .product, id: "p-onion"),
                    quantity: NutritionQuantity(amount: "100", unit: "g"),
                    nutritionSummary: NutritionSummary(energyKcal: "40", proteinG: "1"),
                    missing: true,
                    missingReason: "product_deleted",
                    name: "Onion",
                ),
            ],
            hasMissingComponents: false,
            createdAt: "2026-11-01T10:00:00Z",
            updatedAt: "2026-11-02T11:30:00Z",
        )
    }

    /// A different meal in the same list. Its presence proves the fallback
    /// selects by exact ID instead of picking an arbitrary row.
    private var decoyRow: Meal {
        Meal(
            id: "meal-other",
            name: "Wrong Stew",
            notes: "not this meal",
            totalQuantity: NutritionQuantity(amount: "1", unit: "kg"),
            nutritionSummary: NutritionSummary(energyKcal: "9"),
            components: [
                MealComponent(
                    id: "component-other",
                    item: ItemReference(itemType: .product, id: "p-other"),
                    quantity: NutritionQuantity(amount: "1", unit: "kg"),
                ),
            ],
            createdAt: "1999-01-01T00:00:00Z",
            updatedAt: "1999-01-02T00:00:00Z",
        )
    }

    private var expectedDegradedMeal: Meal {
        let row = degradedRow
        return Meal(
            id: row.id,
            name: row.name,
            notes: row.notes,
            totalQuantity: row.totalQuantity,
            nutritionSummary: row.nutritionSummary,
            components: row.components,
            hasMissingComponents: true,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
        )
    }

    private func baseline(productID: String) -> MealFormSnapshot {
        MealFormSnapshot(
            name: "Degraded Stew",
            notes: "Sunday batch",
            totalAmount: "500",
            totalUnit: "g",
            components: [
                MealComponentSnapshot(
                    productID: productID, query: "", amount: "100", unit: "g",
                ),
            ],
        )
    }

    private func makeClient(
        getMealError: (any Error & Sendable)? = nil,
        listedMeals: [Meal] = [],
        listCalls: LockIsolated<Int>? = nil,
        fetchProductError: (any Error & Sendable)? = nil,
        updateResult: Meal? = nil,
        capturedWrite: LockIsolated<MealWriteRequest?>? = nil,
    ) -> MealsClient {
        let gramUnit = gram
        let fallbackMeal = degradedRow
        return MealsClient(
            listMeals: { _ in
                listCalls?.withValue { $0 += 1 }
                return listedMeals
            },
            getMeal: { _, _ in
                if let getMealError {
                    throw getMealError
                }
                return fallbackMeal
            },
            createMeal: { _, _ in fatalError("unused") },
            updateMeal: { _, writeRequest, _ in
                capturedWrite?.withValue { $0 = writeRequest }
                return updateResult ?? fallbackMeal
            },
            deleteMeal: { _, _ in fatalError("unused") },
            mealNutrients: { _, _, _, _ in fatalError("unused") },
            fetchUnits: { _ in [gramUnit] },
            searchProducts: { _, _ in [] },
            fetchProduct: { id, _ in
                if let fetchProductError {
                    throw fetchProductError
                }
                return MealProduct(id: id, name: "Resolved")
            },
            lastUsedPortion: { _, _, _, _ in nil },
            submitDraft: { _, _ in .success([]) },
            isCurrentSession: { _, _ in true },
            debounceNanoseconds: 0,
        )
    }

    // MARK: - MealShow (detail)

    func testDetailStructuredMissingComponentsFallsBackToExactListRow() async {
        let listCalls = LockIsolated(0)
        let client = makeClient(
            // Structured 404 body code "missing_components" is surfaced by the
            // adapter as this error; the reducer owns the recovery path.
            getMealError: MealServiceError.missingComponents("broken recipe"),
            listedMeals: [decoyRow, degradedRow],
            listCalls: listCalls,
        )
        let expected = expectedDegradedMeal
        let store = TestStore(
            initialState: MealShow.State(
                context: context,
                mealID: mealID,
                initialPortion: NutritionQuantity(amount: "150", unit: "g"),
            ),
        ) {
            MealShow()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.load) {
            $0.loadToken = 1
            $0.previewToken = 1
            $0.lastUsedToken = 1
            $0.activeLoadRequestID = UUID(0)
        }
        await store.receive { action in
            guard case let .mealReceived(
                receivedContext, token, meal, units, unitsFallback,
            ) = action else { return false }
            return receivedContext == self.request(UUID(0))
                && token == 1
                && meal == expected
                && units == [self.gram]
                && !unitsFallback
        } assert: { state in
            state.activeLoadRequestID = nil
            state.units = [self.gram]
            state.loadedMeal = expected
            state.missingComponentIDs = ["p-onion"]
            state.componentNames = ["p-onion": "Onion"]
            state.portionAmount = "150"
            state.loadState = .loaded
            state.previewToken = 2
            state.previewState = .unavailable(String(localized: "meals.error.missingComponents"))
        }

        XCTAssertEqual(listCalls.value, 1)
        XCTAssertEqual(store.state.displayName, degradedRow.name)
        XCTAssertEqual(store.state.meal?.isDegraded, true)
        XCTAssertFalse(store.state.canLog, "A degraded recipe must not be loggable")
        XCTAssertEqual(
            store.state.missingComponentsMessage,
            String(localized: "meals.detail.missingComponents"),
        )

        // The degraded detail still exposes the recipe to the editor so it can
        // be repaired instead of being stranded behind a failed fetch.
        await store.send(.editTapped(expected))
        await store.receive { action in
            guard case let .delegate(
                .edit(meal, receivedContext, generation, presentationID),
            ) = action else { return false }
            return meal == expected
                && receivedContext == self.context.loggingContext()
                && generation == self.generation
                && presentationID == self.presentationID
        }
        await store.finish()
    }

    func testDetailMissingComponentsFallbackFailsWhenNoExactListRow() async {
        let listCalls = LockIsolated(0)
        let client = makeClient(
            getMealError: MealServiceError.missingComponents("broken recipe"),
            listedMeals: [decoyRow],
            listCalls: listCalls,
        )
        let store = TestStore(initialState: MealShow.State(
            context: context, mealID: mealID,
        )) {
            MealShow()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.load) {
            $0.loadToken = 1
            $0.previewToken = 1
            $0.lastUsedToken = 1
            $0.activeLoadRequestID = UUID(0)
        }
        await store.receive { action in
            guard case let .loadFailed(
                receivedContext, token, message, missingComponents,
            ) = action else { return false }
            return receivedContext == self.request(UUID(0))
                && token == 1
                && message == "broken recipe"
                && missingComponents
        } assert: { state in
            state.activeLoadRequestID = nil
            state.loadState = .failed(message: "broken recipe", missingComponents: true)
        }

        XCTAssertEqual(listCalls.value, 1, "The fallback list read must still be attempted")
        XCTAssertNil(store.state.meal)
        XCTAssertFalse(store.state.canLog)
        await store.finish()
    }

    // MARK: - MealForm (edit/repair)

    func testEditorEditMissingComponentsFallsBackToListRowAndAllowsRepair() async {
        let listCalls = LockIsolated(0)
        let capturedWrite = LockIsolated<MealWriteRequest?>(nil)
        let repaired = Meal(
            id: mealID, name: "Repaired Stew", notes: "Sunday batch",
            totalQuantity: NutritionQuantity(amount: "500", unit: "g"),
        )
        let client = makeClient(
            getMealError: MealServiceError.missingComponents("broken recipe"),
            listedMeals: [decoyRow, degradedRow],
            listCalls: listCalls,
            fetchProductError: MealServiceError.notFound("product p-onion not found"),
            updateResult: repaired,
            capturedWrite: capturedWrite,
        )
        let expected = expectedDegradedMeal
        let store = TestStore(initialState: MealForm.State(
            context: context, mode: .edit(id: mealID),
        )) {
            MealForm()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.load) {
            $0.didStartLoad = true
            $0.activeLoadRequestID = UUID(0)
            $0.loadToken = 1
        }
        await store.receive { action in
            guard case let .unitsReceived(
                receivedContext, token, units, fallback,
            ) = action else { return false }
            return receivedContext == self.request(UUID(0))
                && token == 1
                && units == [self.gram]
                && !fallback
        } assert: {
            $0.units = [self.gram]
        }
        await store.receive { action in
            guard case let .mealReceived(
                receivedContext, token, meal, units, fallback,
            ) = action else { return false }
            return receivedContext == self.request(UUID(0))
                && token == 1
                && meal == expected
                && units == [self.gram]
                && !fallback
        } assert: { state in
            state.loadState = .ready
            state.components = [
                MealComponentRow(
                    id: 1, productID: "p-onion", query: "", amount: "100",
                    unit: "g", isResolvingName: true,
                ),
            ]
            state.name = self.degradedRow.name
            state.notes = self.degradedRow.notes ?? ""
            state.totalAmount = "500"
            state.nextRowID = 2
            state.baseline = self.baseline(productID: "p-onion")
            state.resolutionTokens = [1: 1]
            state.activeLoadRequestID = nil
        }
        await store.receive { action in
            guard case let .resolveFailed(
                receivedContext, rowID, productID, token, isMissing, unauthorized,
            ) = action else { return false }
            return receivedContext == self.request(UUID(1))
                && rowID == 1
                && productID == "p-onion"
                && token == 1
                && isMissing
                && !unauthorized
        } assert: { state in
            state.components[0].isMissing = true
            state.components[0].isResolvingName = false
        }

        XCTAssertEqual(listCalls.value, 1)
        XCTAssertTrue(store.state.isReady)
        XCTAssertEqual(store.state.name, degradedRow.name)
        XCTAssertEqual(store.state.notes, degradedRow.notes ?? "")
        XCTAssertEqual(store.state.totalAmount, "500")
        XCTAssertEqual(store.state.totalUnit, "g")
        XCTAssertEqual(store.state.components.count, 1)
        XCTAssertEqual(store.state.components[0].productID, "p-onion")
        XCTAssertTrue(store.state.components[0].isMissing)
        XCTAssertFalse(store.state.hasUnsavedChanges)

        // Repair the missing component and save: the editor is a real edit
        // session over the fallback snapshot, not a dead-end error screen.
        await store.send(.selectProduct(
            rowID: 1, product: MealProduct(id: "p-beef", name: "Beef"),
        )) {
            $0.components[0].productID = "p-beef"
            $0.components[0].productName = "Beef"
            $0.components[0].query = "Beef"
            $0.components[0].isMissing = false
            $0.searchTokens = [1: 1]
            $0.resolutionTokens = [1: 2]
        }
        XCTAssertTrue(store.state.hasUnsavedChanges)
        await store.send(.save) {
            $0.saveState = .saving
            $0.pendingSaveRequestID = UUID(2)
        }
        await store.receive { action in
            guard case let .saved(meal, receivedContext) = action else { return false }
            return meal == repaired && receivedContext == self.request(UUID(2))
        } assert: { state in
            state.baseline = self.baseline(productID: "p-beef")
            state.pendingSaveRequestID = nil
        }
        await store.receive { action in
            guard case let .delegate(
                .saved(meal, generation, presentationID),
            ) = action else { return false }
            return meal == repaired
                && generation == self.generation
                && presentationID == self.presentationID
        } assert: {
            $0.saveState = .saved
        }

        XCTAssertEqual(capturedWrite.value, MealWriteRequest(
            name: degradedRow.name,
            notes: degradedRow.notes,
            totalQuantity: NutritionQuantity(amount: "500", unit: "g"),
            components: [
                MealComponentWriteRequest(
                    productID: "p-beef",
                    quantity: NutritionQuantity(amount: "100", unit: "g"),
                ),
            ],
        ))
        XCTAssertEqual(store.state.saveState, .saved)
        XCTAssertFalse(store.state.hasUnsavedChanges)
        await store.finish()
    }

    func testEditorEditMissingComponentsFallbackFailsWhenNoExactListRow() async {
        let listCalls = LockIsolated(0)
        let client = makeClient(
            getMealError: MealServiceError.missingComponents("broken recipe"),
            listedMeals: [decoyRow],
            listCalls: listCalls,
        )
        let store = TestStore(initialState: MealForm.State(
            context: context, mode: .edit(id: mealID),
        )) {
            MealForm()
        } withDependencies: {
            $0.mealsClient = client
            $0.uuid = .incrementing
        }

        await store.send(.load) {
            $0.didStartLoad = true
            $0.activeLoadRequestID = UUID(0)
            $0.loadToken = 1
        }
        await store.receive { action in
            guard case let .unitsReceived(
                receivedContext, token, units, fallback,
            ) = action else { return false }
            return receivedContext == self.request(UUID(0))
                && token == 1
                && units == [self.gram]
                && !fallback
        } assert: {
            $0.units = [self.gram]
        }
        await store.receive { action in
            guard case let .loadFailed(receivedContext, token, message) = action else {
                return false
            }
            return receivedContext == self.request(UUID(0))
                && token == 1
                && message == "broken recipe"
        } assert: {
            $0.loadState = .failed("broken recipe")
            $0.activeLoadRequestID = nil
        }

        XCTAssertEqual(listCalls.value, 1)
        XCTAssertEqual(store.state.loadState, .failed("broken recipe"))
        XCTAssertFalse(store.state.isReady)
        await store.finish()
    }
}
