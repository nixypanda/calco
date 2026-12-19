import Foundation

/// One entry of `GET /api/log-items/search`. Products reuse the food-search
/// payload; meals carry their summary.
enum LogItemSearchWireItem: Equatable, Sendable {
    case product(FoodSearchItem, lastUsed: LastUsed?)
    case meal(MealSearchResult, lastUsed: LastUsed?)
}

extension LogItemSearchWireItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case type
        case product
        case meal
        case lastUsed = "last_used"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        let lastUsed = try container.decodeIfPresent(LastUsed.self, forKey: .lastUsed)
        switch type {
        case "product":
            self = try .product(container.decode(FoodSearchItem.self, forKey: .product), lastUsed: lastUsed)
        case "meal":
            self = try .meal(container.decode(MealSearchResult.self, forKey: .meal), lastUsed: lastUsed)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown log item type \(type)",
            )
        }
    }
}

/// The API response. Unknown item types are skipped instead of failing the
/// whole page, for forward compatibility.
struct LogItemSearchResponse: Decodable, Equatable, Sendable {
    let items: [LogItemSearchWireItem]
    let nextOffset: Int?

    private enum CodingKeys: String, CodingKey {
        case items
        case nextOffset = "next_offset"
    }

    init(items: [LogItemSearchWireItem], nextOffset: Int?) {
        self.items = items
        self.nextOffset = nextOffset
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lossyItems = try container.decode([LossyDecodable<LogItemSearchWireItem>].self, forKey: .items)
        items = lossyItems.compactMap(\.value)
        nextOffset = try container.decodeIfPresent(Int.self, forKey: .nextOffset)
    }
}

extension MealSearchResult: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case componentCount = "component_count"
        case totalQuantity = "total_quantity"
        case nutritionSummary = "nutrition_summary"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        componentCount = try container.decode(Int.self, forKey: .componentCount)
        totalQuantity = try container.decodeIfPresent(NutritionQuantity.self, forKey: .totalQuantity)
        nutritionSummary = try container.decodeIfPresent(NutritionSummary.self, forKey: .nutritionSummary)
    }
}

extension LastUsed: Decodable {
    private enum CodingKeys: String, CodingKey {
        case date = "log_date"
        case quantity
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decodeLocalDiaryDate(forKey: .date)
        quantity = try container.decode(NutritionQuantity.self, forKey: .quantity)
    }
}

extension LogItemSearchPage: Decodable {
    public init(from decoder: Decoder) throws {
        self = try CalCoStoreMapping.logItemSearchPage(from: LogItemSearchResponse(from: decoder))
    }
}

/// Decodes a value if it can, and yields `nil` instead of failing the array.
struct LossyDecodable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}
