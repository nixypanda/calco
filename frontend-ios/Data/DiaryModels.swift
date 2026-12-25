import Foundation

public struct DiaryDeleteIntent: Equatable, Sendable {
    public let logID: String
    public let date: LocalDiaryDate
    public let foodName: String
    public let log: DiaryLog

    public init(logID: String, date: LocalDiaryDate, foodName: String, log: DiaryLog) {
        self.logID = logID
        self.date = date
        self.foodName = foodName
        self.log = log
    }
}

public struct DiaryMoveIntent: Equatable, Sendable {
    public let id: UUID
    public let logID: String
    public let date: LocalDiaryDate
    public let foodName: String
    public let toSlot: MealSlot

    public init(id: UUID, logID: String, date: LocalDiaryDate, foodName: String, toSlot: MealSlot) {
        self.id = id
        self.logID = logID
        self.date = date
        self.foodName = foodName
        self.toSlot = toSlot
    }
}

public struct DiaryCopyIntent: Equatable, Sendable {
    public let id: UUID
    public let sourceLogID: String
    public let sourceDate: LocalDiaryDate
    public let foodName: String
    public let destinationDate: LocalDiaryDate
    public let timeZone: String
    public let mealSlot: MealSlot?
    public let item: ItemReference
    public let quantity: NutritionQuantity
    public let notes: String?
    public let idempotencyKey: String

    public init(
        id: UUID,
        sourceLogID: String,
        sourceDate: LocalDiaryDate,
        foodName: String,
        destinationDate: LocalDiaryDate,
        timeZone: String,
        mealSlot: MealSlot?,
        item: ItemReference,
        quantity: NutritionQuantity,
        notes: String?,
        idempotencyKey: String,
    ) {
        self.id = id
        self.sourceLogID = sourceLogID
        self.sourceDate = sourceDate
        self.foodName = foodName
        self.destinationDate = destinationDate
        self.timeZone = timeZone
        self.mealSlot = mealSlot
        self.item = item
        self.quantity = quantity
        self.notes = notes
        self.idempotencyKey = idempotencyKey
    }
}

public enum DiaryRowActionIntent: Equatable, Sendable {
    case move(DiaryMoveIntent)
    case copy(DiaryCopyIntent)

    public var id: UUID {
        switch self {
        case let .move(intent): intent.id
        case let .copy(intent): intent.id
        }
    }

    public var sourceLogID: String {
        switch self {
        case let .move(intent): intent.logID
        case let .copy(intent): intent.sourceLogID
        }
    }
}

public enum DiaryRowFailure: Equatable, Sendable {
    case delete(DiaryDeleteIntent)
    case move(DiaryMoveIntent)
    case copy(DiaryCopyIntent)

    public var message: String {
        switch self {
        case let .delete(intent):
            String(format: String(localized: "diary.rowActionError.delete"), intent.foodName)
        case let .move(intent):
            String(format: String(localized: "diary.rowActionError.move"), intent.foodName)
        case let .copy(intent):
            String(format: String(localized: "diary.rowActionError.copy"), intent.foodName)
        }
    }
}

public struct DiaryLog: Equatable, Identifiable, Sendable {
    public let id: String
    public let mealSlot: MealSlot?
    public let title: String
    public let calories: Double
    public let proteinG: Double
    public let carbsG: Double
    public let fatG: Double

    // Full log fields let a tap open the editor without a refetch.
    public let quantity: NutritionQuantity?
    public let notes: String?
    public let brand: String?
    public let itemReference: ItemReference?
    public let logItem: LogSubmissionItem?
    public let nutrients: [NutrientAmountValue]

    public init(
        id: String,
        mealSlot: MealSlot? = nil,
        title: String,
        calories: Double = 0,
        proteinG: Double = 0,
        carbsG: Double = 0,
        fatG: Double = 0,
        quantity: NutritionQuantity? = nil,
        notes: String? = nil,
        brand: String? = nil,
        itemReference: ItemReference? = nil,
        logItem: LogSubmissionItem? = nil,
        nutrients: [NutrientAmountValue] = [],
    ) {
        self.id = id
        self.mealSlot = mealSlot
        self.title = title
        self.calories = calories
        self.proteinG = proteinG
        self.carbsG = carbsG
        self.fatG = fatG
        self.quantity = quantity
        self.notes = notes
        self.brand = brand
        self.itemReference = itemReference
        self.logItem = logItem
        self.nutrients = nutrients
    }

