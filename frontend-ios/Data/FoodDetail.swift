import Foundation

public enum FoodDetailLoadState: Equatable, Sendable {
    case loading
    case loaded
    case failed(String)
}

public enum FoodDetailSubmitState: Equatable, Sendable {
    case idle
    case submitting
    case failed(String)
    case succeeded
}

public struct FoodUnit: Equatable, Hashable, Identifiable, Sendable {
    public let code: String
    public let name: String
    public let kind: String

    public init(code: String, name: String, kind: String = "unit") {
        self.code = code
        self.name = name
        self.kind = kind
    }

    public var id: String {
        code
    }
}

public struct FoodServing: Equatable, Hashable, Sendable {
    public let unit: String
    public let gramsPerUnit: String

    public init(unit: String, gramsPerUnit: String) {
        self.unit = unit
        self.gramsPerUnit = gramsPerUnit
    }
}

public struct FoodNutrient: Equatable, Hashable, Sendable {
    public let code: String
    public let amountPer100g: String
    public let unit: String

    public init(code: String, amountPer100g: String, unit: String) {
        self.code = code
        self.amountPer100g = amountPer100g
        self.unit = unit
    }
}

public struct FoodDetail: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let brand: String?
    public let categories: [String]
    public let defaultQuantity: String?
    public let defaultUnit: String?
    public let nutrients: [FoodNutrient]
    public let servings: [FoodServing]
    public let allowedUnits: [FoodUnit]

    public init(
        id: String,
        name: String,
        brand: String? = nil,
        categories: [String] = [],
        defaultQuantity: String? = nil,
        defaultUnit: String? = nil,
        nutrients: [FoodNutrient] = [],
        servings: [FoodServing] = [],
        allowedUnits: [FoodUnit] = [],
    ) {
        self.id = id
        self.name = name
        self.brand = brand
        self.categories = categories
        self.defaultQuantity = defaultQuantity
        self.defaultUnit = defaultUnit
        self.nutrients = nutrients
        self.servings = servings
        self.allowedUnits = allowedUnits
    }

    public var defaultLogQuantity: (amount: String, unit: String) {
        if let amount = defaultQuantity, let unit = defaultUnit {
            return (amount, unit)
        }
        if let serving = servings.first {
            return ("1", serving.unit)
        }
        return ("100", "g")
    }
}

public struct NutrientAmount: Equatable, Sendable {
    public let code: String
    public let amount: String
    public let unit: String
}

public struct FoodLogCreateRequest: Equatable, Sendable {
    public let date: LocalDiaryDate
    public let timeZone: String?
    public let mealSlot: MealSlot?
    public let foodID: String
    public let amount: String
    public let unit: String
    public let notes: String?
    /// Stable identifier for retrying the same logical create. Reuse it only
    /// while every other field is unchanged.
    public let idempotencyKey: String?
    /// Exact encoded body for the request. When set, the adapter sends these
    /// bytes without re-encoding.
    public let encodedBody: Data?
    public let baseURLString: String?

    public init(
        date: LocalDiaryDate,
        timeZone: String? = nil,
        mealSlot: MealSlot? = nil,
        foodID: String,
        amount: String,
        unit: String,
        notes: String? = nil,
        idempotencyKey: String? = nil,
        encodedBody: Data? = nil,
        baseURLString: String? = nil,
    ) {
        self.date = date
        self.timeZone = timeZone
        self.mealSlot = mealSlot
        self.foodID = foodID
        self.amount = amount
        self.unit = unit
        self.notes = notes
        self.idempotencyKey = idempotencyKey
        self.encodedBody = encodedBody
        self.baseURLString = baseURLString
    }

    public func withEncodedBody(_ body: Data) -> FoodLogCreateRequest {
        FoodLogCreateRequest(
            date: date,
            timeZone: timeZone,
            mealSlot: mealSlot,
            foodID: foodID,
            amount: amount,
            unit: unit,
            notes: notes,
            idempotencyKey: idempotencyKey,
            encodedBody: body,
            baseURLString: baseURLString,
        )
    }
}

public struct CreatedFoodLog: Equatable, Sendable {
    public let log: FoodLog
    public let id: String?
    public let date: LocalDiaryDate
    public let mealSlot: MealSlot?
    /// True when the server replayed an existing log with HTTP 200.
    public let replayed: Bool

    public init(
        log: FoodLog,
        id: String? = nil,
        date: LocalDiaryDate,
        mealSlot: MealSlot? = nil,
        replayed: Bool = false,
    ) {
        self.log = log
        self.id = id
        self.date = date
        self.mealSlot = mealSlot
        self.replayed = replayed
    }
}

enum FoodDetailServiceError: Error, Equatable, Sendable {
    case unauthorized
    case failed(String)
    case uncertain(String)
    /// The server rejected the idempotency key with a different request.
    case conflict(String)
    case rateLimited(retryAfterSeconds: Int?)
    /// A read that never reached the server. Writes stay `uncertain`.
    case unreachable
}

func sourceUnits(food: FoodDetail?, units: [FoodUnit]) -> [FoodUnit] {
    guard let food else { return units }
    return food.allowedUnits.isEmpty ? units : food.allowedUnits
}

func positiveAmount(_ raw: String) -> Double? {
    guard let value = CatalogDecimal.parseNonNegative(raw), value > 0 else { return nil }
    return NSDecimalNumber(decimal: value).doubleValue
}

private let gramsPerMassUnit = ["g": 1, "kg": 1000, "mg": 0.001, "ug": 0.000001]

