// Builds plain single, batch, and ad-hoc request bodies for direct transport.
// There is no idempotency key, journal, or replay state on this path.

import Foundation

public enum LogSubmissionRoute: String, Equatable, Sendable {
    case single
    case batch
    case adHoc

    public var requestPath: String {
        switch self {
        case .single: "/api/logs"
        case .batch: "/api/logs/batch"
        case .adHoc: "/api/logs/ad-hoc"
        }
    }

    public static func route(for drafts: [LogSubmissionDraft]) -> LogSubmissionRoute {
        guard drafts.count > 1 else {
            if drafts.count == 1, case .adHoc = drafts[0].item {
                return .adHoc
            }
            return .single
        }
        return .batch
    }
}

public struct LogSubmissionRequest: Equatable, Sendable {
    public let requestPath: String
    public let body: Data

    public init(requestPath: String, body: Data) {
        self.requestPath = requestPath
        self.body = body
    }
}

struct LogCreateItemRef: Encodable, Equatable, Sendable {
    let type: String
    let id: String?

    init(_ item: LogSubmissionItem) {
        switch item {
        case let .product(id):
            type = "product"
            self.id = id
        case let .meal(id):
            type = "meal"
            self.id = id
        case .adHoc:
            type = "ad_hoc"
            id = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(id, forKey: .id)
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case id
    }
}

struct LogCreateLineRequest: Encodable, Equatable, Sendable {
    let logDate: LocalDiaryDate
    let deviceTimeZone: String?
    let mealSlot: MealSlot?
    let item: LogCreateItemRef
    let quantity: NutritionQuantity
    let notes: String?

    init(draft: LogSubmissionDraft) {
        logDate = draft.date
        deviceTimeZone = draft.timeZone
        mealSlot = draft.mealSlot
        item = LogCreateItemRef(draft.item)
        quantity = NutritionQuantity(amount: draft.amount, unit: draft.unit)
        notes = draft.notes
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeLocalDiaryDate(logDate, forKey: .logDate)
        try container.encodeIfPresent(deviceTimeZone, forKey: .deviceTimeZone)
        try container.encodeIfPresent(mealSlot?.rawValue, forKey: .mealSlot)
        try container.encode(item, forKey: .item)
        try container.encode(quantity, forKey: .quantity)
        try container.encodeIfPresent(notes, forKey: .notes)
    }

    private enum CodingKeys: String, CodingKey {
        case logDate = "log_date"
        case deviceTimeZone = "device_timezone"
        case mealSlot = "meal_slot"
        case item
        case quantity
        case notes
    }
}

struct SingleLogSubmissionRequest: Encodable, Equatable, Sendable {
    let line: LogCreateLineRequest

    init(draft: LogSubmissionDraft) {
        line = LogCreateLineRequest(draft: draft)
    }

    func encode(to encoder: Encoder) throws {
        try line.encode(to: encoder)
    }
}

struct AdHocNutrientRequest: Encodable, Equatable, Sendable {
    let code: String
    let amount: String
    let unit: String

    init(_ nutrient: NutrientAmountValue) {
        code = nutrient.code
        amount = nutrient.amount
        unit = nutrient.unit
    }
}

struct AdHocLogSubmissionRequest: Encodable, Equatable, Sendable {
    let logDate: LocalDiaryDate
    let deviceTimeZone: String?
    let mealSlot: MealSlot?
    let name: String
    let brand: String?
    let quantity: NutritionQuantity
    let nutrients: [AdHocNutrientRequest]
    let notes: String?

