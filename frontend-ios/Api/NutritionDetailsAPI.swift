import Foundation

public extension CalCoAPIClient {
    func fetchNutritionDetails(on date: LocalDiaryDate) async throws -> NutritionDetailsReport {
        let request = try makeRequest(
            method: .get,
            path: ["api", "nutrition", "details"],
            queryItems: [URLQueryItem(name: "date", value: date.formatted)],
        )
        return try await send(request, as: NutritionDetailsReport.self)
    }
}