func servingGrams(amount: String, unit: String, servings: [FoodServing]) -> Double? {
    guard let amountValue = positiveAmount(amount) else { return nil }
    if let gramsPerUnit = gramsPerMassUnit[unit] {
        return amountValue * gramsPerUnit
    }
    guard let serving = servings.first(where: { $0.unit == unit }),
          let gramsPerUnit = positiveAmount(serving.gramsPerUnit)
    else {
        return nil
    }
    return amountValue * gramsPerUnit
}

func makeNutritionPreview(for food: FoodDetail, amount: String, unit: String) -> [NutrientAmount]? {
    guard let grams = servingGrams(amount: amount, unit: unit, servings: food.servings) else {
        return nil
    }
    let factor = grams / 100.0
    return food.nutrients.map { nutrient in
        NutrientAmount(
            code: nutrient.code,
            amount: String((Double(nutrient.amountPer100g) ?? 0) * factor),
            unit: nutrient.unit,
        )
    }
}

/// Nutrition for an edited log, or `nil` when it can't be known for this
/// quantity. An unedited log keeps the saved figures. Any edit, even to the
/// notes, makes the server recalculate from the food's current nutrition.
func makeEditedLogNutrition(
    saved: (quantity: NutritionQuantity, nutrients: [NutrientAmountValue]),
    food: FoodDetail?,
    amount: String,
    unit: String,
    isEdited: Bool,
) -> [NutrientAmount]? {
    if isEdited, let food {
        return makeNutritionPreview(for: food, amount: amount, unit: unit)
    }
    guard let savedAmount = positiveAmount(saved.quantity.amount),
          let currentAmount = positiveAmount(amount) else { return nil }
    let unitRatio: Double
    if unit == saved.quantity.unit {
        unitRatio = 1
    } else if let current = gramsPerMassUnit[unit], let saved = gramsPerMassUnit[saved.quantity.unit] {
        unitRatio = current / saved
    } else {
        return nil
    }
    let factor = currentAmount * unitRatio / savedAmount
    return saved.nutrients.map {
        NutrientAmount(code: $0.code, amount: String($0.amountValue * factor), unit: $0.unit)
    }
}

struct LogNutritionSummary: Equatable, Sendable {
    let energy: String?
    let protein: String?
    let carbs: String?
    let fat: String?
    let fiber: String?
    let nutrients: [NutrientAmount]

    /// A missing measurement is not a measured zero.
    var energyDisplay: String {
        energy ?? "—"
    }

    var proteinDisplay: String {
        protein ?? "—"
    }

    var carbsDisplay: String {
        carbs ?? "—"
    }

    var fatDisplay: String {
        fat ?? "—"
    }
}

func makeLogNutritionSummary(from nutrients: [NutrientAmount]?) -> LogNutritionSummary? {
    guard let nutrients, !nutrients.isEmpty else { return nil }

    func displayed(_ code: String) -> String? {
        guard let match = nutrients.first(where: {
            $0.code.caseInsensitiveCompare(code) == .orderedSame
        }) else { return nil }
        let trimmed = match.amount.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Double(trimmed), value.isFinite else { return nil }
        return DisplayNumberFormat.decimal(value)
    }

    return LogNutritionSummary(
        energy: displayed(NutrientCodes.energyKcal),
        protein: displayed(NutrientCodes.proteinG),
        carbs: displayed(NutrientCodes.carbsG),
        fat: displayed(NutrientCodes.fatG),
        fiber: displayed(NutrientCodes.fiberG),
        nutrients: nutrients,
    )
}

func logNutritionLabel(for code: String) -> String {
    switch code.uppercased() {
    case NutrientCodes.energyKcal:
        String(localized: "meals.nutrient.energy")
    case NutrientCodes.proteinG:
        String(localized: "meals.nutrient.protein")
    case NutrientCodes.carbsG:
        String(localized: "meals.nutrient.carbs")
    case NutrientCodes.fatG:
        String(localized: "meals.nutrient.fat")
    case NutrientCodes.fiberG:
        String(localized: "meals.nutrient.fiber")
    default:
        readableNutrientName(code)
    }
}

/// `VITAMIN_B12_UG` becomes `Vitamin B12`: the unit is already its own column.
private func readableNutrientName(_ code: String) -> String {
    var words = code.split(separator: "_").map(String.init)
    if words.count > 1, let last = words.last, ["G", "MG", "UG", "KCAL"].contains(last.uppercased()) {
        words.removeLast()
    }
    return words.enumerated().map { index, word in
        if word.count == 1 || word.contains(where: \.isNumber) {
            return word.uppercased()
        }
        return index == 0 ? word.capitalized : word.lowercased()
    }.joined(separator: " ")
}

public protocol FoodDetailServicing: Sendable {
    func fetchFoodDetail(id: String) async throws -> FoodDetail
    func fetchUnits() async throws -> [FoodUnit]
    func createLog(_ request: FoodLogCreateRequest) async throws -> CreatedFoodLog
    func lastUsed(
        for item: LogSubmissionItem,
        date: LocalDiaryDate,
        mealSlot: MealSlot?,
    ) async throws -> RecentLogItem?
}

func isUnauthorizedFoodDetailError(_ error: Error) -> Bool {
    if let serviceError = error as? FoodDetailServiceError, serviceError == .unauthorized {
        return true
    }
    let nsError = error as NSError
    return nsError.code == 401
}

func foodDetailErrorMessage(_ error: Error) -> String {
    if let serviceError = error as? FoodDetailServiceError {
        switch serviceError {
        case .unauthorized:
            return String(localized: "foodDetail.error.sessionExpired")
        case let .failed(message), let .uncertain(message), let .conflict(message):
            return message
        case .rateLimited:
            return String(localized: "foodDetail.error.rateLimited")
        case .unreachable:
            return String(localized: "diary.error.network")
        }
    }
    return (error as NSError).localizedDescription
}
