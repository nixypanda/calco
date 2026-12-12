import Foundation

public extension CalCoAPIClient {
    func listCustomFoods() async throws -> [ProductDetail] {
        let request = try makeRequest(
            method: .get,
            path: ["api", "foods", "custom"],
        )
        return try await send(request, as: CustomFoodListResponse.self).items
    }

    /// Creates a custom food. This route is deliberately not idempotent; callers
    /// must route an uncertain outcome through custom-food reconciliation.
    func createCustomFood(_ body: CustomFoodWriteRequest) async throws -> String {
        let data = try encodeBody(body)
        let request = try makeRequest(
            method: .post,
            path: ["api", "foods", "custom"],
            body: data,
        )
        return try await send(request, as: CustomFoodIDResponse.self).id
    }

    func updateCustomFood(id: String, body: CustomFoodWriteRequest) async throws -> String {
        let data = try encodeBody(body)
        let request = try makeRequest(
            method: .put,
            path: ["api", "foods", "custom", id],
            body: data,
        )
        return try await send(request, as: CustomFoodIDResponse.self).id
    }

    func deleteCustomFood(id: String) async throws {
        let request = try makeRequest(
            method: .delete,
            path: ["api", "foods", "custom", id],
        )
        try await sendVoidWithoutRedirects(request)
    }

    func listNutrientDefinitions() async throws -> [NutrientDefinition] {
        let request = try makeRequest(
            method: .get,
            path: ["api", "nutrients"],
        )
        return try await send(request, as: NutrientDefinitionListResponse.self).items
    }
}
