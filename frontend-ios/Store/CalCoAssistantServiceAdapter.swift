// Bridges server-gated AI draft calls to the assistant feature and translates
// the endpoint's structured failures without hiding rate limits or disablement.

import Foundation

public struct CalCoAssistantServiceAdapter: AssistantServicing {
    public let client: CalCoAPIClient

    public init(client: CalCoAPIClient) {
        self.client = client
    }

    public func assistantStatus() async throws -> AssistantStatus {
        do {
            return try await client.fetchAssistantStatus()
        } catch let error as CalCoAPIError {
            throw Self.map(error)
        } catch {
            throw AssistantServiceError.networkUnavailable
        }
    }

    public func requestDraft(
        purpose: AssistantDraftPurpose,
        conversation: AssistantConversation,
    ) async throws -> AssistantDraftTurn {
        do {
            return try await client.requestAssistantDraft(
                purpose: purpose,
                conversation: conversation,
            )
        } catch let error as CalCoAPIError {
            throw Self.map(error)
        } catch is AssistantDraftResponseError {
            throw AssistantServiceError.invalidResponse
        } catch {
            throw AssistantServiceError.networkUnavailable
        }
    }

    private static func map(_ error: CalCoAPIError) -> AssistantServiceError {
        switch error {
        case .cancelled:
            .cancelled
        case .unauthorized:
            .sessionExpired
        case .timeout:
            .timedOut
        case .network:
            .networkUnavailable
        case let .rateLimited(seconds):
            .rateLimited(retryAfterSeconds: seconds)
        case let .badStatus(statusCode, payload):
            switch statusCode {
            case 400, 413:
                .invalidInput(payload.message)
            case 502:
                .providerUnavailable
            case 503 where payload.code == "assistant_disabled":
                .disabled
            default:
                .server(payload.message)
            }
        case .invalidURL, .invalidResponse, .decoding, .encoding:
            .invalidResponse
        }
    }
}
