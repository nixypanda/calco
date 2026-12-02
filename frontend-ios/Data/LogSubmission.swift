// Typed log drafts and submission outcomes shared across log-creation flows.

import Foundation

public enum LogSubmissionItem: Equatable, Hashable, Sendable {
    case product(id: String)
    case meal(id: String)
    case adHoc(name: String, brand: String?)

    public var itemType: String {
        switch self {
        case .product: "product"
        case .meal: "meal"
        case .adHoc: "ad_hoc"
        }
    }

    public var identifier: String? {
        switch self {
        case let .product(id), let .meal(id): id
        case .adHoc: nil
        }
    }

    public var displayName: String {
        switch self {
        case .product, .meal: identifier ?? ""
        case let .adHoc(name, _): name
        }
    }

    public var productID: String? {
        guard case let .product(id) = self else { return nil }
        return id
    }

    public init?(logItem: FoodLogItem) {
        switch logItem {
        case let .product(product):
            self = .product(id: product.id)
        case let .meal(meal):
            self = .meal(id: meal.id)
        case let .adHoc(adHoc):
            self = .adHoc(name: adHoc.name, brand: adHoc.brand)
        }
    }
}

extension LogSubmissionItem: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case id
        case name
        case brand
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "product":
            self = try .product(id: container.decode(String.self, forKey: .id))
        case "meal":
            self = try .meal(id: container.decode(String.self, forKey: .id))
        case "ad_hoc":
            self = try .adHoc(
                name: container.decode(String.self, forKey: .name),
                brand: container.decodeIfPresent(String.self, forKey: .brand),
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown submission item type: \(type)",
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
        case let .adHoc(name, brand):
            try container.encode("ad_hoc", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(brand, forKey: .brand)
        }
    }
}

public struct LogSubmissionDraft: Equatable, Sendable {
    public let item: LogSubmissionItem
    public let date: LocalDiaryDate
    public let mealSlot: MealSlot?
    public let amount: String
    public let unit: String
    public let notes: String?
    public let timeZone: String
    public let nutrients: [NutrientAmountValue]?

    public init(
        item: LogSubmissionItem,
        date: LocalDiaryDate,
        mealSlot: MealSlot?,
        amount: String,
        unit: String,
        notes: String?,
        timeZone: String,
        nutrients: [NutrientAmountValue]? = nil,
    ) {
        self.item = item
        self.date = date
        self.mealSlot = mealSlot
        self.amount = amount
        self.unit = unit
        self.notes = notes
        self.timeZone = timeZone
        self.nutrients = nutrients
    }

    public var foodID: String {
        switch item {
        case let .product(id), let .meal(id): id
        case let .adHoc(name, _): name
        }
    }

    public var productID: String? {
        item.productID
    }
}

public struct FoodLogSubmissionSuccess: Equatable, Sendable {
    public let log: FoodLog
    public let submissionID: String
    public let accountID: String
    public let foodID: String
    public let foodName: String
    public let date: LocalDiaryDate
    public let mealSlot: MealSlot?
    public let logID: String?
    public let replayed: Bool

    public init(
        log: FoodLog,
        submissionID: String,
        accountID: String,
        foodID: String,
        foodName: String,
        date: LocalDiaryDate,
        mealSlot: MealSlot?,
        logID: String?,
        replayed: Bool,
    ) {
        self.log = log
        self.submissionID = submissionID
        self.accountID = accountID
        self.foodID = foodID
        self.foodName = foodName
        self.date = date
        self.mealSlot = mealSlot
        self.logID = logID
        self.replayed = replayed
    }
}
