// The draft client uses multipart so text conversations and optional photos share the web endpoint.

import Foundation

public extension CalCoAPIClient {
    static let assistantStatusTimeout: TimeInterval = 15
    static let assistantDraftTimeout: TimeInterval = 120
    /// Longer than the server's own 90 second limit, so its error arrives first.
    static let assistantChatTimeout: TimeInterval = 120

    func fetchAssistantStatus() async throws -> AssistantStatus {
        let request = try makeRequest(
            method: .get,
            path: ["api", "ai", "food-assistant", "status"],
            timeout: Self.assistantStatusTimeout,
        )
        return try await send(request, as: AssistantStatus.self)
    }

    func requestAssistantChat(_ chat: ChatRequest) async throws -> ChatReply {
        let request = try makeRequest(
            method: .post,
            path: ["api", "ai", "chat"],
            body: encodeBody(chat),
            timeout: Self.assistantChatTimeout,
        )
        return try await send(request, as: ChatReply.self)
    }

    func requestAssistantDraft(
        purpose: AssistantDraftPurpose,
        conversation: AssistantConversation,
        photos: [AssistantPhoto],
    ) async throws -> AssistantDraftTurn {
        let body = try AssistantMultipartBody(
            conversation: conversation,
            purpose: purpose,
            photos: photos,
        )
        var request = try makeRequest(
            method: .post,
            path: ["api", "ai", "custom-food", "draft"],
            timeout: Self.assistantDraftTimeout,
        )
        request.httpBody = body.data
        request.setValue(
            "multipart/form-data; boundary=\(body.boundary)",
            forHTTPHeaderField: "Content-Type",
        )
        let envelope = try await send(request, as: AssistantDraftResponseEnvelope.self)
        return try AssistantDraftTurn.decode(envelope: envelope, purpose: purpose)
    }
}

struct AssistantMultipartBody {
    let boundary: String
    let data: Data

    init(
        conversation: AssistantConversation,
        purpose: AssistantDraftPurpose,
        photos: [AssistantPhoto] = [],
        boundary: String = "calco-boundary-\(UUID().uuidString)",
    ) throws {
        self.boundary = boundary
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json: Data
        do {
            json = try encoder.encode(
                ConversationBody(
                    purpose: purpose.rawValue,
                    turns: conversation.turns.map {
                        ConversationTurnBody(role: $0.role.rawValue, text: $0.text)
                    },
                ),
            )
        } catch {
            throw CalCoAPIError.encoding(error.localizedDescription)
        }
        var body = Data()
        body.appendUTF8("--\(boundary)\r\n")
        body.appendUTF8("Content-Disposition: form-data; name=\"conversation\"\r\n")
        body.appendUTF8("Content-Type: application/json\r\n")
        body.appendUTF8("\r\n")
        body.append(json)
        for (index, photo) in photos.enumerated() {
            body.appendUTF8("\r\n--\(boundary)\r\n")
            body.appendUTF8(
                "Content-Disposition: form-data; name=\"photos\"; filename=\"photo-\(index + 1).jpg\"\r\n",
            )
            body.appendUTF8("Content-Type: image/jpeg\r\n")
            body.appendUTF8("\r\n")
            body.append(photo.jpegData)
        }
        body.appendUTF8("\r\n--\(boundary)--\r\n")
        data = body
    }

    private struct ConversationBody: Encodable {
        let purpose: String
        let turns: [ConversationTurnBody]
    }

    private struct ConversationTurnBody: Encodable {
        let role: String
        let text: String
    }
}

private extension Data {
    mutating func appendUTF8(_ value: String) {
        append(contentsOf: value.utf8)
    }
}
