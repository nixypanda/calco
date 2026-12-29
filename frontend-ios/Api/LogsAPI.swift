import Foundation

public extension CalCoAPIClient {
    func listLogs(on date: LocalDiaryDate) async throws -> [FoodLog] {
        let request = try makeRequest(
            method: .get,
            path: ["api", "logs"],
            queryItems: [URLQueryItem(name: "log_date", value: date.formatted)],
        )
        let response = try await send(request, as: FoodLogListResponse.self)
        return response.items
    }

    func logSummaries(
        from: LocalDiaryDate,
        to toDate: LocalDiaryDate,
    ) async throws -> [DiaryDaySummary] {
        let request = try makeRequest(
            method: .get,
            path: ["api", "logs", "summary"],
            queryItems: [
                URLQueryItem(name: "from_date", value: from.formatted),
                URLQueryItem(name: "to_date", value: toDate.formatted),
            ],
        )
        let response = try await send(request, as: DiaryDaySummariesResponse.self)
        return response.days
    }

    func createLogRaw(_ body: Data) async throws -> (FoodLog, Int) {
        let request = try makeRequest(
            method: .post,
            path: ["api", "logs"],
            body: body,
        )
        return try await sendWithStatus(request, as: FoodLog.self)
    }

    func getLog(id: String) async throws -> FoodLog {
        try await send(makeRequest(method: .get, path: ["api", "logs", id]), as: FoodLog.self)
    }

    func updateLog(id: String, body: UpdateLogRequest) async throws -> FoodLog {
        let data = try encodeBody(body)
        let request = try makeRequest(
            method: .put,
            path: ["api", "logs", id],
            body: data,
        )
        return try await send(request, as: FoodLog.self)
    }

    func deleteLog(id: String) async throws {
        let request = try makeRequest(
            method: .delete,
            path: ["api", "logs", id],
        )
        // DELETE /api/logs/{id} responds 204 with no body. `send` would reject
        // an empty body, so use the no-content path (which also maps 401/429).
        try await sendVoidWithoutRedirects(request)
    }
}