    init(draft: LogSubmissionDraft) throws {
        guard case let .adHoc(name, brand) = draft.item else {
            throw LogCreateRequestBuilderError.invalidItem
        }
        logDate = draft.date
        deviceTimeZone = draft.timeZone
        mealSlot = draft.mealSlot
        self.name = name
        self.brand = brand
        quantity = NutritionQuantity(amount: draft.amount, unit: draft.unit)
        nutrients = (draft.nutrients ?? []).map(AdHocNutrientRequest.init)
        notes = draft.notes
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeLocalDiaryDate(logDate, forKey: .logDate)
        try container.encodeIfPresent(deviceTimeZone, forKey: .deviceTimeZone)
        try container.encodeIfPresent(mealSlot?.rawValue, forKey: .mealSlot)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(brand, forKey: .brand)
        try container.encode(quantity, forKey: .quantity)
        try container.encode(nutrients, forKey: .nutrients)
        try container.encodeIfPresent(notes, forKey: .notes)
    }

    private enum CodingKeys: String, CodingKey {
        case logDate = "log_date"
        case deviceTimeZone = "device_timezone"
        case mealSlot = "meal_slot"
        case name
        case brand
        case quantity
        case nutrients
        case notes
    }
}

struct BatchLogSubmissionItemRequest: Encodable, Equatable, Sendable {
    let line: LogCreateLineRequest

    init(draft: LogSubmissionDraft) {
        line = LogCreateLineRequest(draft: draft)
    }

    func encode(to encoder: Encoder) throws {
        try line.encode(to: encoder)
    }
}

struct BatchLogSubmissionRequest: Encodable, Equatable, Sendable {
    let items: [BatchLogSubmissionItemRequest]

    init(drafts: [LogSubmissionDraft]) {
        items = drafts.map(BatchLogSubmissionItemRequest.init)
    }
}

enum LogSubmissionRequestBuilder {
    /// The existing backend batch validation limit.
    static let maxDrafts = 50

    static func prepare(
        drafts: [LogSubmissionDraft],
    ) throws -> (route: LogSubmissionRoute, request: LogSubmissionRequest) {
        guard !drafts.isEmpty, drafts.count <= maxDrafts else {
            throw LogCreateRequestBuilderError.invalidItem
        }

        let route = LogSubmissionRoute.route(for: drafts)
        guard routeMatches(route: route, drafts: drafts) else {
            throw LogCreateRequestBuilderError.invalidItem
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            switch route {
            case .single:
                data = try encoder.encode(SingleLogSubmissionRequest(draft: drafts[0]))
            case .batch:
                data = try encoder.encode(BatchLogSubmissionRequest(drafts: drafts))
            case .adHoc:
                data = try encoder.encode(AdHocLogSubmissionRequest(draft: drafts[0]))
            }
        } catch let error as LogCreateRequestBuilderError {
            throw error
        } catch {
            throw LogCreateRequestBuilderError.encoding(error.localizedDescription)
        }
        guard data.count <= LogCreateRequestBuilder.maxBodyBytes else {
            throw LogCreateRequestBuilderError.bodyTooLarge
        }
        return (
            route,
            LogSubmissionRequest(requestPath: route.requestPath, body: data),
        )
    }

    /// Batch and single lines must reference catalog product/meal IDs. Ad-hoc
    /// data is only valid on its dedicated route, which carries nutrients.
    private static func routeMatches(
        route: LogSubmissionRoute,
        drafts: [LogSubmissionDraft],
    ) -> Bool {
        guard drafts.allSatisfy({
            let validIdentity: Bool = switch $0.item {
            case let .product(id), let .meal(id):
                !id.isEmpty
            case let .adHoc(name, _):
                !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return validIdentity
                && !$0.unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.timeZone.isEmpty
                && parsePositiveLogAmount($0.amount) != nil
        }) else { return false }
        switch route {
        case .single:
            guard drafts.count == 1, let item = drafts.first?.item else {
                return false
            }
            if case .adHoc = item {
                return false
            }
            return true
        case .batch:
            guard drafts.count >= 2 else { return false }
            return drafts.allSatisfy {
                if case .adHoc = $0.item {
                    return false
                }
                return true
            }
        case .adHoc:
            guard drafts.count == 1,
                  let draft = drafts.first,
                  case .adHoc = draft.item,
                  let nutrients = draft.nutrients,
                  !nutrients.isEmpty else { return false }
            return true
        }
    }
}
