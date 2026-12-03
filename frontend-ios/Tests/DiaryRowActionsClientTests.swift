@testable import CalCo
import ComposableArchitecture
import XCTest

private final class DiaryRowActionsURLProtocol: URLProtocol {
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

    private static func handle(_ request: URLRequest) -> Stub {
        lock.withLock {
            storedRequests.append(request)
            return storedHandler(request)
        }
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let stub = Self.handle(request)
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

    private func stub(
        statusCode: Int,
        json: String,
    ) -> DiaryRowActionsURLProtocol.Stub {
        .init(
            statusCode: statusCode,
            headers: ["Content-Type": "application/json"],
            body: Data(json.utf8),
        )
    }

    private func foodLogJSON(
        id: String,
        date: LocalDiaryDate,
        mealSlot: String?,
        itemType: String = "product",
        itemID: String = "qa-apple",
        itemName: String = "Native QA Apple",
        amount: String = "125.5",
        unit: String = "g",
        notes: String? = nil,
    ) -> String {
        var object: [String: Any] = [
            "id": id,
            "log_date": date.formatted,
            "item": ["type": itemType, "id": itemID, "name": itemName],
            "quantity": ["amount": amount, "unit": unit],
            "nutrients": [
                ["code": "ENERGY_KCAL", "amount": "100", "unit": "kcal"],
            ],
        ]
        if let mealSlot {
            object["meal_slot"] = mealSlot
        }
        if let notes {
            object["notes"] = notes
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return json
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

    private func jsonObject(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(bodyData(from: request))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func productIntent(
        amount: String = "125.5",
        notes: String? = "spaces ü/slash",
        key: String = "copy-key-1",
    ) -> DiaryCopyIntent {
        DiaryCopyIntent(
            id: UUID(10),
            sourceLogID: "hist-log-001",
            sourceDate: history,
            foodName: "Historical Oats",
            destinationDate: today,
            timeZone: "Europe/London",
            mealSlot: .breakfast,
            item: ItemReference(itemType: .product, id: "qa-apple"),
            quantity: NutritionQuantity(amount: amount, unit: "g"),
            notes: notes,
            idempotencyKey: key,
        )
    }

    func testProductCopyEncodesFullCapturedRequestAndRetryBytesAreIdentical() async throws {
        let client = makeClient()
        let calls = LockIsolated(0)
        DiaryRowActionsURLProtocol.setHandler { _ in
            let call = calls.withValue { value in
                value += 1
                return value
            }
            if call == 1 {
                return self.stub(
                    statusCode: 503,
                    json: #"{"error":{"code":"temporarily_unavailable","message":"Retry"}}"#,
                )
            }
            return self.stub(
                statusCode: 201,
                json: self.foodLogJSON(id: "created-product", date: self.today, mealSlot: "breakfast"),
            )
        }
        let rowClient = live(client)
        let intent = productIntent()

        let first = await rowClient.copy(context, intent)
        XCTAssertEqual(first, .failure(.requestFailed))
        let second = await rowClient.copy(context, intent)
        guard case let .success(log) = second else {
            return XCTFail("Expected the retried copy to succeed.")
        }
        XCTAssertEqual(log.id, "created-product")

        let requests = DiaryRowActionsURLProtocol.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/logs")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8")
        }
        let firstBody = try XCTUnwrap(bodyData(from: requests[0]))
        let secondBody = try XCTUnwrap(bodyData(from: requests[1]))
        XCTAssertEqual(firstBody, secondBody, "Retry must replay byte-identical bytes.")
        let body = try jsonObject(requests[0])
        XCTAssertEqual(body["log_date"] as? String, today.formatted)
        XCTAssertEqual(body["device_timezone"] as? String, "Europe/London")
        XCTAssertEqual(body["meal_slot"] as? String, "breakfast")
        XCTAssertEqual(body["notes"] as? String, "spaces ü/slash")
        XCTAssertEqual(body["idempotency_key"] as? String, "copy-key-1")
        let item = try XCTUnwrap(body["item"] as? [String: Any])
        XCTAssertEqual(item["type"] as? String, "product")
        XCTAssertEqual(item["id"] as? String, "qa-apple")
        let quantity = try XCTUnwrap(body["quantity"] as? [String: Any])
        XCTAssertEqual(quantity["amount"] as? String, "125.5")
        XCTAssertEqual(quantity["unit"] as? String, "g")
        XCTAssertNil(body["source_log_id"])
        XCTAssertNil(body["source_date"])
        XCTAssertNil(body["food_name"])
    }

    func testMealCopyEncodesMealItemNilSlotAndNullNotesWithStableKey() async throws {
        let client = makeClient()
        var attempts = 0
        DiaryRowActionsURLProtocol.setHandler { _ in
            attempts += 1
            if attempts == 1 {
                return self.stub(
                    statusCode: 503,
                    json: #"{"error":{"code":"temporarily_unavailable","message":"Retry"}}"#,
                )
            }
            return self.stub(
                statusCode: 200,
                json: self.foodLogJSON(
                    id: "created-meal", date: self.today, mealSlot: nil,
                    itemType: "meal", itemID: "qa-meal-1", itemName: "QA Meal",
                    amount: "100",
                ),
            )
        }
        let intent = DiaryCopyIntent(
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
        )
        let rowClient = live(client)
        let first = await rowClient.copy(context, intent)
        XCTAssertEqual(first, .failure(.requestFailed))
        let second = await rowClient.copy(context, intent)
        guard case let .success(log) = second else {
            return XCTFail("Expected the retried meal copy to succeed.")
        }
        XCTAssertEqual(log.id, "created-meal")
        XCTAssertEqual(log.item, .meal(MealLogItemSnapshot(id: "qa-meal-1", name: "QA Meal")))

        let requests = DiaryRowActionsURLProtocol.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(
            try XCTUnwrap(bodyData(from: requests[0])),
            try XCTUnwrap(bodyData(from: requests[1])),
        )
        let body = try jsonObject(requests[0])
        XCTAssertNil(body["meal_slot"])
        XCTAssertTrue(body["notes"] is NSNull, "Nil notes must be encoded as explicit null.")
        let item = try XCTUnwrap(body["item"] as? [String: Any])
        XCTAssertEqual(item["type"] as? String, "meal")
        XCTAssertEqual(item["id"] as? String, "qa-meal-1")
        XCTAssertEqual(body["device_timezone"] as? String, "America/New_York")
        XCTAssertEqual(body["log_date"] as? String, today.formatted)
        XCTAssertEqual(body["idempotency_key"] as? String, "meal-key")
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
        let result = await live(client).move(context, intent)
        guard case let .success(log) = result else {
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
        XCTAssertEqual(body.count, 1)
        XCTAssertEqual(body["meal_slot"] as? String, "lunch")
        XCTAssertNil(body["log_date"])
        XCTAssertNil(body["quantity"])
        XCTAssertNil(body["notes"])
        XCTAssertNil(body["idempotency_key"])
    }

    func testRowActionsLiveClientGuardsSessionBeforeAndAfterBothTransports() async {
        for move in [true, false] {
            let client = makeClient()
            DiaryRowActionsURLProtocol.setHandler { _ in
                if move {
                    return self.stub(
                        statusCode: 200,
                        json: self.foodLogJSON(
                            id: "hist-log-001", date: self.history, mealSlot: "lunch",
                        ),
                    )
                }
                return self.stub(
                    statusCode: 201,
                    json: self.foodLogJSON(id: "created", date: self.today, mealSlot: "breakfast"),
                )
            }
            let current = LockIsolated(true)
            let rowClient = live(client) { _, _ in current.value }
            current.withValue { $0 = false }
            let moveIntent = DiaryMoveIntent(
                id: UUID(1), logID: "hist-log-001", date: history,
                foodName: "Historical Oats", toSlot: .lunch,
            )
            let copyIntent = productIntent()
            let rejected = move
                ? await rowClient.move(context, moveIntent)
                : await rowClient.copy(context, copyIntent)
            XCTAssertEqual(rejected, .failure(.sessionChanged))
            XCTAssertTrue(DiaryRowActionsURLProtocol.requests.isEmpty)

            current.withValue { $0 = true }
            let checks = LockIsolated(0)
            let switching = live(client) { _, _ in
                checks.withValue {
                    $0 += 1
                    return $0 == 1
                }
            }
            let switched = move
                ? await switching.move(context, moveIntent)
                : await switching.copy(context, copyIntent)
            XCTAssertEqual(switched, .failure(.sessionChanged))
            XCTAssertEqual(DiaryRowActionsURLProtocol.requests.count, 1)
        }

        for status in [401, 503] {
            let client = makeClient()
            DiaryRowActionsURLProtocol.setHandler { _ in
                .init(
                    statusCode: status,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"error":{"code":"x","message":"x"}}"#.utf8),
                )
            }
            let result = await live(client).move(
                context,
                DiaryMoveIntent(
                    id: UUID(2), logID: "hist-log-001", date: history,
                    foodName: "Historical Oats", toSlot: .lunch,
                ),
            )
            let expected: DiaryRowActionsClient.Failure = status == 401 ? .sessionExpired : .requestFailed
            XCTAssertEqual(result, .failure(expected))
            XCTAssertEqual(DiaryRowActionsURLProtocol.requests.count, 1, "The client must not auto-retry.")
            let copyResult = await live(client).copy(context, productIntent())
            XCTAssertEqual(copyResult, .failure(expected))
            XCTAssertEqual(DiaryRowActionsURLProtocol.requests.count, 2, "Copy must not auto-retry either.")
        }
    }

    func testLostCopyResponseRetryReplaysSameBodyWithoutSecondCreatedLog() async throws {
        let client = makeClient()
        var attempts = 0
        var stored: [String: (body: Data, id: String, response: String)] = [:]
        let createdID = "idempotent-created"
        DiaryRowActionsURLProtocol.setHandler { request in
            attempts += 1
            guard let object = try? self.jsonObject(request),
                  let key = object["idempotency_key"] as? String,
                  let canonical = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            else {
                XCTFail("Expected a keyed JSON create request.")
                return self.stub(statusCode: 400, json: "{}")
            }
            if let existing = stored[key] {
                guard existing.body == canonical else {
                    return self.stub(
                        statusCode: 409,
                        json: #"{"error":{"code":"conflict","message":"Key reused with different body"}}"#,
                    )
                }
                return self.stub(statusCode: 200, json: existing.response)
            }
            let id = stored.isEmpty ? createdID : "created-\(stored.count + 1)"
            let response = self.foodLogJSON(id: id, date: self.today, mealSlot: "breakfast")
            stored[key] = (canonical, id, response)
            if stored.count == 1 {
                // Commit before losing the response; only an identical replay may recover it.
                return .init(error: URLError(.networkConnectionLost))
            }
            return self.stub(statusCode: 201, json: response)
        }
        let rowClient = live(client)
        let intent = productIntent()
        let first = await rowClient.copy(context, intent)
        XCTAssertEqual(first, .failure(.requestFailed))
        let second = await rowClient.copy(context, intent)
        guard case let .success(log) = second else {
            return XCTFail("Expected the idempotent replay to succeed.")
        }
        XCTAssertEqual(log.id, createdID)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[intent.idempotencyKey]?.id, log.id)
        let requests = DiaryRowActionsURLProtocol.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(
            try XCTUnwrap(bodyData(from: requests[0])),
            try XCTUnwrap(bodyData(from: requests[1])),
        )
        let body = try jsonObject(requests[1])
        XCTAssertEqual(body["idempotency_key"] as? String, "copy-key-1")
        let mismatch = await rowClient.copy(context, productIntent(amount: "999"))
        XCTAssertEqual(mismatch, .failure(.requestFailed))
        XCTAssertEqual(stored.count, 1, "Mismatched key reuse must not overwrite the committed log.")
        let distinct = await rowClient.copy(context, productIntent(key: "new-explicit-tap"))
        guard case let .success(other) = distinct else {
            return XCTFail("A distinct key must create a distinct log.")
        }
        XCTAssertNotEqual(other.id, log.id)
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(stored[intent.idempotencyKey]?.id, createdID)
        XCTAssertEqual(stored["new-explicit-tap"]?.id, other.id)
    }
}
