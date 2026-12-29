import Foundation

public enum MealDetailLoadState: Equatable, Sendable {
    case loading
    case loaded
    case failed(message: String, missingComponents: Bool)
}

public enum MealPortionPreviewState: Equatable, Sendable {
    case idle
    case loading
    case loaded(MealNutritionResponse)
    case unavailable(String)
    case failed(String)
}

public enum MealDeleteState: Equatable, Sendable {
    case idle
    case deleting
    case failed(String)
    case deleted
}

public enum MealLogState: Equatable, Sendable {
    case idle
    case submitting
    case succeeded(logID: String?)
    case failed(String)
}

public enum MealQuickAddState: Equatable, Sendable {
    case idle
    case submitting(mealID: String)
    case added(mealID: String)
    case failed(String)
}

public enum MealEditorMode: Equatable, Sendable {
    case create
    case edit(id: String)

    public var mealID: String? {
        guard case let .edit(id) = self else { return nil }
        return id
    }
}

public enum MealEditorLoadState: Equatable, Sendable {
    case loading
    case ready
    case failed(String)
}

public enum MealEditorSaveState: Equatable, Sendable {
    case idle
    case saving
    case failed(String)
    /// The save was refused because the meal changed after it was opened.
    case changedElsewhere
    case saved
}

public enum MealComponentSearchState: Equatable, Sendable {
    case idle
    case loading
    case results([MealProduct])
    case empty
    case failed(String)
}

public struct MealComponentRow: Identifiable, Equatable, Sendable {
    public let id: Int
    public var productID: String = ""
    public var productName: String?
    public var query: String = ""
    public var amount: String = "100"
    public var unit: String = "g"
    public var searchState: MealComponentSearchState = .idle
    public var isMissing: Bool = false
    public var isResolvingName: Bool = false
    public var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var hasSelection: Bool {
        !productID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var displayName: String {
        if isMissing {
            return String(localized: "meals.editor.missingFood")
        }
        if let productName, !productName.isEmpty {
            return productName
        }
        if isResolvingName {
            return String(localized: "meals.editor.loadingFood")
        }
        return String(localized: "meals.editor.unknownFood")
    }
}

public enum MealEditorValidationError: Equatable, Sendable {
    case nameRequired
    case componentsRequired
    case componentUnselected
    case componentMissing
    case quantityInvalid
    case quantityTooLarge
    case unitRequired
    case totalQuantityInvalid
    case totalQuantityTooLarge

    public var message: String {
        switch self {
        case .nameRequired: String(localized: "meals.editor.error.nameRequired")
        case .componentsRequired: String(localized: "meals.editor.error.componentRequired")
        case .componentUnselected: String(localized: "meals.editor.error.componentUnselected")
        case .componentMissing: String(localized: "meals.editor.error.componentMissing")
        case .quantityInvalid: String(localized: "meals.editor.error.quantityInvalid")
        case .quantityTooLarge: String(localized: "amount.error.tooLarge")
        case .unitRequired: String(localized: "meals.editor.error.unitRequired")
        case .totalQuantityInvalid: String(localized: "meals.editor.error.totalInvalid")
        case .totalQuantityTooLarge: String(localized: "meals.editor.error.totalTooLarge")
        }
    }
}

extension Meal {
    /// The server only totals a recipe that declares its weight, so otherwise
    /// add up the ingredients. One unknown ingredient makes the sum unknown.
    var recipeNutrition: NutritionSummary? {
        if let nutritionSummary, !nutritionSummary.isEmpty {
            return nutritionSummary
        }
        let summaries = components.compactMap(\.nutritionSummary)
        guard !summaries.isEmpty, summaries.count == components.count else { return nil }

        func total(_ field: KeyPath<NutritionSummary, String?>) -> String? {
            let amounts = summaries.compactMap { $0[keyPath: field] }
                .compactMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
            return amounts.isEmpty ? nil : NSDecimalNumber(decimal: amounts.reduce(0, +)).stringValue
        }
        let sum = NutritionSummary(
            energyKcal: total(\.energyKcal), proteinG: total(\.proteinG), carbsG: total(\.carbsG),
            fatG: total(\.fatG), fiberG: total(\.fiberG),
        )
        return sum.isEmpty ? nil : sum
    }
}

enum MealNutrientDisplay {
    static func label(for code: String) -> String {
        guard code == code.uppercased() else { return code }
        return logNutritionLabel(for: code)
    }

    static func kcal(_ summary: NutritionSummary?) -> String? {
        guard let amount = summary?.energyKcal,
              let value = Double(amount.trimmingCharacters(in: .whitespacesAndNewlines)),
              value.isFinite
        else {
            return nil
        }
        return String(format: String(localized: "meals.value.kcal"), DiaryValueFormat.amount(value))
    }

    static func quantity(_ quantity: NutritionQuantity?) -> String? {
        guard let quantity else { return nil }
        let amount = quantity.amount.trimmingCharacters(in: .whitespacesAndNewlines)
        let unit = quantity.unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !amount.isEmpty, !unit.isEmpty else { return nil }
        return "\(DisplayNumberFormat.decimal(amount)) \(unit)"
    }
}
