import ComposableArchitecture
import Foundation

public struct DiaryRowActionsClient: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case sessionExpired
        case sessionChanged
        case requestFailed
    }

    public var move: @Sendable (
        LogUndoClient.RequestContext,
        DiaryMoveIntent,
    ) async -> Result<FoodLog, Failure>

    public var copy: @Sendable (
        LogUndoClient.RequestContext,
        DiaryCopyIntent,
    ) async -> Result<FoodLog, Failure>

    public init(
        move: @escaping @Sendable (
            LogUndoClient.RequestContext,
            DiaryMoveIntent,
        ) async -> Result<FoodLog, Failure>,
        copy: @escaping @Sendable (
            LogUndoClient.RequestContext,
            DiaryCopyIntent,
        ) async -> Result<FoodLog, Failure>,
    ) {
        self.move = move
        self.copy = copy
    }

    public static let unimplemented = Self(
        move: { _, _ in .failure(.requestFailed) },
        copy: { _, _ in .failure(.requestFailed) },
    )

    public static func live(
        client: CalCoAPIClient,
        isCurrentSession: @escaping @MainActor @Sendable (String, UInt64) -> Bool,
    ) -> Self {
        Self(
            move: { context, intent in
                await perform(context: context, isCurrentSession: isCurrentSession) {
                    try await client.updateLog(
                        id: intent.logID,
                        body: UpdateLogRequest(mealSlot: .value(intent.toSlot)),
                    )
                }
            },
            copy: { context, intent in
                await perform(context: context, isCurrentSession: isCurrentSession) {
                    let body = try Self.encodeCopy(intent)
                    let (log, _) = try await client.createLogRaw(body)
                    return log
                }
            },
        )
    }

    private static func encodeCopy(_ intent: DiaryCopyIntent) throws -> Data {
        let request = CreateLogRequest(
            logDate: intent.destinationDate,
            deviceTimeZone: intent.timeZone,
            mealSlot: intent.mealSlot,
            item: intent.item,
            quantity: intent.quantity,
            notes: intent.notes,
            idempotencyKey: intent.idempotencyKey,
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(request)
    }

    private static func perform(
        context: LogUndoClient.RequestContext,
        isCurrentSession: @escaping @MainActor @Sendable (String, UInt64) -> Bool,
        _ operation: @Sendable () async throws -> FoodLog,
    ) async -> Result<FoodLog, Failure> {
        guard !Task.isCancelled,
              await isCurrentSession(context.accountID, context.generation)
        else {
            return .failure(.sessionChanged)
        }

        let result: Result<FoodLog, Failure>
        do {
            result = try await .success(operation())
        } catch let error as CalCoAPIError {
            switch error {
            case .unauthorized:
                result = .failure(.sessionExpired)
            default:
                result = .failure(.requestFailed)
            }
        } catch {
            result = .failure(.requestFailed)
        }

        guard !Task.isCancelled,
              await isCurrentSession(context.accountID, context.generation)
        else {
            return .failure(.sessionChanged)
        }
        return result
    }
}

private enum DiaryRowActionsClientKey: DependencyKey {
    static let liveValue = DiaryRowActionsClient.unimplemented
    static let testValue = DiaryRowActionsClient.unimplemented
}

public extension DependencyValues {
    var diaryRowActionsClient: DiaryRowActionsClient {
        get { self[DiaryRowActionsClientKey.self] }
        set { self[DiaryRowActionsClientKey.self] = newValue }
    }
}
