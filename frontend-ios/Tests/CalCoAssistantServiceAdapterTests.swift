@testable import CalCo
import ComposableArchitecture
import XCTest

private final class AssistantAdapterURLProtocol: URLProtocol {
    struct Stub {
        let statusCode: Int
        let headers: [String: String]
        let body: Data
        let error: Error?

        init(
            statusCode: Int = 200,
            headers: [String: String] = [:],
            body: Data = Data(),
            error: Error? = nil,
        ) {
            self.statusCode = statusCode
            self.headers = headers
            self.body = body
            self.error = error
        }
    }

    typealias Handler = (URLRequest) -> Stub

    private static let lock = NSLock()
    private static var storedHandler: Handler = { _ in Stub(statusCode: 500) }

    static func setHandler(_ handler: @escaping Handler) {
        lock.withLock { storedHandler = handler }
    }

    private static var handler: Handler {
        lock.withLock { storedHandler }
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let stub = Self.handler(request)
        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "http://localhost")!,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers,
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class CalCoAssistantServiceAdapterTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AssistantAdapterURLProtocol.setHandler { _ in .init(statusCode: 500) }
    }

    private func payload(code: String, message: String) -> APIErrorPayload {
        APIErrorPayload(code: code, message: message)
    }

    private func makeClient() -> CalCoAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AssistantAdapterURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return CalCoAPIClient(
            baseURL: URL(string: "http://127.0.0.1:3002")!,
            session: session,
        )
    }

    private func makeConversation() throws -> AssistantConversation {
        try AssistantConversation(turns: [.init(role: .user, text: "hi")])
    }

    private func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                stream.read(
                    rawBuffer.bindMemory(to: UInt8.self).baseAddress!,
                    maxLength: rawBuffer.count,
                )
            }
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0 ..< count])
        }
        return data
    }

    func testPhotoErrorCodesOn400And413MapToPhotosRejected() {
        let message = "Photos could not be used."
        let rows: [(Int, String)] = [
            (400, "photo_too_large"),
            (413, "photo_too_large"),
            (400, "photos_too_large"),
            (413, "photos_too_large"),
            (400, "photos_not_supported"),
            (400, "too_many_photos"),
            (400, "photo_unsupported_type"),
            (400, "photo_type_mismatch"),
            (400, "photo_type_required"),
            (400, "photo_empty"),
            (400, "photo_file_required"),
            (400, "photo_invalid"),
            (400, "photo_dimensions_too_large"),
        ]
        for (statusCode, code) in rows {
            let mapped = CalCoAssistantServiceAdapter.map(.badStatus(
                statusCode: statusCode,
                payload: payload(code: code, message: message),
            ))
            XCTAssertEqual(
                mapped,
                .photosRejected(message),
                "Expected \(statusCode) \(code) to map to photosRejected",
            )
        }
    }

    func testNonPhotoBadRequestAndPayloadTooLargeStayInvalidInput() {
        let rows: [(Int, String)] = [
            (400, "invalid_conversation"),
            (400, "conversation_empty"),
            (400, "conversation_too_long"),
            (400, "invalid_multipart"),
            (400, "unexpected_field"),
            (400, "too_many_fields"),
            (413, "payload_too_large"),
            (413, "conversation_too_large"),
        ]
        for (statusCode, code) in rows {
            let mapped = CalCoAssistantServiceAdapter.map(.badStatus(
                statusCode: statusCode,
                payload: payload(code: code, message: "Bad request."),
            ))
            XCTAssertEqual(mapped, .invalidInput("Bad request."), "\(statusCode) \(code)")
            XCTAssertNotEqual(mapped, .photosRejected("Bad request."), "\(statusCode) \(code)")
        }
    }

    func testExistingNonPhotoMappingIsUnchanged() {
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.cancelled), .cancelled)
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.unauthorized(nil)), .sessionExpired)
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.timeout), .timedOut)
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.network("down")), .networkUnavailable)
        XCTAssertEqual(
            CalCoAssistantServiceAdapter.map(.rateLimited(retryAfterSeconds: 7)),
            .rateLimited(retryAfterSeconds: 7),
        )
        XCTAssertEqual(
            CalCoAssistantServiceAdapter.map(.badStatus(
                statusCode: 502,
                payload: payload(code: "provider_unavailable", message: "Provider"),
            )),
            .providerUnavailable,
        )
        XCTAssertEqual(
            CalCoAssistantServiceAdapter.map(.badStatus(
                statusCode: 503,
                payload: payload(code: "assistant_disabled", message: "Disabled"),
            )),
            .disabled,
        )
        XCTAssertEqual(
            CalCoAssistantServiceAdapter.map(.badStatus(
                statusCode: 500,
                payload: payload(code: "assistant_error", message: "Boom"),
            )),
            .server("Boom"),
        )
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.invalidURL), .invalidResponse)
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.invalidResponse), .invalidResponse)
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.decoding("x")), .invalidResponse)
        XCTAssertEqual(CalCoAssistantServiceAdapter.map(.encoding("x")), .invalidResponse)
    }

    func testRequestDraftSendsPhotosExactBodyAndDecodesDraft() async throws {
        let recorded = LockIsolated<[URLRequest]>([])
        AssistantAdapterURLProtocol.setHandler { request in
            recorded.withValue { $0.append(request) }
            return .init(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(
                    """
                    {
                      "assistant_message": "Review before saving.",
                      "status": "draft_ready",
                      "draft": {
                        "name": "Oats",
                        "categories": [],
                        "nutrients": [
                          {"code": "ENERGY_KCAL", "amount_per_100g": "380"},
                          {"code": "PROTEIN_G", "amount_per_100g": "10"},
                          {"code": "CARBS_G", "amount_per_100g": "60"},
                          {"code": "FAT_G", "amount_per_100g": "8"}
                        ],
                        "servings": []
                      },
                      "warnings": []
                    }
                    """.utf8,
                ),
            )
        }
        let adapter = CalCoAssistantServiceAdapter(client: makeClient())
        let conversation = try makeConversation()
        let firstPhoto = AssistantPhoto(
            id: UUID(0),
            jpegData: Data([0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9]),
            thumbnail: Data([0xFF, 0xD8, 0xD1, 0xD9]),
        )
        let secondPhoto = AssistantPhoto(
            id: UUID(1),
            jpegData: Data([0xFF, 0xD8, 0x03, 0x04, 0xFF, 0xD9]),
            thumbnail: Data([0xFF, 0xD8, 0xD2, 0xD9]),
        )

        let turn = try await adapter.requestDraft(
            purpose: .customFood,
            conversation: conversation,
            photos: [firstPhoto, secondPhoto],
        )

        let requests = recorded.value
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/ai/custom-food/draft")
        let contentType = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
        let prefix = "multipart/form-data; boundary="
        XCTAssertTrue(contentType.hasPrefix(prefix))
        let boundary = String(contentType.dropFirst(prefix.count))
        XCTAssertFalse(boundary.isEmpty)
        let requestBody = try XCTUnwrap(bodyData(from: request))
        let expectedBody = try AssistantMultipartBody(
            conversation: conversation,
            purpose: .customFood,
            photos: [firstPhoto, secondPhoto],
            boundary: boundary,
        ).data
        XCTAssertEqual(requestBody, expectedBody)
        XCTAssertNil(requestBody.range(of: firstPhoto.thumbnail))
        XCTAssertNil(requestBody.range(of: secondPhoto.thumbnail))
        XCTAssertEqual(
            turn,
            .draftReady(
                assistantMessage: "Review before saving.",
                draft: AssistantFoodDraftPayload(
                    name: "Oats",
                    categories: [],
                    nutrients: [
                        AssistantDraftNutrient(code: "ENERGY_KCAL", amountPer100g: "380"),
                        AssistantDraftNutrient(code: "PROTEIN_G", amountPer100g: "10"),
                        AssistantDraftNutrient(code: "CARBS_G", amountPer100g: "60"),
                        AssistantDraftNutrient(code: "FAT_G", amountPer100g: "8"),
                    ],
                    servings: [],
                ),
                suggestedLog: nil,
                warnings: [],
            ),
        )
    }

    func testRequestDraftMapsPhotoTooLargeResponseToPhotosRejected() async throws {
        let conversation = try makeConversation()
        let photo = AssistantPhoto(
            id: UUID(0),
            jpegData: Data([0xFF, 0xD8, 0x01, 0xFF, 0xD9]),
            thumbnail: Data([0xFF, 0xD8, 0xD1, 0xD9]),
        )
        AssistantAdapterURLProtocol.setHandler { _ in
            .init(
                statusCode: 413,
                headers: ["Content-Type": "application/json"],
                body: Data(
                    #"{"error":{"code":"photos_too_large","message":"Photos together are too large after processing"}}"#
                        .utf8,
                ),
            )
        }
        let adapter = CalCoAssistantServiceAdapter(client: makeClient())
        do {
            _ = try await adapter.requestDraft(
                purpose: .customFood,
                conversation: conversation,
                photos: [photo],
            )
            XCTFail("Expected photosRejected")
        } catch {
            XCTAssertEqual(
                error as? AssistantServiceError,
                .photosRejected("Photos together are too large after processing"),
            )
        }

        AssistantAdapterURLProtocol.setHandler { _ in
            .init(
                statusCode: 400,
                headers: ["Content-Type": "application/json"],
                body: Data(
                    #"{"error":{"code":"invalid_conversation","message":"Conversation is invalid"}}"#.utf8,
                ),
            )
        }
        do {
            _ = try await adapter.requestDraft(
                purpose: .customFood,
                conversation: conversation,
                photos: [photo],
            )
            XCTFail("Expected invalidInput")
        } catch {
            XCTAssertEqual(
                error as? AssistantServiceError,
                .invalidInput("Conversation is invalid"),
            )
        }
    }
}
