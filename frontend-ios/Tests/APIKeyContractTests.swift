@testable import CalCo
import Foundation
import Testing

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

@Suite(.serialized)
final class APIKeyContractTests {
    init() {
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

    @Test func listAndRevokeUseSessionPathsAndDecodeUnknownScope() async throws {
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

        #expect(keys.map(\.id) == ["key-1", "key-2"])
        #expect(keys[0].scope == .read)
        #expect(keys[0].lastUsedAt == nil)
        #expect(keys[0].expiresAt == nil)
        #expect(keys[1].scope == .unknown("future_scope"))
        #expect(keys[1].lastUsedAt == "2026-11-19T11:00:00Z")

        APIKeyURLProtocol.setHandler { request in
            recorder.record(request)
            return .init(statusCode: 204)
        }
        try await adapter.revokeAPIKey(id: "key-2")

        let listRequest = try #require(recorder.requests.first)
        #expect(listRequest.httpMethod == "GET")
        #expect(listRequest.url?.path == "/api/auth/api-keys")
        #expect(listRequest.value(forHTTPHeaderField: "Authorization") == nil)
        let revokeRequest = try #require(recorder.requests.last)
        #expect(revokeRequest.httpMethod == "DELETE")
        #expect(revokeRequest.url?.path == "/api/auth/api-keys/key-2")
        #expect(revokeRequest.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func createEncodesWireFieldsDecodesOneTimeSecretAndRedactsDescription() async throws {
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

        #expect(created.key.id == "key-2")
        #expect(created.key.scope == .readWrite)
        #expect(created.secret.value == "calco_pat_fixture_one_time")
        #expect(String(describing: created.secret) == "<redacted>")
        #expect(String(reflecting: created.secret) == "<redacted>")
        #expect(!String(describing: created.secret).contains(created.secret.value))

        let request = try #require(recorder.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/api/auth/api-keys")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let requestBody = try #require(bodyData(from: request))
        let object = try #require(
            JSONSerialization.jsonObject(with: requestBody) as? [String: Any],
        )
        #expect(object["name"] as? String == "Nightly backup")
        #expect(object["scope"] as? String == "read_write")
        #expect(object["expires_in_days"] as? Int == 30)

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
        let neverRequest = try #require(recorder.requests.last)
        let neverRequestBody = try #require(bodyData(from: neverRequest))
        let neverObject = try #require(
            JSONSerialization.jsonObject(with: neverRequestBody) as? [String: Any],
        )
        #expect(neverObject["scope"] as? String == "read")
        #expect(neverObject["expires_in_days"] == nil)
    }

    @Test func nameValidationMatchesBackendTrimScalarAndInvisibleRules() {
        #expect(
            (try? APIKeyNameValidator.validatedName(from: "  Script  ").get()) ==
                "Script",
        )
        #expect(
            (try? APIKeyNameValidator.validatedName(from: String(repeating: "a", count: 64)).get()) ==
                String(repeating: "a", count: 64),
        )
        #expect(
            APIKeyNameValidator.validatedName(from: String(repeating: "a", count: 65)) ==
                .failure(.tooLong),
        )
        #expect(
            APIKeyNameValidator.validatedName(from: String(repeating: "😀", count: 65)) ==
                .failure(.tooLong),
        )
        #expect(
            APIKeyNameValidator.validatedName(from: " \u{00A0}\n\u{0085} ") ==
                .failure(.required),
        )
        for value in ["Script\u{202E}", "\u{200B}", "\u{200D}", "line\u{2028}break", "Script\u{0007}"] {
            #expect(
                APIKeyNameValidator.validatedName(from: value) ==
                    .failure(.invalidCharacters),
                "Expected invalid characters for \(value)",
            )
        }
        #expect(
            APIKeyNameValidator.validatedName(from: "a\u{200D}b") ==
                .success("a\u{200D}b"),
        )
    }

    @Test func expiryChoicesStayWithinServerLimits() {
        #expect(APIKeyExpiryChoice.default == .days90)
        #expect(APIKeyExpiryChoice.days30.expiresInDays == 30)
        #expect(APIKeyExpiryChoice.days90.expiresInDays == 90)
        #expect(APIKeyExpiryChoice.days365.expiresInDays == 365)
        #expect(APIKeyExpiryChoice.never.expiresInDays == nil)

        for choice in APIKeyExpiryChoice.allCases {
            if let days = choice.expiresInDays {
                #expect(APIKeyExpiryChoice.isValidExpiryDays(days))
            }
        }
        #expect(!APIKeyExpiryChoice.isValidExpiryDays(0))
        #expect(!APIKeyExpiryChoice.isValidExpiryDays(3651))
        #expect(APIKeyExpiryChoice.isValidExpiryDays(1))
        #expect(APIKeyExpiryChoice.isValidExpiryDays(3650))
    }

    @Test func timestampParsingAndExpiredMetadata() throws {
        let fractional = try #require(APIKeyTimestamp.date(from: "2026-11-19T10:00:00.123456Z"))
        let plain = try #require(APIKeyTimestamp.date(from: "2026-11-19T10:00:00Z"))
        #expect(abs(fractional.timeIntervalSince1970 - (plain.timeIntervalSince1970 + 0.123456)) <= 0.001)

        let utc = try #require(TimeZone(secondsFromGMT: 0))
        #expect(
            APIKeyTimestamp.displayString(
                from: "2026-11-19T10:00:00Z",
                locale: Locale(identifier: "en_US"),
                timeZone: utc,
            ) ==
                "Nov 19, 2026",
        )
        #expect(
            APIKeyTimestamp.displayString(
                from: "not-a-dateT10:00:00Z",
                locale: Locale(identifier: "en_US"),
                timeZone: utc,
            ) ==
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
        let now = try #require(APIKeyTimestamp.date(from: "2026-11-19T10:00:00Z"))
        #expect(key.isExpired(at: now))
        #expect(!key.isExpired(at: now.addingTimeInterval(-86401)))
    }

    @Test func transportMapsURLErrorCodesAndPassthroughFailures() async throws {
        let client = makeClient()
        let request = try client.makeRequest(method: .get, path: ["keys"])

        APIKeyURLProtocol.setHandler { _ in .init(error: URLError(.timedOut)) }
        do {
            _ = try await client.send(request, as: String.self)
            Issue.record("A timed out transport must throw")
        } catch {
            #expect(error as? CalCoAPIError == .timeout)
        }

        APIKeyURLProtocol.setHandler { _ in .init(error: URLError(.cancelled)) }
        do {
            _ = try await client.send(request, as: String.self)
            Issue.record("A cancelled transport must throw")
        } catch {
            #expect(error as? CalCoAPIError == .cancelled)
        }

        APIKeyURLProtocol.setHandler { _ in .init(error: URLError(.networkConnectionLost)) }
        do {
            _ = try await client.send(request, as: String.self)
            Issue.record("A lost connection must throw")
        } catch {
            guard case let .network(message) = (error as? CalCoAPIError) else {
                Issue.record("Expected .network, got \(error)")
                return
            }
            #expect(!message.isEmpty)
        }
    }

    @Test func adapterMapsLimitAndAmbiguousServerFailures() async throws {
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
            Issue.record("Expected a limit failure")
        } catch {
            #expect(error as? APIKeyServiceError == .limitReached)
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
            Issue.record("Expected a server failure")
        } catch {
            let mapped = error as? APIKeyServiceError
            guard case .server = mapped else {
                Issue.record("Expected .server, got \(String(describing: mapped))")
                return
            }
            #expect(mapped?.isAmbiguousCreateFailure == true)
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
            Issue.record("Expected a rejected failure")
        } catch {
            guard case .rejected = error as? APIKeyServiceError else {
                Issue.record("Expected .rejected, got \(error)")
                return
            }
        }
    }
}
