import Foundation

public struct DiaryDaySummary: Equatable, Sendable, Decodable {
    public let date: LocalDiaryDate
    public let energyKcal: Decimal
    public let proteinG: Decimal
    public let carbsG: Decimal
    public let fatG: Decimal

    public init(
        date: LocalDiaryDate,
        energyKcal: Decimal,
        proteinG: Decimal,
        carbsG: Decimal,
        fatG: Decimal,
    ) {
        self.date = date
        self.energyKcal = energyKcal
        self.proteinG = proteinG
        self.carbsG = carbsG
        self.fatG = fatG
    }

    private enum CodingKeys: String, CodingKey {
        case date
        case energyKcal = "energy_kcal"
        case proteinG = "protein_g"
        case carbsG = "carbs_g"
        case fatG = "fat_g"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decodeLocalDiaryDate(forKey: .date)
        energyKcal = try Self.decodeDecimal(from: container, forKey: .energyKcal)
        proteinG = try Self.decodeDecimal(from: container, forKey: .proteinG)
        carbsG = try Self.decodeDecimal(from: container, forKey: .carbsG)
        fatG = try Self.decodeDecimal(from: container, forKey: .fatG)
    }

    private static func decodeDecimal(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys,
    ) throws -> Decimal {
        let raw = try container.decode(String.self, forKey: key)
        guard let value = CatalogDecimal.parseNonNegative(raw) else {
            throw DecodingError.dataCorruptedError(
                forKey: key,
                in: container,
                debugDescription: "Expected a non-negative decimal string, got \(raw)",
            )
        }
        return value
    }
}

struct DiaryDaySummariesResponse: Decodable, Equatable, Sendable {
    let days: [DiaryDaySummary]
}

public struct DiaryMonth: Hashable, Comparable, Sendable {
    public let year: Int
    public let month: Int

    public init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    public init(containing date: LocalDiaryDate) {
        self.init(year: date.year, month: date.month)
    }

    public func shifted(by months: Int) -> DiaryMonth {
        let zeroBased = year * 12 + (month - 1) + months
        let shiftedYear = zeroBased >= 0 ? zeroBased / 12 : (zeroBased - 11) / 12
        let shiftedMonth = zeroBased - shiftedYear * 12 + 1
        return DiaryMonth(year: shiftedYear, month: shiftedMonth)
    }

    public var firstDay: LocalDiaryDate {
        LocalDiaryDate(year: year, month: month, day: 1)
    }

    public var lastDay: LocalDiaryDate {
        LocalDiaryDate(year: year, month: month, day: dayCount)
    }

    public var dayCount: Int {
        switch month {
        case 2: Self.isLeapYear(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    public var id: String {
        Self.padded(year, width: 4) + "-" + Self.padded(month, width: 2)
    }

    public static func < (lhs: DiaryMonth, rhs: DiaryMonth) -> Bool {
        if lhs.year != rhs.year {
            return lhs.year < rhs.year
        }
        return lhs.month < rhs.month
    }

    private static func padded(_ value: Int, width: Int) -> String {
        let digits = String(abs(value))
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 400 == 0) || (year % 4 == 0 && year % 100 != 0)
    }
}

public enum DiaryCalendarFormat {
    public static func compactCalories(_ kcal: Decimal) -> String {
        if kcal >= 1000 {
            let scaled = kcal / 1000
            return DisplayNumberFormat.trimmedDecimal(scaled, scale: 2) + "k"
        }
        return DisplayNumberFormat.trimmedDecimal(kcal, scale: 0)
    }
}
