@testable import CalCo
import XCTest

private final class APIKeyURLProtocol: URLProtocol {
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

private final class APIKeyRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []

    func record(_ request: URLRequest) {
        lock.withLock { storage.append(request) }
    }

    var requests: [URLRequest] {
        lock.withLock { storage }
    }
}

final class APIKeyContractTests: XCTestCase {
    override func setUp() {
        super.setUp()
        APIKeyURLProtocol.setHandler { _ in .init(statusCode: 500) }
    }

    private func makeClient() -> CalCoAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [APIKeyURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return CalCoAPIClient(
            baseURL: URL(string: "http://127.0.0.1:3002")!,
            session: session,
        )
    }

    private func json(
        _ raw: String,
        statusCode: Int = 200,
    ) -> APIKeyURLProtocol.Stub {
        .init(
            statusCode: statusCode,
            headers: ["Content-Type": "application/json"],
            body: Data(raw.utf8),
        )
    }

    private func errorJSON(code: String, message: String) -> String {
        #"{"error":{"code":"\#(code)","message":"\#(message)"}}"#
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

    func testListAndRevokeUseSessionPathsAndDecodeUnknownScope() async throws {
        let recorder = APIKeyRequestRecorder()
        APIKeyURLProtocol.setHandler { request in
            recorder.record(request)
            return self.json(
                """
                {"items":[
                  {"id":"key-1","name":"Backup","token_hint":"calco_pat_abc","scope":"read",
                   "created_at":"2026-11-19T10:00:00.123456Z","last_used_at":null,"expires_at":null},
                  {"id":"key-2","name":"Future","token_hint":"calco_pat_future","scope":"future_scope",
                   "created_at":"2026-11-18T10:00:00Z","last_used_at":"2026-11-19T11:00:00Z",
                   "expires_at":"2026-12-19T10:00:00Z"}
                ]}
                """,
            )
        }
        let adapter = CalCoAPIKeysServiceAdapter(client: makeClient())
        let keys = try await adapter.listAPIKeys()

        XCTAssertEqual(keys.map(\.id), ["key-1", "key-2"])
        XCTAssertEqual(keys[0].scope, .read)
        XCTAssertNil(keys[0].lastUsedAt)
        XCTAssertNil(keys[0].expiresAt)
        XCTAssertEqual(keys[1].scope, .unknown("future_scope"))
        XCTAssertEqual(keys[1].lastUsedAt, "2026-11-19T11:00:00Z")

        APIKeyURLProtocol.setHandler { request in
            recorder.record(request)
            return .init(statusCode: 204)
        }
        try await adapter.revokeAPIKey(id: "key-2")

        let listRequest = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(listRequest.httpMethod, "GET")
        XCTAssertEqual(listRequest.url?.path, "/api/auth/api-keys")
        XCTAssertNil(listRequest.value(forHTTPHeaderField: "Authorization"))
        let revokeRequest = try XCTUnwrap(recorder.requests.last)
        XCTAssertEqual(revokeRequest.httpMethod, "DELETE")
        XCTAssertEqual(revokeRequest.url?.path, "/api/auth/api-keys/key-2")
        XCTAssertNil(revokeRequest.value(forHTTPHeaderField: "Authorization"))
    }

    func testCreateEncodesWireFieldsDecodesOneTimeSecretAndRedactsDescription() async throws {
        let recorder = APIKeyRequestRecorder()
        APIKeyURLProtocol.setHandler { request in
            recorder.record(request)
            return self.json(
                """
                {
                  "id": "key-2",
                  "name": "Nightly backup",
                  "token_hint": "calco_pat_fixture",
                  "scope": "read_write",
                  "created_at": "2026-11-19T10:00:00Z",
                  "last_used_at": null,
                  "expires_at": "2026-12-19T10:00:00Z",
                  "token": "calco_pat_fixture_one_time"
                }
                """,
                statusCode: 201,
            )
        }
        let adapter = CalCoAPIKeysServiceAdapter(client: makeClient())
        let created = try await adapter.createAPIKey(
            APIKeyCreateRequest(name: "Nightly backup", scope: .readWrite, expiresInDays: 30),
        )

        XCTAssertEqual(created.key.id, "key-2")
        XCTAssertEqual(created.key.scope, .readWrite)
        XCTAssertEqual(created.secret.value, "calco_pat_fixture_one_time")
        XCTAssertEqual(String(describing: created.secret), "<redacted>")
        XCTAssertEqual(String(reflecting: created.secret), "<redacted>")
        XCTAssertFalse(String(describing: created.secret).contains(created.secret.value))

        let request = try XCTUnwrap(recorder.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/auth/api-keys")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(bodyData(from: request))) as? [String: Any],
        )
        XCTAssertEqual(object["name"] as? String, "Nightly backup")
        XCTAssertEqual(object["scope"] as? String, "read_write")
        XCTAssertEqual(object["expires_in_days"] as? Int, 30)

        APIKeyURLProtocol.setHandler { request in
            recorder.record(request)
            return self.json(
                """
                {"id":"key-3","name":"Backup","token_hint":"calco_pat","scope":"read",
                 "created_at":"2026-11-19T10:00:00Z","last_used_at":null,"expires_at":null,
                 "token":"calco_pat_never"}
                """,
                statusCode: 201,
            )
        }
        _ = try await adapter.createAPIKey(
            APIKeyCreateRequest(name: "Backup", scope: .read, expiresInDays: nil),
        )
        let neverRequest = try XCTUnwrap(recorder.requests.last)
        let neverObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(bodyData(from: neverRequest))) as? [String: Any],
        )
        XCTAssertEqual(neverObject["scope"] as? String, "read")
        XCTAssertNil(neverObject["expires_in_days"])
    }

    func testNameValidationMatchesBackendTrimScalarAndInvisibleRules() {
        XCTAssertEqual(
            try? APIKeyNameValidator.validatedName(from: "  Script  ").get(),
            "Script",
        )
        XCTAssertEqual(
            try? APIKeyNameValidator.validatedName(from: String(repeating: "a", count: 64)).get(),
            String(repeating: "a", count: 64),
        )
        XCTAssertEqual(
            APIKeyNameValidator.validatedName(from: String(repeating: "a", count: 65)),
            .failure(.tooLong),
        )
        XCTAssertEqual(
            APIKeyNameValidator.validatedName(from: String(repeating: "😀", count: 65)),
            .failure(.tooLong),
        )
        XCTAssertEqual(
            APIKeyNameValidator.validatedName(from: " \u{00A0}\n\u{0085} "),
            .failure(.required),
        )
        for value in ["Script\u{202E}", "\u{200B}", "\u{200D}", "line\u{2028}break", "Script\u{0007}"] {
            XCTAssertEqual(
                APIKeyNameValidator.validatedName(from: value),
                .failure(.invalidCharacters),
                "Expected invalid characters for \(value)",
            )
        }
        XCTAssertEqual(
            APIKeyNameValidator.validatedName(from: "a\u{200D}b"),
            .success("a\u{200D}b"),
        )
    }

    func testExpiryChoicesStayWithinServerLimits() {
        XCTAssertEqual(APIKeyExpiryChoice.default, .days90)
        XCTAssertEqual(APIKeyExpiryChoice.days30.expiresInDays, 30)
        XCTAssertEqual(APIKeyExpiryChoice.days90.expiresInDays, 90)
        XCTAssertEqual(APIKeyExpiryChoice.days365.expiresInDays, 365)
        XCTAssertNil(APIKeyExpiryChoice.never.expiresInDays)

        for choice in APIKeyExpiryChoice.allCases {
            if let days = choice.expiresInDays {
                XCTAssertTrue(APIKeyExpiryChoice.isValidExpiryDays(days))
            }
        }
        XCTAssertFalse(APIKeyExpiryChoice.isValidExpiryDays(0))
        XCTAssertFalse(APIKeyExpiryChoice.isValidExpiryDays(3651))
        XCTAssertTrue(APIKeyExpiryChoice.isValidExpiryDays(1))
        XCTAssertTrue(APIKeyExpiryChoice.isValidExpiryDays(3650))
    }

    func testTimestampParsingAndExpiredMetadata() throws {
        let fractional = try XCTUnwrap(APIKeyTimestamp.date(from: "2026-11-19T10:00:00.123456Z"))
        let plain = try XCTUnwrap(APIKeyTimestamp.date(from: "2026-11-19T10:00:00Z"))
        XCTAssertEqual(
            fractional.timeIntervalSince1970,
            plain.timeIntervalSince1970 + 0.123456,
            accuracy: 0.001,
        )

        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        XCTAssertEqual(
            APIKeyTimestamp.displayString(
                from: "2026-11-19T10:00:00Z",
                locale: Locale(identifier: "en_US"),
                timeZone: utc,
            ),
            "Nov 19, 2026",
        )
        XCTAssertEqual(
            APIKeyTimestamp.displayString(
                from: "not-a-dateT10:00:00Z",
                locale: Locale(identifier: "en_US"),
                timeZone: utc,
            ),
            "not-a-date",
            "An unparseable timestamp falls back to its date prefix instead of crashing",
        )

        let key = APIKey(
            id: "key-1",
            name: "Expired",
            tokenHint: "calco_pat_hint",
            scope: .read,
            createdAt: "2026-11-01T10:00:00Z",
            expiresAt: "2026-11-18T10:00:00Z",
        )
        let now = try XCTUnwrap(APIKeyTimestamp.date(from: "2026-11-19T10:00:00Z"))
        XCTAssertTrue(key.isExpired(at: now))
        XCTAssertFalse(key.isExpired(at: now.addingTimeInterval(-86401)))
    }

    func testTransportMapsURLErrorCodesAndPassthroughFailures() async throws {
        let client = makeClient()
        let request = try client.makeRequest(method: .get, path: ["keys"])

        APIKeyURLProtocol.setHandler { _ in .init(error: URLError(.timedOut)) }
        do {
            _ = try await client.send(request, as: String.self)
            XCTFail("A timed out transport must throw")
        } catch {
            XCTAssertEqual(error as? CalCoAPIError, .timeout)
        }

        APIKeyURLProtocol.setHandler { _ in .init(error: URLError(.cancelled)) }
        do {
            _ = try await client.send(request, as: String.self)
            XCTFail("A cancelled transport must throw")
        } catch {
            XCTAssertEqual(error as? CalCoAPIError, .cancelled)
        }

        APIKeyURLProtocol.setHandler { _ in .init(error: URLError(.networkConnectionLost)) }
        do {
            _ = try await client.send(request, as: String.self)
            XCTFail("A lost connection must throw")
        } catch {
            guard case let .network(message) = (error as? CalCoAPIError) else {
                return XCTFail("Expected .network, got \(error)")
            }
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testAdapterMapsLimitAndAmbiguousServerFailures() async {
        APIKeyURLProtocol.setHandler { _ in
            self.json(
                self.errorJSON(code: "api_key_limit_reached", message: "limit"),
                statusCode: 409,
            )
        }
        let service = CalCoAPIKeysServiceAdapter(client: makeClient())
        do {
            _ = try await service.createAPIKey(
                APIKeyCreateRequest(name: "Key", scope: .read, expiresInDays: nil),
            )
            XCTFail("Expected a limit failure")
        } catch {
            XCTAssertEqual(error as? APIKeyServiceError, .limitReached)
        }

        APIKeyURLProtocol.setHandler { _ in
            self.json(
                self.errorJSON(code: "internal_error", message: "internal server error"),
                statusCode: 500,
            )
        }
        do {
            _ = try await service.createAPIKey(
                APIKeyCreateRequest(name: "Key", scope: .read, expiresInDays: nil),
            )
            XCTFail("Expected a server failure")
        } catch {
            let mapped = error as? APIKeyServiceError
            guard case .server = mapped else {
                return XCTFail("Expected .server, got \(String(describing: mapped))")
            }
            XCTAssertTrue(mapped?.isAmbiguousCreateFailure == true)
        }

        APIKeyURLProtocol.setHandler { _ in
            self.json(
                self.errorJSON(code: "invalid_api_key_name", message: "invalid name"),
                statusCode: 400,
            )
        }
        do {
            _ = try await service.createAPIKey(
                APIKeyCreateRequest(name: "Key", scope: .read, expiresInDays: nil),
            )
            XCTFail("Expected a rejected failure")
        } catch {
            guard case .rejected = error as? APIKeyServiceError else {
                return XCTFail("Expected .rejected, got \(error)")
            }
        }
    }
}
