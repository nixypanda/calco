import Foundation

struct CalCoMealsServiceAdapter: MealsServicing {
    let client: CalCoAPIClient

    func listMeals() async throws -> [Meal] {
        do {
            return try await client.listMeals()
        } catch {
            throw Self.map(error, allowLegacyMissingComponents: true)
        }
    }

    func getMeal(id: String) async throws -> Meal {
        do {
            return try await client.getMeal(id: id)
        } catch {
            throw Self.map(error, allowLegacyMissingComponents: true)
        }
    }

    func createMeal(_ request: MealWriteRequest) async throws -> Meal {
        do {
            return try await client.createMeal(request)
        } catch {
            throw Self.map(error)
        }
    }

    func updateMeal(id: String, _ request: MealWriteRequest) async throws -> Meal {
        do {
            return try await client.updateMeal(id: id, request)
        } catch {
            throw Self.map(error)
        }
    }

    func deleteMeal(id: String) async throws {
        do {
            try await client.deleteMeal(id: id)
        } catch {
            throw Self.map(error)
        }
    }

    func mealNutrients(
        mealID: String,
        amount: String,
        unit: String,
    ) async throws -> MealNutritionResponse {
        do {
            return try await client.getMealNutrients(
                mealID: mealID,
                amount: amount,
                unit: unit,
            )
        } catch {
            throw Self.map(error, allowLegacyMissingComponents: true)
        }
    }

    func fetchUnits() async throws -> [ProductUnit] {
        do {
            return try await client.listUnits()
        } catch {
            throw Self.map(error)
        }
    }

    func searchComponentProducts(query: String) async throws -> [MealProduct] {
        do {
            let items = try await client.searchFoods(query: query, scope: .all)
            return items.map { item in
                MealProduct(
                    id: item.id,
                    name: item.name,
                    brand: item.brand,
                    categories: item.categories,
                    nutritionSummary: item.nutritionSummary.per100g,
                )
            }
        } catch {
            throw Self.map(error)
        }
    }

    func fetchComponentProduct(id: String) async throws -> MealProduct {
        do {
            let product = try await client.getFoodDetail(id: id)
            return MealProduct(
                id: product.id,
                name: product.name,
                brand: product.brand,
                categories: product.categories,
                nutritionSummary: product.nutritionSummary.per100g,
            )
        } catch {
            throw Self.map(error)
        }
    }

    func lastUsedPortion(
        forMealID mealID: String,
        date: LocalDiaryDate,
        mealSlot: MealSlot?,
    ) async throws -> NutritionQuantity? {
        do {
            let items = try await client.lastUsedItems(
                LastUsedItemsRequest(
                    fromDate: date.addingDays(-30),
                    toDate: date,
                    mealSlot: mealSlot,
                    items: [.meal(id: mealID)],
                ),
            )
            return items.first {
                $0.submissionItem == .meal(id: mealID)
            }?.quantity
        } catch {
            throw Self.map(error)
        }
    }

    static func map(
        _ error: Error,
        allowLegacyMissingComponents: Bool = false,
    ) -> MealServiceError {
        if let serviceError = error as? MealServiceError {
            return serviceError
        }
        if error is CancellationError {
            return .cancelled
        }
        guard let apiError = error as? CalCoAPIError else {
            return .server(error.localizedDescription)
        }

        switch apiError {
        case .unauthorized:
            return .unauthorized
        case .cancelled:
            return .cancelled
        case .timeout, .network:
            return .network
        case let .rateLimited(retryAfter):
            return .rateLimited(retryAfterSeconds: retryAfter)
        case let .badStatus(statusCode, payload):
            let message = Self.nonEmpty(payload.message)
                ?? String(localized: "meals.error.server")
            switch statusCode {
            case 400, 422:
                return .validation(message)
            case 403:
                return .forbidden(message)
            case 404:
                if payload.code == "missing_components" {
                    return .missingComponents(message)
                }
                // Legacy servers (pre-structured error) return code "not_found"
                // with the catalog's exact "product <uuid> not found" message.
                // Only degraded-recipe read paths may use this fallback.
                if allowLegacyMissingComponents,
                   payload.code == "not_found",
                   Self.isLegacyMissingComponentMessage(message)
                {
                    return .missingComponents(message)
                }
                return .notFound(message)
            case 409 where payload.code == "missing_components":
                return .missingComponents(message)
            case 409:
                return .conflict(message)
            case 429:
                return .rateLimited(retryAfterSeconds: nil)
            default:
                return .server(message)
            }
        case .invalidURL, .invalidResponse, .decoding, .encoding:
            return .server(String(localized: "meals.error.server"))
        }
    }

    /// Matches only the exact legacy catalog message shape emitted by old
    /// servers for a missing meal component product: "product <uuid> not found".
    /// Broad "contains product/not found" sniffing is intentionally avoided.
    private static func isLegacyMissingComponentMessage(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = trimmed.lowercased()
        guard lowercased.hasPrefix("product "), lowercased.hasSuffix(" not found") else {
            return false
        }
        let middle = trimmed.dropFirst("product ".count).dropLast(" not found".count)
        return UUID(uuidString: String(middle)) != nil
    }

    private static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
