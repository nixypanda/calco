import Foundation

struct CalCoFoodSearchServiceAdapter: FoodSearchServicing, FoodSearchHistoryServicing {
    let client: CalCoAPIClient

    func searchLogItems(
        query: String,
        scope: SearchScopeOption,
        offset: Int,
        limit: Int,
    ) async throws -> LogItemSearchPage {
        do {
            let response = try await client.searchLogItems(
                query: query,
                scope: scope,
                offset: offset,
                limit: limit,
            )
            return CalCoStoreMapping.logItemSearchPage(from: response)
        } catch {
            throw map(error)
        }
    }

    func recentItems(
        from fromDate: LocalDiaryDate,
        to toDate: LocalDiaryDate,
        mealSlot: MealSlot?,
    ) async throws -> [RecentLogItem] {
        do {
            return try await client.recentItems(
                from: fromDate,
                to: toDate,
                mealSlot: mealSlot,
            )
        } catch {
            throw map(error)
        }
    }

    func categorySuggestions(
        query: String,
        limit: Int,
    ) async throws -> [CategorySuggestion] {
        do {
            return try await client.categorySuggestions(query: query, limit: limit)
        } catch {
            throw map(error)
        }
    }

    private func map(_ error: Error) -> Error {
        if let apiError = error as? CalCoAPIError, case .cancelled = apiError {
            return error
        }
        if isUnauthorizedFoodSearchError(error) {
            return FoodSearchServiceError.unauthorized
        }
        if let apiError = error as? CalCoAPIError {
            return apiError
        }
        return CalCoStoreMapping.foodSearchError(from: error)
    }
}
