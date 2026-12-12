/// One immutable, typed log-editor mutation handed to the store-backed Diary
/// owner.
public enum DiaryEditorMutation: Equatable, Sendable {
    case saved(
        originalID: String,
        date: LocalDiaryDate,
        log: DiaryLog,
    )
    case deleted(
        id: String,
        date: LocalDiaryDate,
    )

    public var date: LocalDiaryDate {
        switch self {
        case let .saved(_, date, _), let .deleted(_, date):
            date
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

public enum AssistantDraftPurpose: String, Codable, Equatable, Sendable {
    case customFood = "custom_food"
    case adHocLog = "ad_hoc_log"
}
