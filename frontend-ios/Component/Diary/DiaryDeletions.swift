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
            case committing, awaitingApply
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
        case deleteNow(DiaryDeleteIntent)
        case completed(UUID, Result<LogUndoClient.Success, LogUndoClient.Failure>)
        case settled(UUID)
        case expire
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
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
            case let .deleteNow(intent):
                guard !state.isStopped, !state.busyLogIDs.contains(intent.logID) else { return .none }
                let record = State.Record(id: uuid(), intent: intent, phase: .committing)
                state.records.append(record)
                return commit(record, state: state)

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
