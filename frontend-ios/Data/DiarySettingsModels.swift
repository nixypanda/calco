import Foundation

enum DiarySettingsServiceError: Error, Equatable, Sendable {
    case unauthorized
    case networkUnavailable
    case server(String)
    case rejected(String)
    /// Cancellation before/while sending. A save remains ambiguous because the
    /// request may already have reached the server.
    case cancelled
    case unknown
}

public protocol DiarySettingsServicing: Sendable {
    func fetchGoal(on date: LocalDiaryDate) async throws -> GoalSnapshot
    func saveGoal(_ request: SaveGoalRequest) async throws -> GoalSnapshot
    func fetchDiaryPreferences() async throws -> DiaryPreferences
    func updateDiaryPreferences(_ preferences: DiaryPreferences) async throws -> DiaryPreferences
}

func isUnauthorizedDiarySettingsError(_ error: Error) -> Bool {
    if let serviceError = error as? DiarySettingsServiceError {
        return serviceError == .unauthorized
    }
    return (error as NSError).code == 401
}

func isAmbiguousDiarySettingsError(_ error: Error) -> Bool {
    if let serviceError = error as? DiarySettingsServiceError {
        switch serviceError {
        case .unauthorized, .rejected:
            return false
        case .networkUnavailable, .server, .cancelled, .unknown:
            return true
        }
    }
    if isUnauthorizedDiarySettingsError(error) {
        return false
    }
    if let urlError = error as? URLError {
        switch urlError.code {
        case .timedOut,
             .notConnectedToInternet,
             .networkConnectionLost,
             .cannotFindHost,
             .cannotConnectToHost,
             .dnsLookupFailed,
             .resourceUnavailable:
            return true
        default:
            return false
        }
    }
    return true
}

