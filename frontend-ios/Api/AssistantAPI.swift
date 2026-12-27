import Foundation

public extension CalCoAPIClient {
    static let assistantStatusTimeout: TimeInterval = 15
    /// Longer than the server's own 150 second limit, so its error arrives first.
    static let assistantChatTimeout: TimeInterval = 180

    func fetchAssistantStatus() async throws -> AssistantStatus {
        let request = try makeRequest(
            method: .get,
            path: ["api", "ai", "status"],
            timeout: Self.assistantStatusTimeout,
        )
        return try await send(request, as: AssistantStatus.self)
    }

    func requestAssistantChat(_ chat: ChatRequest) async throws -> ChatReply {
        let body = try AssistantMultipartBody(json: encodeBody(chat), photos: chat.photos)
        var request = try makeRequest(
            method: .post,
            path: ["api", "ai", "chat"],
            timeout: Self.assistantChatTimeout,
        )
        request.httpBody = body.data
        request.setValue(
            "multipart/form-data; boundary=\(body.boundary)",
            forHTTPHeaderField: "Content-Type",
        )
        return try await send(request, as: ChatReply.self)
    }
}

struct AssistantMultipartBody {
    let boundary: String
    let data: Data

    init(
        json: Data,
        photos: [AssistantPhoto] = [],
        boundary: String = "calco-boundary-\(UUID().uuidString)",
    ) {
        self.boundary = boundary
        var body = Data()
        body.appendUTF8("--\(boundary)\r\n")
        body.appendUTF8("Content-Disposition: form-data; name=\"request\"\r\n")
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
}

private extension Data {
    mutating func appendUTF8(_ value: String) {
        append(contentsOf: value.utf8)
    }
}
