import Foundation

struct CalCoAssistantServiceAdapter: AssistantServicing {
    let client: CalCoAPIClient

    func assistantStatus() async throws -> AssistantStatus {
        do {
            return try await client.fetchAssistantStatus()
        } catch let error as CalCoAPIError {
            throw Self.map(error)
        } catch {
            throw AssistantServiceError.networkUnavailable
        }
    }

    func requestDraft(
        purpose: AssistantDraftPurpose,
        conversation: AssistantConversation,
        photos: [AssistantPhoto],
    ) async throws -> AssistantDraftTurn {
        do {
            return try await client.requestAssistantDraft(
                purpose: purpose,
                conversation: conversation,
                photos: photos,
            )
        } catch let error as CalCoAPIError {
            throw Self.map(error)
        } catch is AssistantDraftResponseError {
            throw AssistantServiceError.invalidResponse
        } catch {
            throw AssistantServiceError.networkUnavailable
        }
    }

    func chat(_ request: ChatRequest) async throws -> ChatReply {
        do {
            return try await client.requestAssistantChat(request)
        } catch let error as CalCoAPIError {
            throw Self.map(error)
        } catch {
            throw AssistantServiceError.networkUnavailable
        }
    }

    static func map(_ error: CalCoAPIError) -> AssistantServiceError {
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
                if payload.code.hasPrefix("photo") || payload.code == "too_many_photos" {
                    .photosRejected(payload.message)
                } else {
                    .invalidInput(payload.message)
                }
            case 502 where payload.code == "chat_incomplete":
                .incomplete
            case 504 where payload.code == "chat_timed_out":
                .timedOut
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