    public var productID: String? {
        guard let itemReference, itemReference.itemType == .product else { return nil }
        return itemReference.id
    }

    public var submissionItem: LogSubmissionItem? {
        if let logItem {
            return logItem
        }
        guard let itemReference else { return nil }
        switch itemReference.itemType {
        case .product: return .product(id: itemReference.id)
        case .meal: return .meal(id: itemReference.id)
        }
    }
}

public struct DiaryGoalTargets: Equatable, Sendable {
    public let calorieTarget: Double
    public let proteinTargetG: Double
    public let carbsTargetG: Double
    public let fatTargetG: Double

    public init(
        calorieTarget: Double = 0,
        proteinTargetG: Double = 0,
        carbsTargetG: Double = 0,
        fatTargetG: Double = 0,
    ) {
        self.calorieTarget = calorieTarget
        self.proteinTargetG = proteinTargetG
        self.carbsTargetG = carbsTargetG
        self.fatTargetG = fatTargetG
    }
}

public struct DiaryPrefs: Equatable, Sendable {
    public let enabledSlots: Set<MealSlot>

    public init(enabledSlots: Set<MealSlot> = Set(MealSlot.allCases)) {
        self.enabledSlots = enabledSlots
    }

    public func isEnabled(_ slot: MealSlot) -> Bool {
        enabledSlots.contains(slot)
    }
}

public struct DiaryDaySnapshot: Equatable, Sendable {
    public let date: LocalDiaryDate
    public let logs: [DiaryLog]
    public let goal: DiaryGoalTargets
    public let prefs: DiaryPrefs

    public init(
        date: LocalDiaryDate,
        logs: [DiaryLog] = [],
        goal: DiaryGoalTargets = DiaryGoalTargets(),
        prefs: DiaryPrefs = DiaryPrefs(),
    ) {
        self.date = date
        self.logs = logs
        self.goal = goal
        self.prefs = prefs
    }
}

public enum DiaryRowActionRules {
    public static func moveTargets(for log: DiaryLog, prefs: DiaryPrefs) -> [MealSlot] {
        MealSlot.allCases.filter { prefs.isEnabled($0) && $0 != log.mealSlot }
    }

    public static func canCopy(
        _ log: DiaryLog,
        selectedDate: LocalDiaryDate,
        today: LocalDiaryDate,
    ) -> Bool {
        selectedDate != today && log.itemReference != nil && log.quantity != nil
    }
}

struct DiarySection: Equatable, Identifiable, Sendable {
    let id: String
    let slot: MealSlot?
    let logs: [DiaryLog]
}

/// One previously logged slot returned by `/api/logs/latest-slots`. The
/// backend excludes ad-hoc and unslotted rows, so every log can be replayed
/// through the typed batch route.
public struct DiaryLatestSlot: Equatable, Sendable {
    public let sourceDate: LocalDiaryDate
    public let mealSlot: MealSlot
    public let logs: [DiaryLog]
}

public struct DiaryLatestReview: Equatable, Identifiable, Sendable {
    public let destinationDate: LocalDiaryDate
    public let destinationSlot: MealSlot
    public let sourceDate: LocalDiaryDate
    public let items: [DiaryLog]
    public var id: String {
        "\(sourceDate.formatted):\(destinationSlot.rawValue)"
    }

