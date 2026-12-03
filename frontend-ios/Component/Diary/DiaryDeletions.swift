import ComposableArchitecture
import Foundation

@Reducer
public struct DiaryDeletions {
    @ObservableState
    public struct State: Equatable {
        public var accountID: String
        public var generation: UInt64
        public var records: [Record] = []
        public var isStopped = false

        public struct Record: Equatable, Identifiable, Sendable {
            public let id: UUID
            public let intent: DiaryDeleteIntent
            public var phase: Phase
        }

        public enum Phase: Equatable, Sendable {
            case undoable, committing, awaitingApply
        }

        public init(accountID: String, generation: UInt64) {
            self.accountID = accountID
            self.generation = generation
        }

        public func hiddenLogIDs(on date: LocalDiaryDate) -> Set<String> {
            Set(records.filter { $0.intent.date == date }.map(\.intent.logID))
        }

        public var busyLogIDs: Set<String> {
            Set(records.map(\.intent.logID))
        }

        public var undoableID: UUID? {
            records.first { $0.phase == .undoable }?.id
        }

        fileprivate subscript(record id: UUID) -> Record? {
            get { records.first { $0.id == id } }
            set {
                guard let index = records.firstIndex(where: { $0.id == id }) else { return }
                if let newValue {
                    records[index] = newValue
                } else {
                    records.remove(at: index)
                }
            }
        }
    }

    public enum Action: Equatable, Sendable {
        case delete(DiaryDeleteIntent)
        case deleteNow(DiaryDeleteIntent)
        case restore(UUID)
        case commit(UUID)
        case commitUndoable
        case completed(UUID, Result<LogUndoClient.Success, LogUndoClient.Failure>)
        case settled(UUID)
        case expire
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case started(id: UUID, foodName: String, logID: String, date: LocalDiaryDate)
        case restored(id: UUID, intent: DiaryDeleteIntent)
        case committed(id: UUID, intent: DiaryDeleteIntent)
        case failed(DiaryDeleteIntent)
        case sessionExpired(generation: UInt64)
    }

    @Dependency(\.uuid) private var uuid
    @Dependency(\.logUndoClient) private var client

    private enum CancelID: Hashable { case commit(UUID) }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .delete(intent):
                guard !state.isStopped, !state.busyLogIDs.contains(intent.logID) else { return .none }
                var effects: [Effect<Action>] = []
                if let oldID = state.undoableID, var old = state[record: oldID] {
                    old.phase = .committing
                    state[record: oldID] = old
                    effects.append(commit(old, state: state))
                }
                let record = State.Record(id: uuid(), intent: intent, phase: .undoable)
                state.records.append(record)
                effects.append(.send(.delegate(.started(
                    id: record.id, foodName: intent.foodName, logID: intent.logID, date: intent.date,
                ))))
                return .merge(effects)

            case let .deleteNow(intent):
                guard !state.isStopped, !state.busyLogIDs.contains(intent.logID) else { return .none }
                let record = State.Record(id: uuid(), intent: intent, phase: .committing)
                state.records.append(record)
                return commit(record, state: state)

            case let .restore(id):
                guard !state.isStopped, let record = state[record: id], record.phase == .undoable
                else { return .none }
                state[record: id] = nil
                return .send(.delegate(.restored(id: id, intent: record.intent)))

            case let .commit(id):
                guard !state.isStopped, var record = state[record: id], record.phase == .undoable
                else { return .none }
                record.phase = .committing
                state[record: id] = record
                return commit(record, state: state)

            case .commitUndoable:
                guard !state.isStopped, let id = state.undoableID else { return .none }
                return .send(.commit(id))

            case let .completed(id, result):
                guard !state.isStopped, var record = state[record: id], record.phase == .committing
                else { return .none }
                switch result {
                case .success:
                    record.phase = .awaitingApply
                    state[record: id] = record
                    return .send(.delegate(.committed(id: id, intent: record.intent)))
                case .failure(.requestFailed):
                    state[record: id] = nil
                    return .send(.delegate(.failed(record.intent)))
                case .failure(.sessionExpired):
                    state[record: id] = nil
                    return .send(.delegate(.sessionExpired(generation: state.generation)))
                case .failure(.sessionChanged):
                    state[record: id] = nil
                    return .none
                }

            case let .settled(id):
                guard state[record: id]?.phase == .awaitingApply else { return .none }
                state[record: id] = nil
                return .none

            case .expire:
                state.isStopped = true
                let effects = state.records.map { Effect<Action>.cancel(id: CancelID.commit($0.id)) }
                state.records.removeAll()
                return .merge(effects)

            case .delegate:
                return .none
            }
        }
    }

    private func commit(_ record: State.Record, state: State) -> Effect<Action> {
        let context = LogUndoClient.RequestContext(
            accountID: state.accountID, generation: state.generation, ownerID: record.id,
        )
        return .run { [client] send in
            let result = await client.deleteLog(context, record.intent.logID, record.intent.date)
            guard !Task.isCancelled else { return }
            await send(.completed(record.id, result))
        }
        .cancellable(id: CancelID.commit(record.id))
    }
}
