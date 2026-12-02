import Foundation

/// One immutable, typed log-editor mutation handed to the store-backed Diary
/// owner. The localized notice is built before the async handoff, so a later
/// generation/date change cannot rewrite what the user did.
public enum DiaryEditorMutation: Equatable, Sendable {
    case saved(
        originalID: String,
        date: LocalDiaryDate,
        log: DiaryLog,
        notice: DiaryMutationNotice,
    )
    case deleted(
        id: String,
        date: LocalDiaryDate,
        notice: DiaryMutationNotice?,
    )

    public var date: LocalDiaryDate {
        switch self {
        case let .saved(_, date, _, _), let .deleted(_, date, _):
            date
        }
    }

    public var notice: DiaryMutationNotice? {
        switch self {
        case let .saved(_, _, _, notice):
            notice
        case let .deleted(_, _, notice):
            notice
        }
    }
}

/// One successful typed submission delivered to the store-backed Diary owner.
/// Affected dates are the de-duplicated union of draft dates and server log
/// dates, so a multi-day write can never be silently dropped.
public struct DiaryMutationDelivery: Equatable, Sendable {
    public let generation: UInt64
    public let affectedDates: [LocalDiaryDate]
    public let logs: [FoodLog]
    public let editor: DiaryEditorMutation?

    public init(generation: UInt64, drafts: [LogSubmissionDraft], logs: [FoodLog]) {
        self.generation = generation
        editor = nil
        var dates: [LocalDiaryDate] = []
        var seen: Set<LocalDiaryDate> = []
        for date in drafts.map(\.date) + logs.map(\.logDate) where seen.insert(date).inserted {
            dates.append(date)
        }
        affectedDates = dates
        self.logs = logs
    }

    public init(generation: UInt64, logs: [FoodLog]) {
        self.init(generation: generation, drafts: [], logs: logs)
    }

    public init(generation: UInt64, editor: DiaryEditorMutation) {
        self.generation = generation
        self.editor = editor
        affectedDates = [editor.date]
        logs = []
    }
}

public enum FoodLogPresentation: Equatable, Sendable {
    case diaryAddFood
    case search
}

public struct LogToast: Identifiable, Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case shown
        case undoing
        case undone
        case undoFailed
    }

    public enum Tone: Equatable, Sendable {
        case success
        case info
        case error
    }

    public let id: UUID
    public let ownerID: UUID
    public let logID: String
    public let date: LocalDiaryDate
    public let generation: UInt64
    public let accountID: String
    public let foodName: String
    public let phase: Phase

    public init(
        id: UUID,
        ownerID: UUID,
        logID: String,
        date: LocalDiaryDate,
        generation: UInt64,
        accountID: String,
        foodName: String,
        phase: Phase,
    ) {
        self.id = id
        self.ownerID = ownerID
        self.logID = logID
        self.date = date
        self.generation = generation
        self.accountID = accountID
        self.foodName = foodName
        self.phase = phase
    }

    public var message: String {
        switch phase {
        case .shown:
            String(format: String(localized: "toast.logged"), foodName)
        case .undoing:
            String(localized: "toast.removing")
        case .undone:
            String(localized: "toast.removed")
        case .undoFailed:
            String(localized: "toast.undoFailed")
        }
    }

    public var tone: Tone {
        switch phase {
        case .shown, .undone: .success
        case .undoing: .info
        case .undoFailed: .error
        }
    }

    public var actionTitle: String? {
        switch phase {
        case .shown: String(localized: "toast.undo")
        case .undoFailed: String(localized: "toast.retry")
        case .undoing, .undone: nil
        }
    }

    public var showsDismiss: Bool {
        phase != .undoing
    }
}

public enum AssistantDraftPurpose: String, Codable, Equatable, Sendable {
    case customFood = "custom_food"
    case adHocLog = "ad_hoc_log"
}

public struct AssistantFoodDraft: Equatable, Sendable {
    public let purpose: AssistantDraftPurpose
    public let name: String
    public let brand: String?
    public let barcode: String?
    public let quantity: NutritionQuantity?
    public let nutrients: [NutrientAmountValue]

    public init(
        purpose: AssistantDraftPurpose,
        name: String,
        brand: String? = nil,
        barcode: String? = nil,
        quantity: NutritionQuantity? = nil,
        nutrients: [NutrientAmountValue] = [],
    ) {
        self.purpose = purpose
        self.name = name
        self.brand = brand
        self.barcode = barcode
        self.quantity = quantity
        self.nutrients = nutrients
    }
}
