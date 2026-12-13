import Foundation

public struct WidgetDaySummary: Codable, Equatable, Sendable {
    public static let schemaVersion = 1

    public let version: Int
    public let date: String
    /// Synthesized equality includes `generatedAt`; `WidgetSummaryStore` ignores it for change detection.
    public let generatedAt: Date
    public let eaten: Macros
    public let target: Macros

    public init(version: Int, date: String, generatedAt: Date, eaten: Macros, target: Macros) {
        self.version = version
        self.date = date
        self.generatedAt = generatedAt
        self.eaten = eaten
        self.target = target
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