func diarySettingsErrorMessage(_ error: Error) -> String {
    if let serviceError = error as? DiarySettingsServiceError {
        switch serviceError {
        case .unauthorized:
            return String(localized: "diary.error.sessionExpired")
        case .networkUnavailable:
            return String(localized: "diary.error.network")
        case let .server(message), let .rejected(message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? String(localized: "settings.error.generic") : trimmed
        case .cancelled:
            return String(localized: "settings.error.cancelled")
        case .unknown:
            return String(localized: "settings.error.generic")
        }
    }

    if isUnauthorizedDiarySettingsError(error) {
        return String(localized: "diary.error.sessionExpired")
    }
    if let urlError = error as? URLError {
        switch urlError.code {
        case .timedOut,
             .notConnectedToInternet,
             .networkConnectionLost,
             .cannotFindHost,
             .cannotConnectToHost,
             .dnsLookupFailed,
             .resourceUnavailable:
            return String(localized: "diary.error.network")
        default:
            break
        }
    }
    return String(localized: "settings.error.generic")
}

enum DiaryGoalValidationError: Error, Equatable, Sendable {
    case invalidNumbers
    case caloriesNotPositive
    case macrosNegative
    case macrosExceedCalories(used: Decimal)
    case formulaMismatch

    var message: String {
        switch self {
        case .invalidNumbers: String(localized: "settings.goals.error.invalidNumbers")
        case .caloriesNotPositive: String(localized: "settings.goals.error.caloriesPositive")
        case .macrosNegative: String(localized: "settings.goals.error.macrosNonNegative")
        case let .macrosExceedCalories(used):
            String(
                format: String(localized: "settings.goals.error.macrosExceedCalories"),
                used.formatted(.number.precision(.fractionLength(0))),
            )
        case .formulaMismatch: String(localized: "settings.goals.formula")
        }
    }
}

enum DiaryGoalForm {
    static let maximumMagnitude = Decimal(1_000_000_000)
    static let maximumFractionDigits = 6

    static func validate(
        calories: String,
        protein: String,
        carbs: String,
        fat: String,
        locale: Locale = .current,
    ) -> Result<GoalTargetsDecimal, DiaryGoalValidationError> {
        guard let calorieValue = decimal(calories, locale: locale),
              let proteinValue = decimal(protein, locale: locale),
              let carbsValue = decimal(carbs, locale: locale),
              let fatValue = decimal(fat, locale: locale)
        else {
            return .failure(.invalidNumbers)
        }
        guard calorieValue > 0 else {
            return .failure(.caloriesNotPositive)
        }
        guard proteinValue >= 0, fatValue >= 0 else {
            return .failure(.macrosNegative)
        }
        guard carbsValue >= 0 else {
            return .failure(.macrosExceedCalories(used: proteinValue * 4 + fatValue * 9))
        }

        let expectedCalories = proteinValue * 4 + carbsValue * 4 + fatValue * 9
        guard calorieValue == expectedCalories else {
            return .failure(.formulaMismatch)
        }

        return .success(GoalTargetsDecimal(
            calorieTarget: calorieValue,
            proteinTargetG: proteinValue,
            carbsTargetG: carbsValue,
            fatTargetG: fatValue,
        ))
    }

    /// The carbs that make the goal add up. Negative when protein and fat
    /// already use more than the calories; `nil` until all three parse.
    static func carbsFillingRest(
        calories: String,
        protein: String,
        fat: String,
        locale: Locale = .current,
    ) -> Decimal? {
        guard let calories = decimal(calories, locale: locale),
              let protein = decimal(protein, locale: locale),
              let fat = decimal(fat, locale: locale) else { return nil }
        return (calories - protein * 4 - fat * 9) / 4
    }

    /// Dividing by 4 adds two decimals, so four typed decimals is the most
    /// that keeps the derived carbs within the server's six.
    static func limitingTypedFraction(_ raw: String, locale: Locale = .current) -> String {
        let separator = locale.decimalSeparator ?? "."
        guard let range = raw.range(of: separator) else { return raw }
        return String(raw[..<range.upperBound] + raw[range.upperBound...].prefix(4))
    }

    static func decimal(
        _ raw: String,
        locale: Locale = .current,
    ) -> Decimal? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        let decimalSeparator = locale.decimalSeparator ?? "."
        let groupingSeparator = locale.groupingSeparator
        if let groupingSeparator,
           !groupingSeparator.isEmpty,
           groupingSeparator != decimalSeparator,
           value.contains(groupingSeparator)
        {
            return nil
        }
        if value.contains(where: \.isWhitespace) {
            return nil
        }

        var body = value
        if body.first == "+" || body.first == "-" {
            body.removeFirst()
        }
        guard !body.isEmpty else { return nil }

        let asciiDigits = CharacterSet(charactersIn: "0123456789")
        let parts = body.components(separatedBy: decimalSeparator)
        guard parts.count <= 2, parts.allSatisfy({ part in
            part.unicodeScalars.allSatisfy { asciiDigits.contains($0) }
        }) else {
            return nil
        }
        if parts.count == 2 {
            // "150." is a number still being typed, not an invalid one.
            guard !parts[0].isEmpty || !parts[1].isEmpty,
                  parts[1].count <= maximumFractionDigits else { return nil }
        } else {
            guard !parts[0].isEmpty else { return nil }
        }
        guard parts.joined().contains(where: \.isNumber) else { return nil }

        let normalized = decimalSeparator == "."
            ? value
            : value.replacingOccurrences(of: decimalSeparator, with: ".")
        guard let parsed = Decimal(
            string: normalized,
            locale: Locale(identifier: "en_US_POSIX"),
        ) else {
            return nil
        }
        let magnitude = parsed < 0 ? -parsed : parsed
        guard magnitude <= maximumMagnitude else { return nil }
        return parsed
    }

    static func text(for value: Double, locale: Locale = .current) -> String {
        guard let decimal = GoalDecimalMath.exactDecimal(for: value) else { return "" }
        return text(forDecimal: decimal, locale: locale)
    }

    static func text(forDecimal value: Decimal, locale: Locale = .current) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 28
        formatter.generatesDecimalNumbers = true
        let ascii = formatter.string(from: NSDecimalNumber(decimal: value))
            ?? NSDecimalNumber(decimal: value).stringValue
        let decimalSeparator = locale.decimalSeparator ?? "."
        guard decimalSeparator != "." else { return ascii }
        return ascii.replacingOccurrences(of: ".", with: decimalSeparator)
    }

    static func isSupportedDecimal(_ value: Decimal) -> Bool {
        let magnitude = value < 0 ? -value : value
        guard magnitude <= maximumMagnitude else { return false }
        let text = text(forDecimal: value, locale: Locale(identifier: "en_US_POSIX"))
        guard let separatorIndex = text.firstIndex(of: ".") else { return true }
        let fractional = text[text.index(after: separatorIndex)...]
        return fractional.count <= maximumFractionDigits
    }

    static func matches(
        _ value: Double,
        _ exact: Decimal,
        locale: Locale = .current,
    ) -> Bool {
        guard let parsed = decimal(text(for: value, locale: locale), locale: locale) else {
            return false
        }
        return parsed == exact
    }
}
