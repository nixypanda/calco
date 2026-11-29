// Diary preferences wire model.

import Foundation

public struct DiaryPreferences: Codable, Equatable, Sendable {
    public let enabledMealSlots: [MealSlot]

    public init(enabledSlots: Set<MealSlot>) {
        enabledMealSlots = MealSlot.allCases.filter { enabledSlots.contains($0) }
    }

    public var enabledSlots: Set<MealSlot> {
        Set(enabledMealSlots)
    }

    private enum CodingKeys: String, CodingKey {
        case enabledMealSlots = "enabled_meal_slots"
    }
}
