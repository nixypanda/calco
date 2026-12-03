import ComposableArchitecture
import Foundation

@Reducer
public struct DiaryRowActions {
    @ObservableState
    public struct State: Equatable {
        public var accountID: String
        public var generation: UInt64
        public var inFlight: [String: InFlight] = [:]
        public var isStopped = false

        public struct InFlight: Equatable, Sendable {
            public let intent: DiaryRowActionIntent
            public var awaitingApply: Bool
        }

        public init(accountID: String, generation: UInt64) {
            self.accountID = accountID
            self.generation = generation
        }

        public var busyLogIDs: Set<String> {
            Set(inFlight.keys)
        }
    }

    public enum Action: Equatable, Sendable {
        case move(DiaryMoveIntent)
        case copy(DiaryCopyIntent)
        case completed(
            intentID: UUID,
            logID: String,
            Result<FoodLog, DiaryRowActionsClient.Failure>,
        )
        case settled(logID: String)
        case expire
        case delegate(Delegate)
    }

    public enum Delegate: Equatable, Sendable {
        case moved(FoodLog, DiaryMoveIntent)
        case copied(FoodLog, DiaryCopyIntent)
        case failed(DiaryRowActionIntent)
        case sessionExpired(generation: UInt64)
    }

    @Dependency(\.diaryRowActionsClient) private var client

    private enum CancelID: Hashable {
        case request(String)
    }

    public init() {}

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .move(intent):
                guard !state.isStopped, state.inFlight[intent.logID] == nil else { return .none }
                state.inFlight[intent.logID] = State.InFlight(intent: .move(intent), awaitingApply: false)
                return request(.move(intent), state: state)

            case let .copy(intent):
                guard !state.isStopped, state.inFlight[intent.sourceLogID] == nil else { return .none }
                state.inFlight[intent.sourceLogID] = State.InFlight(intent: .copy(intent), awaitingApply: false)
                return request(.copy(intent), state: state)

            case let .completed(intentID, logID, result):
                guard !state.isStopped,
                      var entry = state.inFlight[logID],
                      entry.intent.id == intentID,
                      !entry.awaitingApply
                else {
                    return .none
                }
                switch (entry.intent, result) {
                case let (.move(intent), .success(log)):
                    entry.awaitingApply = true
                    state.inFlight[logID] = entry
                    return .send(.delegate(.moved(log, intent)))
                case let (.copy(intent), .success(log)):
                    state.inFlight[logID] = nil
                    return .send(.delegate(.copied(log, intent)))
                case (.move, .failure(.requestFailed)), (.copy, .failure(.requestFailed)):
                    state.inFlight[logID] = nil
                    return .send(.delegate(.failed(entry.intent)))
                case (.move, .failure(.sessionExpired)), (.copy, .failure(.sessionExpired)):
                    state.inFlight[logID] = nil
                    return .send(.delegate(.sessionExpired(generation: state.generation)))
                case (.move, .failure(.sessionChanged)), (.copy, .failure(.sessionChanged)):
                    state.inFlight[logID] = nil
                    return .none
                }

            case let .settled(logID):
                guard state.inFlight[logID]?.awaitingApply == true else { return .none }
                state.inFlight[logID] = nil
                return .none

            case .expire:
                state.isStopped = true
                let effects = state.inFlight.keys.map { Effect<Action>.cancel(id: CancelID.request($0)) }
                state.inFlight.removeAll()
                return .merge(effects)

            case .delegate:
                return .none
            }
        }
    }

    private func request(_ intent: DiaryRowActionIntent, state: State) -> Effect<Action> {
        let context = LogUndoClient.RequestContext(
            accountID: state.accountID,
            generation: state.generation,
            ownerID: intent.id,
        )
        return .run { [client] send in
            let result: Result<FoodLog, DiaryRowActionsClient.Failure> = switch intent {
            case let .move(move):
                await client.move(context, move)
            case let .copy(copy):
                await client.copy(context, copy)
            }
            guard !Task.isCancelled else { return }
            await send(.completed(intentID: intent.id, logID: intent.sourceLogID, result))
        }
        .cancellable(id: CancelID.request(intent.sourceLogID))
    }
}