    public func makeDrafts(timeZone: String) -> [LogSubmissionDraft]? {
        var drafts: [LogSubmissionDraft] = []
        drafts.reserveCapacity(items.count)
        for item in items {
            guard let quantity = item.quantity,
                  positiveAmount(quantity.amount) != nil,
                  let submissionItem = item.submissionItem
            else {
                return nil
            }
            drafts.append(
                LogSubmissionDraft(
                    item: submissionItem,
                    date: destinationDate,
                    mealSlot: destinationSlot,
                    amount: quantity.amount,
                    unit: quantity.unit,
                    notes: item.notes,
                    timeZone: timeZone,
                ),
            )
        }
        return drafts.isEmpty ? nil : drafts
    }
}

public enum DiaryServiceError: Error, Equatable, Sendable {
    case unauthorized
    case cancelled
    case networkUnavailable
    case server(String)
    case unknown
}

func isUnauthorizedDiaryError(_ error: Error) -> Bool {
    if let serviceError = error as? DiaryServiceError {
        return serviceError == .unauthorized
    }
    return (error as NSError).code == 401
}

func isCancelledDiaryError(_ error: Error) -> Bool {
    if let serviceError = error as? DiaryServiceError {
        return serviceError == .cancelled
    }
    if error is CancellationError {
        return true
    }
    if let urlError = error as? URLError, urlError.code == .cancelled {
        return true
    }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
}

