import Foundation

public struct FoodSearchResult: Equatable, Identifiable, Sendable {
    public let id: String
    public let source: String
    public let sourceID: String?
    public let barcode: String?
    public let name: String
    public let brand: String?
    public let categories: [String]

    public init(
        id: String,
        source: String = "local",
        sourceID: String? = nil,
        barcode: String? = nil,
        name: String,
        brand: String? = nil,
        categories: [String] = [],
    ) {
        self.id = id
        self.source = source
        self.sourceID = sourceID
        self.barcode = barcode
        self.name = name
        self.brand = brand
        self.categories = categories
    }

    public var displayName: String {
        name
    }
}

public struct MealSearchResult: Equatable, Sendable {
    public let id: String
    public let name: String
    public let componentCount: Int
    public let totalQuantity: NutritionQuantity?
    public let nutritionSummary: NutritionSummary?

    public init(
        id: String,
        name: String,
        componentCount: Int,
        totalQuantity: NutritionQuantity? = nil,
        nutritionSummary: NutritionSummary? = nil,
    ) {
        self.id = id
        self.name = name
        self.componentCount = componentCount
        self.totalQuantity = totalQuantity
        self.nutritionSummary = nutritionSummary
    }
}

public struct LastUsed: Equatable, Sendable {
    public let date: LocalDiaryDate
    public let quantity: NutritionQuantity

    public init(date: LocalDiaryDate, quantity: NutritionQuantity) {
        self.date = date
        self.quantity = quantity
    }
}

public enum LogItemSearchResult: Equatable, Identifiable, Sendable {
    case product(FoodSearchResult, lastUsed: LastUsed?)
    case meal(MealSearchResult, lastUsed: LastUsed?)

    /// Namespaced, used ONLY for ForEach identity / de-dup. Never send it to the API.
    public var listID: String {
        switch self {
        case let .product(product, _): "product:\(product.id)"
        case let .meal(meal, _): "meal:\(meal.id)"
        }
    }

    public var id: String {
        listID
    }

    public var lastUsed: LastUsed? {
        switch self {
        case let .product(_, lastUsed), let .meal(_, lastUsed):
            lastUsed
        }
    }
}

public struct LogItemSearchPage: Equatable, Sendable {
    public let items: [LogItemSearchResult]
    public let nextOffset: Int?

    public init(items: [LogItemSearchResult], nextOffset: Int? = nil) {
        self.items = items
        self.nextOffset = nextOffset
    }
}

public enum SearchScopeOption: String, CaseIterable, Identifiable, Sendable {
    case all
    case history
    case myFoods = "my_foods"
    case myMeals = "my_meals"

    public var id: Self {
        self
    }

    public var title: String {
        switch self {
        case .all: String(localized: "search.scope.all")
        case .history: String(localized: "search.scope.history")
        case .myFoods: String(localized: "search.scope.myFoods")
        case .myMeals: String(localized: "search.scope.myMeals")
        }
    }

    /// Empty query lists everything (A–Z) instead of showing recents.
    public var isBrowsable: Bool {
        self == .myFoods || self == .myMeals
    }

    /// Empty query shows recents.
    public var showsRecents: Bool {
        self == .all || self == .history
    }
}

public protocol FoodSearchHistoryServicing: Sendable {
    func recentItems(
        from: LocalDiaryDate,
        to endDate: LocalDiaryDate,
        mealSlot: MealSlot?,
    ) async throws -> [RecentLogItem]
    func categorySuggestions(query: String, limit: Int) async throws -> [CategorySuggestion]
}

public extension FoodSearchHistoryServicing {
    func categorySuggestions(query _: String, limit _: Int) async throws -> [CategorySuggestion] {
        []
    }
}

public protocol FoodSearchServicing: Sendable {
    func searchLogItems(
        query: String,
        scope: SearchScopeOption,
        offset: Int,
        limit: Int,
    ) async throws -> LogItemSearchPage
}

public struct FoodSearchServiceError: Error, Equatable, Sendable {
    public let message: String
    public let cause: Cause

    public enum Cause: Equatable, Sendable {
        case unauthorized
        case unreachable
        case rateLimited
        case cancelled
        case other
    }

    public var isUnauthorized: Bool {
        cause == .unauthorized
    }

    public init(_ message: String, cause: Cause = .other) {
        self.message = message
        self.cause = cause
    }

    public static let unauthorized = FoodSearchServiceError("", cause: .unauthorized)
}

func isUnauthorizedFoodSearchError(_ error: Error) -> Bool {
    if let serviceError = error as? FoodSearchServiceError, serviceError.isUnauthorized {
        return true
    }
    if let apiError = error as? CalCoAPIError, apiError.isUnauthorized {
        return true
    }
    return false
}

func isCancelledFoodSearchError(_ error: Error) -> Bool {
    if error is CancellationError {
        return true
    }
    if let serviceError = error as? FoodSearchServiceError, serviceError.cause == .cancelled {
        return true
    }
    if let apiError = error as? CalCoAPIError, case .cancelled = apiError {
        return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
}

func foodSearchErrorMessage(_ error: Error) -> String {
    let rawMessage: String = if let serviceError = error as? FoodSearchServiceError {
        serviceError.message
    } else if let apiError = error as? CalCoAPIError,
              let message = apiError.payload?.message
    {
        message
    } else {
        String(localized: "search.error.generic")
    }
    return rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
}
