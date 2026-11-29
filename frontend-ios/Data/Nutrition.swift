// Nutrient and quantity wire models with display math.

import Foundation

public enum NutrientCodes {
    public static let energyKcal = "ENERGY_KCAL"
    public static let proteinG = "PROTEIN_G"
    public static let carbsG = "CARBS_G"
    public static let fatG = "FAT_G"
    public static let fiberG = "FIBER_G"
}

public struct NutrientAmountValue: Codable, Equatable, Hashable, Sendable {
    public let code: String
    public let amount: String
    public let unit: String

    public init(code: String, amount: String, unit: String) {
        self.code = code
        self.amount = amount
        self.unit = unit
    }

    public var amountValue: Double {
        NutritionMath.safeAmount(amount)
    }
}

public struct NutritionSummary: Codable, Equatable, Hashable, Sendable {
    public let energyKcal: String?
    public let proteinG: String?
    public let carbsG: String?
    public let fatG: String?
    public let fiberG: String?

    public init(
        energyKcal: String? = nil,
        proteinG: String? = nil,
        carbsG: String? = nil,
        fatG: String? = nil,
        fiberG: String? = nil,
    ) {
        self.energyKcal = energyKcal
        self.proteinG = proteinG
        self.carbsG = carbsG
        self.fatG = fatG
        self.fiberG = fiberG
    }

    public static let empty = NutritionSummary()

    public var energyKcalValue: Double {
        NutritionMath.safeAmount(energyKcal)
    }

    public var proteinGValue: Double {
        NutritionMath.safeAmount(proteinG)
    }

    public var carbsGValue: Double {
        NutritionMath.safeAmount(carbsG)
    }

    public var fatGValue: Double {
        NutritionMath.safeAmount(fatG)
    }

    public var fiberGValue: Double {
        NutritionMath.safeAmount(fiberG)
    }

    public var isEmpty: Bool {
        energyKcal == nil
            && proteinG == nil
            && carbsG == nil
            && fatG == nil
            && fiberG == nil
    }

    private enum CodingKeys: String, CodingKey {
        case energyKcal = "energy_kcal"
        case proteinG = "protein_g"
        case carbsG = "carbs_g"
        case fatG = "fat_g"
        case fiberG = "fiber_g"
    }
}

public struct NutritionQuantity: Codable, Equatable, Hashable, Sendable {
    public let amount: String
    public let unit: String

    public init(amount: String, unit: String) {
        self.amount = amount
        self.unit = unit
    }

    public var amountValue: Double {
        NutritionMath.safeAmount(amount)
    }

    public var described: String {
        "\(DisplayNumberFormat.decimal(amount)) \(unit)"
    }
}

public enum NutritionMath {
    public static func safeAmount(_ raw: String) -> Double {
        guard let value = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return 0
        }
        return max(0, value)
    }

    public static func safeAmount(_ raw: String?) -> Double {
        guard let raw else { return 0 }
        return safeAmount(raw)
    }
}
