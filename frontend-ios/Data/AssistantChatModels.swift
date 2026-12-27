import Foundation

/// JSON kept as received, for fields the app must send back unchanged.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Decimal)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Decimal.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = try .object(container.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    subscript(key: String) -> JSONValue? {
        guard case let .object(fields) = self else { return nil }
        return fields[key]
    }

    var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var arrayValue: [JSONValue] {
        guard case let .array(values) = self else { return [] }
        return values
    }
}

/// Where a proposed food's values came from. `raw` goes back to the server as it came.
public struct ChatFoodSource: Codable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case web(URL)
        case user
        case estimate
    }

    let raw: JSONValue

    init(raw: JSONValue) {
        self.raw = raw
    }

    public init(from decoder: Decoder) throws {
        raw = try JSONValue(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try raw.encode(to: encoder)
    }

    public var kind: Kind {
        switch raw["kind"]?.stringValue {
        case "web":
            if let url = FoodSourceLink.url(sourceURL) {
                .web(url)
            } else {
                .estimate
            }
        case "user": .user
        default: .estimate
        }
    }

    public var sourceURL: String? {
        raw["source_url"]?.stringValue
    }

    public var warnings: [ChatFoodWarning] {
        (raw["warnings"]?.arrayValue ?? []).compactMap {
            $0.stringValue.flatMap(ChatFoodWarning.init)
        }
    }
}

public enum ChatFoodWarning: String, Equatable, Sendable {
    case nameDiffers = "name_differs"
    case ambiguousColumn = "ambiguous_column"
    case energyMismatch = "energy_mismatch"
    case convertedFromServing = "converted_from_serving"
    case basisAssumed = "basis_assumed"
    case sourcesDisagree = "sources_disagree"

    public var message: String {
        switch self {
        case .nameDiffers: String(localized: "chat.warning.nameDiffers")
        case .ambiguousColumn: String(localized: "chat.warning.ambiguousColumn")
        case .energyMismatch: String(localized: "chat.warning.energyMismatch")
        case .convertedFromServing: String(localized: "chat.warning.convertedFromServing")
        case .basisAssumed: String(localized: "chat.warning.basisAssumed")
        case .sourcesDisagree: String(localized: "chat.warning.sourcesDisagree")
        }
    }
}

public struct ChatCardFood: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var draft: AssistantFoodDraftPayload
    public let source: ChatFoodSource
}

public enum ChatCardItem: Equatable, Sendable {
    case product(id: String)
    case meal(id: String)
    case newFood(foodID: String)
    case oneOff
}

extension ChatCardItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case id
        case foodID = "food_id"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "product": self = try .product(id: container.decode(String.self, forKey: .id))
        case "meal": self = try .meal(id: container.decode(String.self, forKey: .id))
        case "new_food": self = try .newFood(foodID: container.decode(String.self, forKey: .foodID))
        case "one_off": self = .oneOff
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: container, debugDescription: "Unknown card item type: \(type)",
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .product(id):
            try container.encode("product", forKey: .type)
            try container.encode(id, forKey: .id)
        case let .meal(id):
            try container.encode("meal", forKey: .type)
            try container.encode(id, forKey: .id)
        case let .newFood(foodID):
            try container.encode("new_food", forKey: .type)
            try container.encode(foodID, forKey: .foodID)
        case .oneOff:
            try container.encode("one_off", forKey: .type)
        }
    }
}

public struct ChatCardLog: Codable, Equatable, Sendable {
    public var logDate: LocalDiaryDate
    public var mealSlot: MealSlot?
    public var item: ChatCardItem
    public var name: String
    public var brand: String?
    public var quantity: NutritionQuantity
    /// Totals for the portion.
    public var nutrients: [NutrientAmountValue]

    init(
        logDate: LocalDiaryDate,
        mealSlot: MealSlot?,
        item: ChatCardItem,
        name: String,
        brand: String? = nil,
        quantity: NutritionQuantity,
        nutrients: [NutrientAmountValue],
    ) {
        self.logDate = logDate
        self.mealSlot = mealSlot
        self.item = item
        self.name = name
        self.brand = brand
        self.quantity = quantity
        self.nutrients = nutrients
    }

    private enum CodingKeys: String, CodingKey {
        case logDate = "log_date"
        case mealSlot = "meal_slot"
        case item
        case name
        case brand
        case quantity
        case nutrients
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        logDate = try container.decodeLocalDiaryDate(forKey: .logDate)
        mealSlot = try container.decodeIfPresent(MealSlot.self, forKey: .mealSlot)
        item = try container.decode(ChatCardItem.self, forKey: .item)
        name = try container.decode(String.self, forKey: .name)
        brand = try container.decodeIfPresent(String.self, forKey: .brand)
        quantity = try container.decode(NutritionQuantity.self, forKey: .quantity)
        nutrients = try container.decode([NutrientAmountValue].self, forKey: .nutrients)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeLocalDiaryDate(logDate, forKey: .logDate)
        try container.encodeIfPresent(mealSlot, forKey: .mealSlot)
        try container.encode(item, forKey: .item)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(brand, forKey: .brand)
        try container.encode(quantity, forKey: .quantity)
        try container.encode(nutrients, forKey: .nutrients)
    }

    public var energyKcal: Decimal {
        nutrients.first { $0.code == NutrientCodes.energyKcal }
            .flatMap { CatalogDecimal.parseNonNegative($0.amount) } ?? 0
    }
}

public struct ChatCard: Codable, Equatable, Sendable {
    public var foods: [ChatCardFood]
    public var logs: [ChatCardLog]

    public init(foods: [ChatCardFood], logs: [ChatCardLog]) {
        self.foods = foods
        self.logs = logs
    }
}

public struct ChatRequest: Encodable, Equatable, Sendable {
    /// The countries `POST /api/ai/chat` accepts; it rejects any other.
    static let supportedCountries: Set<String> = [
        "AE", "AU", "CA", "DE", "FR", "GB", "IE", "IN", "JP", "LK", "NP", "NZ", "PK", "SG", "US",
    ]

    public let conversationID: UUID
    public let conversation: AssistantConversation
    public let today: LocalDiaryDate
    public let localTime: String
    public let country: String?
    public let card: ChatCard?

    init(
        conversationID: UUID,
        conversation: AssistantConversation,
        today: LocalDiaryDate,
        localTime: String,
        country: String?,
        card: ChatCard?,
    ) {
        self.conversationID = conversationID
        self.conversation = conversation
        self.today = today
        self.localTime = localTime
        self.country = country.flatMap { Self.supportedCountries.contains($0) ? $0 : nil }
        self.card = card
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID = "conversation_id"
        case turns
        case today
        case localTime = "local_time"
        case country
        case card
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(conversationID.uuidString.lowercased(), forKey: .conversationID)
        try container.encode(conversation.turns, forKey: .turns)
        try container.encodeLocalDiaryDate(today, forKey: .today)
        try container.encode(localTime, forKey: .localTime)
        try container.encodeIfPresent(country, forKey: .country)
        try container.encodeIfPresent(card, forKey: .card)
    }
}

public struct ChatReply: Decodable, Equatable, Sendable {
    public let message: String
    /// Nil leaves the card on screen alone.
    public let card: ChatCard?
    public let webSearches: [String]

    public init(message: String, card: ChatCard? = nil, webSearches: [String] = []) {
        self.message = message
        self.card = card
        self.webSearches = webSearches
    }

    private enum CodingKeys: String, CodingKey {
        case message
        case card
        case webSearches = "web_searches"
    }
}
