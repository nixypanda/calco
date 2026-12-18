@testable import CalCo
import XCTest

private final class LogsAPISummaryURLProtocol: URLProtocol {
    struct Stub {
        var statusCode: Int = 200
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body: Data = .init()
        var error: Error?
    }

    typealias Handler = (URLRequest) -> Stub

    private static let lock = NSLock()
    private static var storedHandler: Handler = { _ in Stub(statusCode: 500) }
    private static var storedRequests: [URLRequest] = []

    static func setHandler(_ handler: @escaping Handler) {
        lock.withLock {
            storedHandler = handler
            storedRequests = []
        }
    }

    static var requests: [URLRequest] {
        lock.withLock { storedRequests }
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let stub = Self.lock.withLock { () -> Stub in
            Self.storedRequests.append(request)
            return Self.storedHandler(request)
        }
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

final class LogsAPISummaryTests: XCTestCase {
    private let posix = Locale(identifier: "en_US_POSIX")
    private let from = LocalDiaryDate(year: 2026, month: 1, day: 1)
    private let toDate = LocalDiaryDate(year: 2026, month: 1, day: 31)

    private func makeClient() -> CalCoAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LogsAPISummaryURLProtocol.self]
        return CalCoAPIClient(
            baseURL: URL(string: "http://127.0.0.1:3999")!,
            session: URLSession(configuration: configuration),
        )
    }

    private func jsonStub(statusCode: Int, json: String) -> LogsAPISummaryURLProtocol.Stub {
        .init(statusCode: statusCode, body: Data(json.utf8))
    }

    func testLogSummariesRequestsInclusiveDateRangeAndDecodesDays() async throws {
        LogsAPISummaryURLProtocol.setHandler { _ in
            self.jsonStub(
                statusCode: 200,
                json: """
                {"days":[{"date":"2026-01-15","energy_kcal":"500","protein_g":"10","carbs_g":"20","fat_g":"5"}]}
                """,
            )
        }
        let client = makeClient()

        let days = try await client.logSummaries(from: from, to: toDate)

        XCTAssertEqual(LogsAPISummaryURLProtocol.requests.count, 1)
        let request = try XCTUnwrap(LogsAPISummaryURLProtocol.requests.first)
        XCTAssertEqual(request.httpMethod, "GET")
        let url = try XCTUnwrap(request.url)
        XCTAssertTrue(url.path.hasSuffix("/api/logs/summary"), "Unexpected path: \(url.path)")
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let queryItems = components.queryItems ?? []
        XCTAssertEqual(Set(queryItems.map(\.name)), ["from_date", "to_date"])
        XCTAssertEqual(queryItems.first(where: { $0.name == "from_date" })?.value, "2026-01-01")
        XCTAssertEqual(queryItems.first(where: { $0.name == "to_date" })?.value, "2026-01-31")

        XCTAssertEqual(days, [
            DiaryDaySummary(
                date: LocalDiaryDate(year: 2026, month: 1, day: 15),
                energyKcal: Decimal(500),
                proteinG: Decimal(10),
                carbsG: Decimal(20),
                fatG: Decimal(5),
            ),
        ])
    }

    func testDiaryServiceAdapterMapsSummaryErrors() async throws {
        let client = makeClient()
        let adapter = CalCoDiaryServiceAdapter(client: client)

        LogsAPISummaryURLProtocol.setHandler { _ in
            self.jsonStub(
                statusCode: 401,
                json: #"{"error":{"code":"unauthorized","message":"Sign in required."}}"#,
            )
        }
        do {
            _ = try await adapter.logSummaries(from: from, to: toDate)
            XCTFail("Expected unauthorized to throw")
        } catch {
            XCTAssertEqual(error as? DiaryServiceError, .unauthorized)
        }

        LogsAPISummaryURLProtocol.setHandler { _ in
            self.jsonStub(
                statusCode: 500,
                json: #"{"error":{"code":"internal","message":"offline"}}"#,
            )
        }
        do {
            _ = try await adapter.logSummaries(from: from, to: toDate)
            XCTFail("Expected server failure to throw")
        } catch {
            XCTAssertEqual(error as? DiaryServiceError, .server("offline"))
        }

        LogsAPISummaryURLProtocol.setHandler { _ in
            self.jsonStub(
                statusCode: 200,
                json: """
                {"days":[{"date":"2026-01-20","energy_kcal":"1850.5","protein_g":"90","carbs_g":"200","fat_g":"60.25"}]}
                """,
            )
        }
        let days = try await adapter.logSummaries(from: from, to: toDate)
        XCTAssertEqual(days, try [
            DiaryDaySummary(
                date: LocalDiaryDate(year: 2026, month: 1, day: 20),
                energyKcal: XCTUnwrap(Decimal(string: "1850.5", locale: posix)),
                proteinG: Decimal(90),
                carbsG: Decimal(200),
                fatG: XCTUnwrap(Decimal(string: "60.25", locale: posix)),
            ),
        ])
    }
}
