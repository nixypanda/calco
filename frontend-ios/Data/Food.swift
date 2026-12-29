import Foundation

public enum SearchScope: String, Codable, CaseIterable, Sendable {
    case all
    case history
    case custom
}

public struct ProductUnit: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let code: String
    public let name: String
    public let kind: String

    public init(code: String, name: String, kind: String) {
        self.code = code
        self.name = name
        self.kind = kind
    }

    public var id: String {
        code
    }
}

struct ProductUnitListResponse: Codable, Equatable, Sendable {
    let items: [ProductUnit]
}

public struct ProductServing: Codable, Equatable, Hashable, Sendable {
    public let unit: String
    public let gramsPerUnit: String

    private enum CodingKeys: String, CodingKey {
        case unit
        case gramsPerUnit = "grams_per_unit"
    }
}

public struct ProductNutrient: Codable, Equatable, Hashable, Sendable {
    public let code: String
    public let amountPer100g: String
    public let unit: String
    public let source: String?
    public let confidence: String?

    private enum CodingKeys: String, CodingKey {
        case code
        case amountPer100g = "amount_per_100g"
        case unit
        case source
        case confidence
    }
}

public struct ProductNutritionSummary: Codable, Equatable, Hashable, Sendable {
    public let per100g: NutritionSummary

    private enum CodingKeys: String, CodingKey {
        case per100g = "per_100g"
    }
}

public struct ProductDetail: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let source: String
    public let sourceID: String?
    public let visibility: String
    public let barcode: String?
    public let name: String
    public let brand: String?
    public let categories: [String]
    public let defaultQuantity: String?
    public let defaultUnit: String?
    public let nutritionSummary: ProductNutritionSummary
    public let nutrients: [ProductNutrient]
    public let servings: [ProductServing]
    public let allowedUnits: [ProductUnit]
    public let sourceURL: String?
    public let updatedAt: String?

    public var nutrientsPer100g: [NutrientAmountValue] {
        nutrients.map { nutrient in
            NutrientAmountValue(
                code: nutrient.code,
                amount: nutrient.amountPer100g,
                unit: nutrient.unit,
            )
        }
    }

    public var defaultLogQuantity: NutritionQuantity {
        if let amount = defaultQuantity, let unit = defaultUnit {
            return NutritionQuantity(amount: amount, unit: unit)
        }
        if let serving = servings.first {
            return NutritionQuantity(amount: "1", unit: serving.unit)
        }
        return NutritionQuantity(amount: "100", unit: "g")
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case source
        case sourceID = "source_id"
        case visibility
        case barcode
        case name
        case brand
        case categories
        case defaultQuantity = "default_quantity"
        case defaultUnit = "default_unit"
        case nutritionSummary = "nutrition_summary"
        case nutrients
        case servings
        case allowedUnits = "allowed_units"
        case sourceURL = "source_url"
        case updatedAt = "updated_at"
    }
}

public struct FoodSearchItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let source: String
    public let sourceID: String?
    public let barcode: String?
    public let name: String
    public let brand: String?
    public let categories: [String]
    public let nutritionSummary: ProductNutritionSummary

    private enum CodingKeys: String, CodingKey {
        case id
        case source
        case sourceID = "source_id"
        case barcode
        case name
        case brand
        case categories
        case nutritionSummary = "nutrition_summary"
    }
}

struct FoodSearchResponse: Codable, Equatable, Sendable {
    let items: [FoodSearchItem]
}
