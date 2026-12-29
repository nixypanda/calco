import Foundation

public struct WidgetDaySummary: Codable, Equatable, Sendable {
    public static let schemaVersion = 1

    public let version: Int
    public let date: String
    /// Synthesized equality includes `generatedAt`; `WidgetSummaryStore` ignores it for change detection.
    public let generatedAt: Date
    public let eaten: Macros
    public let target: Macros
    /// Calories on the days before `date`. Days with nothing logged are missing.
    public let pastDays: [Day]

    public init(
        version: Int,
        date: String,
        generatedAt: Date,
        eaten: Macros,
        target: Macros,
        pastDays: [Day] = [],
    ) {
        self.version = version
        self.date = date
        self.generatedAt = generatedAt
        self.eaten = eaten
        self.target = target
        self.pastDays = pastDays
    }

    /// Every day the snapshot knows, including its own.
    public var knownDays: [Day] {
        pastDays + [Day(date: date, kcal: eaten.kcal)]
    }

    public struct Day: Codable, Equatable, Sendable {
        public let date: String
        public let kcal: Double

        public init(date: String, kcal: Double) {
            self.date = date
            self.kcal = kcal
        }
    }

    public struct Macros: Codable, Equatable, Sendable {
        public let kcal: Double
        public let proteinG: Double
        public let carbsG: Double
        public let fatG: Double

        public init(kcal: Double, proteinG: Double, carbsG: Double, fatG: Double) {
            self.kcal = kcal
            self.proteinG = proteinG
            self.carbsG = carbsG
            self.fatG = fatG
        }
    }
}

public extension WidgetDaySummary {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            version: container.decode(Int.self, forKey: .version),
            date: container.decode(String.self, forKey: .date),
            generatedAt: container.decode(Date.self, forKey: .generatedAt),
            eaten: container.decode(Macros.self, forKey: .eaten),
            target: container.decode(Macros.self, forKey: .target),
            // Snapshots saved before the medium widget showed the week have no `pastDays`.
            pastDays: container.decodeIfPresent([Day].self, forKey: .pastDays) ?? [],
        )
    }
}
