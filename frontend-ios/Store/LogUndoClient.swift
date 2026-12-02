import ComposableArchitecture
import Foundation

public struct LogUndoClient: Sendable {
    public struct RequestContext: Equatable, Sendable {
        public let accountID: String
        public let generation: UInt64
        public let ownerID: UUID

        public init(accountID: String, generation: UInt64, ownerID: UUID) {
            self.accountID = accountID
            self.generation = generation
            self.ownerID = ownerID
        }
    }

    public enum Success: Equatable, Sendable {
        case deleted
        case alreadyMissing
    }

    public enum Failure: Error, Equatable, Sendable {
        case sessionExpired
        case sessionChanged
        case requestFailed
    }

    public var deleteLog: @Sendable (
        RequestContext,
        String,
        LocalDiaryDate,
    ) async -> Result<Success, Failure>

    public init(
        deleteLog: @escaping @Sendable (
            RequestContext,
            String,
            LocalDiaryDate,
        ) async -> Result<Success, Failure>,
    ) {
        self.deleteLog = deleteLog
    }

    public static let unimplemented = Self { _, _, _ in
        .failure(.requestFailed)
    }

    public static func live(
        client: CalCoAPIClient,
        isCurrentSession: @escaping @MainActor @Sendable (String, UInt64) -> Bool,
    ) -> Self {
        live(
            deleteLog: { id in
                try await client.deleteLog(id: id)
            },
            isCurrentSession: isCurrentSession,
        )
    }

    static func live(
        deleteLog: @escaping @Sendable (String) async throws -> Void,
        isCurrentSession: @escaping @MainActor @Sendable (String, UInt64) -> Bool,
    ) -> Self {
        Self { context, id, _ in
            guard !Task.isCancelled,
                  await isCurrentSession(context.accountID, context.generation)
            else {
                return .failure(.sessionChanged)
            }

            let result: Result<Success, Failure>
            do {
                try await deleteLog(id)
                result = .success(.deleted)
            } catch let error as CalCoAPIError {
                switch error {
                case .badStatus(statusCode: 404, payload: _):
                    result = .success(.alreadyMissing)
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
}

private enum LogUndoClientKey: DependencyKey {
    static let liveValue = LogUndoClient.unimplemented
    static let testValue = LogUndoClient.unimplemented
}

public extension DependencyValues {
    var logUndoClient: LogUndoClient {
        get { self[LogUndoClientKey.self] }
        set { self[LogUndoClientKey.self] = newValue }
    }
}
