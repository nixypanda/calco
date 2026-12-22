import ComposableArchitecture
import Foundation
import SwiftUI

public enum DiarySettings {
    public struct RequestContext: Equatable, Sendable {
        public let accountID: String
        public let generation: UInt64
        public let settingsID: UUID
    }

    public enum SettingsPhase<Value: Equatable & Sendable>: Equatable, Sendable {
        case idle
        case loading
        case loaded(Value)
        case failed(String, pose: RingoFailurePose? = nil)
    }

    public enum Lifecycle: Equatable, Sendable {
        case active
        case expired
    }

    public enum Failure: Error, Equatable, Sendable {
        case unauthorized
        case unreachable
        case ambiguous(String)
        case rejected(String)
        case cancelled
        case message(String)

        public var message: String {
            switch self {
            case .unauthorized: String(localized: "diary.error.sessionExpired")
            case .unreachable: String(localized: "diary.error.network")
            case let .ambiguous(message), let .rejected(message), let .message(message):
                message
            case .cancelled: String(localized: "settings.error.cancelled")
            }
        }
    }

    public struct Client: Sendable {
        public var fetchGoal: @Sendable (RequestContext, LocalDiaryDate) async throws -> GoalSnapshot
        public var saveGoal: @Sendable (RequestContext, SaveGoalRequest) async throws -> GoalSnapshot
        public var fetchPreferences: @Sendable (RequestContext) async throws -> DiaryPreferences
        public var updatePreferences: @Sendable (RequestContext, DiaryPreferences) async throws -> DiaryPreferences
        /// The current-session guard is mandatory: there is deliberately no
        /// always-true default. Every closure checks the captured context before
        /// transport and maps a stale identity to an unauthorized failure.
        public static func live(
            service: any DiarySettingsServicing,
            isCurrent: @escaping @MainActor @Sendable (RequestContext) -> Bool,
        ) -> Self {
            Self(
                fetchGoal: { context, date in
                    guard await MainActor.run(body: { isCurrent(context) }) else {
                        throw DiarySettingsServiceError.unauthorized
                    }
                    return try await service.fetchGoal(on: date)
                },
                saveGoal: { context, request in
                    guard await MainActor.run(body: { isCurrent(context) }) else {
                        throw DiarySettingsServiceError.unauthorized
                    }
                    return try await service.saveGoal(request)
                },
                fetchPreferences: { context in
                    guard await MainActor.run(body: { isCurrent(context) }) else {
                        throw DiarySettingsServiceError.unauthorized
                    }
                    return try await service.fetchDiaryPreferences()
                },
                updatePreferences: { context, preferences in
                    guard await MainActor.run(body: { isCurrent(context) }) else {
                        throw DiarySettingsServiceError.unauthorized
                    }
                    return try await service.updateDiaryPreferences(preferences)
                },
            )
        }
    }

    /// Reads have nothing to reconcile, so transport failures stay specific.
    static func mapLoadFailure(_ error: Error) -> Failure {
        switch error as? DiarySettingsServiceError {
        case .networkUnavailable: .unreachable
        case .cancelled: .cancelled
        default: mapFailure(error)
        }
    }

    static func mapFailure(_ error: Error) -> Failure {
        if isUnauthorizedDiarySettingsError(error) {
            return .unauthorized
        }
        if isAmbiguousDiarySettingsError(error) {
            return .ambiguous(diarySettingsErrorMessage(error))
        }
        return .rejected(diarySettingsErrorMessage(error))
    }
}

public extension DependencyValues {
    var diarySettingsClient: DiarySettings.Client {
        get { self[SettingsClientKey.self] }
        set { self[SettingsClientKey.self] = newValue }
    }
}

private enum SettingsClientKey: DependencyKey {
    static let liveValue: DiarySettings.Client = .init(
        fetchGoal: { _, _ in throw DiarySettingsServiceError.unknown },
        saveGoal: { _, _ in throw DiarySettingsServiceError.unknown },
        fetchPreferences: { _ in throw DiarySettingsServiceError.unknown },
        updatePreferences: { _, _ in throw DiarySettingsServiceError.unknown },
    )
    static let testValue: DiarySettings.Client = liveValue
}
