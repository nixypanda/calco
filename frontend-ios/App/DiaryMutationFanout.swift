import ComposableArchitecture
import Foundation

public struct DiaryMutationFanoutPlan: Sendable {
    public let generation: UInt64
    public let affectedDates: [LocalDiaryDate]
    public let actions: [WindowRoot.Action]
    public let invalidatesLatestSuggestions: Bool
    public let refreshesVisibleDate: Bool

    public static func make(
        delivery: DiaryMutationDelivery,
        visibleDate: LocalDiaryDate?,
        sessionGeneration: UInt64,
    ) -> DiaryMutationFanoutPlan? {
        guard delivery.generation == sessionGeneration else { return nil }

        var actions: [WindowRoot.Action] = []

        if let editor = delivery.editor {
            // Retire any in-flight read for the affected date before local apply
            // so a stale token cannot settle after mutation. The visible refresh
            // below then issues exactly one authoritative GET.
            actions.append(.diary(.diary(.invalidateCachedDay(
                generation: delivery.generation,
                date: editor.date,
            ))))
            switch editor {
            case let .saved(originalID, date, log, _):
                actions.append(.diary(.diary(.applySavedLog(
                    generation: delivery.generation,
                    log: log,
                    replacingID: originalID,
                    onDate: date,
                ))))
            case let .deleted(id, date, _):
                actions.append(.diary(.diary(.applyDeletedLog(
                    generation: delivery.generation,
                    id: id,
                    onDate: date,
                ))))
            }
            let isVisible = visibleDate == editor.date
            if isVisible {
                actions.append(.diary(.diary(.queueMutationNotice(
                    generation: delivery.generation,
                    date: editor.date,
                    notice: editor.notice,
                ))))
                actions.append(.diary(.diary(.refresh)))
            }
            return DiaryMutationFanoutPlan(
                generation: delivery.generation,
                affectedDates: delivery.affectedDates,
                actions: actions,
                invalidatesLatestSuggestions: true,
                refreshesVisibleDate: isVisible,
            )
        }

        // A changed source date makes every destination's lookback stale. Only
        // feature-owned cache/tokens are invalidated; retained review/copy
        // intents are untouched and no nonvisible date is fetched.
        let invalidatesLatest = !delivery.affectedDates.isEmpty

        for date in delivery.affectedDates {
            actions.append(.diary(.diary(.invalidateCachedDay(
                generation: delivery.generation,
                date: date,
            ))))
            let converted = delivery.logs.compactMap { log -> DiaryLog? in
                guard log.logDate == date, !log.id.isEmpty else { return nil }
                return CalCoStoreMapping.diaryLog(from: log)
            }
            for log in converted {
                // `applySavedLog` replaces by ID, so a same-ID copy is
                // idempotent and never produces a second refresh.
                actions.append(.diary(.diary(.applySavedLog(
                    generation: delivery.generation,
                    log: log,
                    replacingID: log.id,
                    onDate: date,
                ))))
            }
        }

        let visible = visibleDate.map { delivery.affectedDates.contains($0) } ?? false
        if visible {
            actions.append(.diary(.diary(.refresh)))
        }
        return DiaryMutationFanoutPlan(
            generation: delivery.generation,
            affectedDates: delivery.affectedDates,
            actions: actions,
            invalidatesLatestSuggestions: invalidatesLatest,
            refreshesVisibleDate: visible,
        )
    }
}