func diaryErrorMessage(_ error: Error) -> String {
    let generic = String(localized: "diary.error.generic")
    if let serviceError = error as? DiaryServiceError {
        switch serviceError {
        case .unauthorized:
            return String(localized: "diary.error.sessionExpired")
        case .cancelled:
            return generic
        case .networkUnavailable:
            return String(localized: "diary.error.network")
        case let .server(message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? generic : trimmed
        case .unknown:
            return generic
        }
    }

    if isUnauthorizedDiaryError(error) {
        return String(localized: "diary.error.sessionExpired")
    }
    if isCancelledDiaryError(error) {
        return generic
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
    if (error as NSError).domain == NSURLErrorDomain {
        return String(localized: "diary.error.network")
    }
    return generic
}

enum DiaryValueFormat {
    static func amount(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let rounded = value.rounded()
        guard rounded != 0 else { return "0" }
        if abs(rounded) < 9_000_000_000_000_000 {
            return String(Int64(rounded))
        }
        return String(format: "%.0f", rounded)
    }
}

public enum DiaryMacroDisplayMode: String, Equatable, Sendable {
    case grams
    case percent
}

enum DiaryMacroKind: String, Sendable {
    case protein
    case carbs
    case fat

    var fullLabel: String {
        switch self {
        case .protein: String(localized: "diary.macro.protein")
        case .carbs: String(localized: "diary.macro.carbs")
        case .fat: String(localized: "diary.macro.fat")
        }
    }

    /// VoiceOver label that always includes both the full nutrient name and
    /// the displayed value, even when the visual column uses a short glyph.
    func voiceOverLabel(
        progress: DiaryGoalProgress,
        mode: DiaryMacroDisplayMode,
    ) -> String {
        "\(fullLabel), \(DiaryMacroDisplay.text(for: progress, mode: mode))"
    }
}

enum DiaryMacroDisplay {
    static func text(for progress: DiaryGoalProgress, mode: DiaryMacroDisplayMode) -> String {
        switch mode {
        case .grams:
            return "\(progress.summary) g"
        case .percent:
            guard let fraction = progress.fraction else { return "—" }
            return "\(Int((fraction * 100).rounded()))%"
        }
    }
}

struct DiaryGoalProgress: Equatable, Sendable {
    let current: Double
    let target: Double
    var hasTarget: Bool {
        target.isFinite && target > 0
    }

    var currentText: String {
        DiaryValueFormat.amount(current)
    }

    var targetText: String? {
        hasTarget ? DiaryValueFormat.amount(target) : nil
    }

    var summary: String {
        guard let targetText else { return currentText }
        return "\(currentText) / \(targetText)"
    }

    var fraction: Double? {
        guard current.isFinite, hasTarget else { return nil }
        return min(max(current / target, 0), 1)
    }
}

extension LocalDiaryDate {
    public func addingDays(_ days: Int) -> LocalDiaryDate {
        var year = year
        var month = month
        var day = day + days
        while day > Self.daysInMonth(year: year, month: month) {
            day -= Self.daysInMonth(year: year, month: month)
            month += 1
            if month > 12 {
                month = 1
                year += 1
            }
        }
        while day < 1 {
            month -= 1
            if month < 1 {
                month = 12
                year -= 1
            }
            day += Self.daysInMonth(year: year, month: month)
        }
        return LocalDiaryDate(year: year, month: month, day: day)
    }

    fileprivate static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: isLeapYear(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    fileprivate static func isLeapYear(_ year: Int) -> Bool {
        (year % 400 == 0) || (year % 4 == 0 && year % 100 != 0)
    }
}

extension LocalDiaryDate: Comparable {
    public static func < (lhs: LocalDiaryDate, rhs: LocalDiaryDate) -> Bool {
        if lhs.year != rhs.year {
            return lhs.year < rhs.year
        }
        if lhs.month != rhs.month {
            return lhs.month < rhs.month
        }
        return lhs.day < rhs.day
    }
}

//
// Date-only values are represented at local noon so daylight-saving transitions
// cannot shift the day when a `DatePicker` hands a `Date` back.

enum DiaryDateConversion {
    static func date(from day: LocalDiaryDate, calendar: Calendar = diaryCalendar) -> Date? {
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: day.year,
            month: day.month,
            day: day.day,
            hour: 12,
        )
        return components.date
    }

    static func day(from date: Date, calendar: Calendar = diaryCalendar) -> LocalDiaryDate? {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year, let month = components.month, let day = components.day else {
            return nil
        }
        return LocalDiaryDate(year: year, month: month, day: day)
    }

    static var diaryCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }
}

enum DiaryLabels {
    static func mealSlotName(_ slot: MealSlot) -> String {
        switch slot {
        case .breakfast: String(localized: "foodDetail.mealSlot.breakfast")
        case .lunch: String(localized: "foodDetail.mealSlot.lunch")
        case .dinner: String(localized: "foodDetail.mealSlot.dinner")
        case .snack: String(localized: "foodDetail.mealSlot.snack")
        case .lateNightSnack: String(localized: "foodDetail.mealSlot.lateNightSnack")
        }
    }

    static func addFood(for slot: MealSlot) -> String {
        "\(String(localized: "diary.addFood")), \(mealSlotName(slot))"
    }
}

extension LocalDiaryDate {
    /// "Today", "Yesterday" or "Last Monday" within the past week, else the date.
    /// Seven days ago is still "Last <weekday>": the same weekday today reads "Today".
    func relativeDisplayTitle(
        today: LocalDiaryDate? = DiaryDateConversion.day(from: Date()),
        locale: Locale = .current,
    ) -> String {
        let calendar = DiaryDateConversion.diaryCalendar
        guard let today,
              let date = DiaryDateConversion.date(from: self, calendar: calendar),
              DiaryDateConversion.day(from: date, calendar: calendar) == self,
              let todayDate = DiaryDateConversion.date(from: today, calendar: calendar),
              let daysAgo = calendar.dateComponents([.day], from: date, to: todayDate).day
        else { return shortDisplayTitle(locale: locale) }
        switch daysAgo {
        case 0:
            return String(localized: "diary.today")
        case 1:
            return String(localized: "diary.yesterday")
        case 2 ... 7:
            let weekday = date.formatted(Date.FormatStyle().weekday(.wide).locale(locale))
            return String(format: String(localized: "diary.lastWeekday"), weekday)
        default:
            return shortDisplayTitle(locale: locale)
        }
    }

    func shortDisplayTitle(locale: Locale = .current) -> String {
        displayed(Date.FormatStyle().day().month(.abbreviated).year(), locale: locale)
    }

    private func displayed(_ style: Date.FormatStyle, locale: Locale) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        let components = DateComponents(year: year, month: month, day: day)
        guard let foundationDate = calendar.date(from: components) else { return formatted }
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: foundationDate)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else {
            return formatted
        }
        return foundationDate.formatted(style.locale(locale))
    }
}
