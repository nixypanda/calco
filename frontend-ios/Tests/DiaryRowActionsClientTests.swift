@testable import CalCo
import ComposableArchitecture
import XCTest

private final class DiaryRowActionsURLProtocol: URLProtocol {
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

final class DiaryRowActionsClientTests: XCTestCase {
    private let today = LocalDiaryDate(year: 2026, month: 12, day: 3)
    private let history = LocalDiaryDate(year: 2026, month: 12, day: 2)
    private let context = LogUndoClient.RequestContext(
        accountID: "acct-1",
        generation: 7,
        ownerID: UUID(1),
    )

    private func makeClient() -> CalCoAPIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiaryRowActionsURLProtocol.self]
        return CalCoAPIClient(
            baseURL: URL(string: "http://127.0.0.1:3999")!,
            session: URLSession(configuration: configuration),
        )
    }

    private func live(
        _ client: CalCoAPIClient,
        current: @escaping @MainActor @Sendable (String, UInt64) -> Bool = { _, _ in true },
    ) -> DiaryRowActionsClient {
        DiaryRowActionsClient.live(client: client, isCurrentSession: current)
    }

    private func stub(statusCode: Int, json: String) -> DiaryRowActionsURLProtocol.Stub {
        .init(statusCode: statusCode, body: Data(json.utf8))
    }

    private func foodLogJSON(
        id: String,
        date: LocalDiaryDate,
        mealSlot: String?,
        itemType: String = "product",
        itemID: String = "qa-apple",
        itemName: String = "Native QA Apple",
        amount: String = "125.5",
        notes: String? = nil,
    ) -> String {
        let slot = mealSlot.map { "\"meal_slot\":\"\($0)\"," } ?? ""
        let notesJSON = notes.map { ",\"notes\":\"\($0)\"" } ?? ""
        return """
        {"id":"\(id)","log_date":"\(date.formatted)",\(slot)\
        "item":{"type":"\(itemType)","id":"\(itemID)","name":"\(itemName)"},\
        "quantity":{"amount":"\(amount)","unit":"g"},\
        "nutrients":[{"code":"ENERGY_KCAL","amount":"100","unit":"kcal"}]\(notesJSON)}
        """
    }

    private func bodyData(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let capacity = 4096
        var buffer = [UInt8](repeating: 0, count: capacity)
        while stream.hasBytesAvailable {
            let count = buffer.withUnsafeMutableBytes { stream.read(
                $0.bindMemory(to: UInt8.self).baseAddress!,
                maxLength: capacity,
            ) }
            guard count > 0 else { break }
            data.append(contentsOf: buffer[0 ..< count])
        }
        return data
    }

    private func jsonObject(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(bodyData(from: request))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func productIntent(key: String = "copy-key-1") -> DiaryCopyIntent {
        DiaryCopyIntent(
            id: UUID(10),
            sourceLogID: "hist-log-001",
            sourceDate: history,
            foodName: "Historical Oats",
            destinationDate: today,
            timeZone: "Europe/London",
            mealSlot: .breakfast,
            item: ItemReference(itemType: .product, id: "qa-apple"),
            quantity: NutritionQuantity(amount: "125.5", unit: "g"),
            notes: "spaces ü/slash",
            idempotencyKey: key,
        )
    }

    /// Copy encodes the full captured intent; a retry after a 503 replays
    /// byte-identical bytes (same idempotency key) and must not auto-retry.
    func testCopyEncodesCapturedRequestAndRetryBytesAreIdentical() async throws {
        let cases: [(intent: DiaryCopyIntent, itemType: String, itemID: String, createdID: String)] = [
            (productIntent(), "product", "qa-apple", "created-product"),
            (
                DiaryCopyIntent(
                    id: UUID(11),
                    sourceLogID: "hist-log-003",
                    sourceDate: history,
                    foodName: "Historical Rice",
                    destinationDate: today,
                    timeZone: "America/New_York",
                    mealSlot: nil,
                    item: ItemReference(itemType: .meal, id: "qa-meal-1"),
                    quantity: NutritionQuantity(amount: "100", unit: "g"),
                    notes: nil,
                    idempotencyKey: "meal-key",
                ),
                "meal", "qa-meal-1", "created-meal",
            ),
        ]
        for entry in cases {
            let client = makeClient()
            let calls = LockIsolated(0)
            let intent = entry.intent
            DiaryRowActionsURLProtocol.setHandler { _ in
                let call = calls.withValue { $0 += 1; return $0 }
                if call == 1 {
                    return self.stub(
                        statusCode: 503,
                        json: #"{"error":{"code":"temporarily_unavailable","message":"Retry"}}"#,
                    )
                }
                return self.stub(
                    statusCode: 201,
                    json: self.foodLogJSON(
                        id: entry.createdID, date: self.today,
                        mealSlot: intent.mealSlot.map(\.rawValue),
                        itemType: entry.itemType, itemID: entry.itemID,
                    ),
                )
            }
            let rowClient = live(client)
            let firstCopy = await rowClient.copy(context, intent)
            XCTAssertEqual(firstCopy, .failure(.requestFailed))
            guard case let .success(log) = await rowClient.copy(context, intent) else {
                return XCTFail("Expected the retried copy to succeed.")
            }
            XCTAssertEqual(log.id, entry.createdID)

            let requests = DiaryRowActionsURLProtocol.requests
            XCTAssertEqual(requests.count, 2)
            for request in requests {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/api/logs")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8")
            }
            let firstBody = try XCTUnwrap(bodyData(from: requests[0]))
            XCTAssertEqual(
                firstBody,
                try XCTUnwrap(bodyData(from: requests[1])),
                "Retry must replay byte-identical bytes.",
            )
            let body = try jsonObject(requests[0])
            XCTAssertEqual(body["log_date"] as? String, today.formatted)
            XCTAssertEqual(body["device_timezone"] as? String, intent.timeZone)
            XCTAssertEqual(body["idempotency_key"] as? String, intent.idempotencyKey)
            if let slot = intent.mealSlot {
                XCTAssertEqual(body["meal_slot"] as? String, slot.rawValue)
                XCTAssertEqual(body["notes"] as? String, intent.notes)
            } else {
                XCTAssertNil(body["meal_slot"])
                XCTAssertTrue(body["notes"] is NSNull, "Nil notes must be encoded as explicit null.")
            }
            let item = try XCTUnwrap(body["item"] as? [String: Any])
            XCTAssertEqual(item["type"] as? String, entry.itemType)
            XCTAssertEqual(item["id"] as? String, entry.itemID)
            XCTAssertNil(body["source_log_id"])
            XCTAssertNil(body["source_date"])
            XCTAssertNil(body["food_name"])
            let quantity = try XCTUnwrap(body["quantity"] as? [String: Any])
            XCTAssertEqual(quantity["amount"] as? String, intent.quantity.amount)
            XCTAssertEqual(quantity["unit"] as? String, intent.quantity.unit)
        }
    }

    func testMoveEncodesOnlyMealSlotAndPreservesAuthoritativeResponse() async throws {
        let client = makeClient()
        DiaryRowActionsURLProtocol.setHandler { _ in
            self.stub(
                statusCode: 200,
                json: self.foodLogJSON(
                    id: "hist-log-001", date: self.history, mealSlot: "lunch",
                    amount: "100", notes: "Retained",
                ),
            )
        }
        let intent = DiaryMoveIntent(
            id: UUID(12),
            logID: "hist-log-001",
            date: history,
            foodName: "Historical Oats",
            toSlot: .lunch,
        )
        guard case let .success(log) = await live(client).move(context, intent) else {
            return XCTFail("Expected the move to return the authoritative log.")
        }
        XCTAssertEqual(log.id, "hist-log-001")
        XCTAssertEqual(log.mealSlot, .lunch)
        XCTAssertEqual(log.notes, "Retained")

        let requests = DiaryRowActionsURLProtocol.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].httpMethod, "PUT")
        XCTAssertEqual(requests[0].url?.path, "/api/logs/hist-log-001")
        let body = try jsonObject(requests[0])
        XCTAssertEqual(body.count, 1, "Move must send only meal_slot.")
        XCTAssertEqual(body["meal_slot"] as? String, "lunch")
    }

    func testRowActionsLiveClientGuardsSessionBeforeAndAfterBothTransports() async {
        for move in [true, false] {
            let client = makeClient()
            DiaryRowActionsURLProtocol.setHandler { _ in
                self.stub(
                    statusCode: move ? 200 : 201,
                    json: self.foodLogJSON(
                        id: move ? "hist-log-001" : "created",
                        date: move ? self.history : self.today,
                        mealSlot: move ? "lunch" : "breakfast",
                    ),
                )
            }
            let moveIntent = DiaryMoveIntent(
                id: UUID(1), logID: "hist-log-001", date: history,
                foodName: "Historical Oats", toSlot: .lunch,
            )
            let copyIntent = productIntent()
            let current = LockIsolated(false)
            let rowClient = live(client) { _, _ in current.value }
            let rejected = move ? await rowClient.move(context, moveIntent) : await rowClient.copy(context, copyIntent)
            XCTAssertEqual(rejected, .failure(.sessionChanged))
            XCTAssertTrue(DiaryRowActionsURLProtocol.requests.isEmpty)

            let checks = LockIsolated(0)
            let switching = live(client) { _, _ in checks.withValue { $0 += 1; return $0 == 1 } }
            let switched = move ? await switching.move(context, moveIntent) : await switching.copy(context, copyIntent)
            XCTAssertEqual(switched, .failure(.sessionChanged))
            XCTAssertEqual(DiaryRowActionsURLProtocol.requests.count, 1)
        }

        for status in [401, 503] {
            let client = makeClient()
            DiaryRowActionsURLProtocol.setHandler { _ in
                self.stub(statusCode: status, json: #"{"error":{"code":"x","message":"x"}}"#)
            }
            let expected: DiaryRowActionsClient.Failure = status == 401 ? .sessionExpired : .requestFailed
            let move = DiaryMoveIntent(
                id: UUID(2), logID: "hist-log-001", date: history,
                foodName: "Historical Oats", toSlot: .lunch,
            )
            let moveResult = await live(client).move(context, move)
            XCTAssertEqual(moveResult, .failure(expected))
            XCTAssertEqual(DiaryRowActionsURLProtocol.requests.count, 1, "The client must not auto-retry.")
            let awaited0 = await live(client).copy(context, productIntent())
            XCTAssertEqual(awaited0, .failure(expected))
            XCTAssertEqual(DiaryRowActionsURLProtocol.requests.count, 2, "Copy must not auto-retry either.")
        }
    }
}
