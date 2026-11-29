import Foundation

// Pure service contracts retained from the retired legacy view-model files.
// No view model, store, or authority is restored.

public protocol AssistantServicing: Sendable {
    func assistantStatus() async throws -> AssistantStatus
    func requestDraft(
        purpose: AssistantDraftPurpose,
        conversation: AssistantConversation,
    ) async throws -> AssistantDraftTurn
}

public protocol BarcodeServicing: Sendable {
    func lookupBarcode(_ barcode: String) async throws -> BarcodeLookup
}

// Pure value declarations shared by the active reducers.

public typealias SearchSubmissionHandler = LogSubmissionHandler

enum LoginValidation: Equatable, Sendable {
    case serverRequired
    case serverInvalid
    case usernameRequired
    case passwordRequired
}

enum LoginFailure: Equatable, Sendable {
    case validation(LoginValidation)
    case authentication(AuthError)
}

public enum APIKeyCreateState: Equatable, Sendable {
    case editing
    case submitting
    case failed(String)
    case uncertain(String)
    case created
}

public enum APIKeyCopyState: Equatable, Sendable {
    case idle
    case copied
    case failed
}

public enum APIKeyRevokeState: Equatable, Sendable {
    case idle
    case revoking
    case failed(String)
}

public struct AssistantTranscriptMessage: Identifiable, Equatable, Sendable {
    public let id: Int
    public let role: AssistantConversationRole
    public let text: String

    public init(id: Int, role: AssistantConversationRole, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }
}
