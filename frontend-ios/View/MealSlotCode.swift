import CalCoCore

extension MealSlot {
    /// The server's name for the meal, which also names it in accessibility identifiers.
    var code: String {
        switch self {
        case .breakfast: "breakfast"
        case .lunch: "lunch"
        case .dinner: "dinner"
        case .snack: "snack"
        case .lateNightSnack: "late_night_snack"
        }
    }

    init?(code: String) {
        guard let slot = Self.all.first(where: { $0.code == code }) else { return nil }
        self = slot
    }

    private static let all: [MealSlot] = [.breakfast, .lunch, .dinner, .snack, .lateNightSnack]
}
