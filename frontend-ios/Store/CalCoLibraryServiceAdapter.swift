import Foundation

struct CalCoLibraryServiceAdapter: LibraryServicing {
    let client: CalCoAPIClient

    func listCustomFoods() async throws -> [CustomFood] {
        do {
            return try await client.listCustomFoods().map(CustomFood.init(product:))
        } catch {
            throw Self.mapRead(error)
        }
    }

    func customFood(id: String) async throws -> CustomFood {
        do {
            return try await CustomFood(product: client.getFoodDetail(id: id))
        } catch {
            throw Self.mapRead(error)
        }
    }

    func nutrientDefinitions() async throws -> [NutrientDefinition] {
        do {
            return try await client.listNutrientDefinitions()
        } catch {
            throw Self.mapRead(error)
        }
    }

    func units() async throws -> [ProductUnit] {
        do {
            return try await client.listUnits()
        } catch {
            throw Self.mapRead(error)
        }
    }

    func createCustomFood(_ request: CustomFoodWriteRequest) async throws -> String {
        do {
            return try await client.createCustomFood(request)
        } catch {
            throw Self.map(error)
        }
    }

    func updateCustomFood(
        id: String,
        request: CustomFoodWriteRequest,
    ) async throws -> String {
        do {
            return try await client.updateCustomFood(id: id, body: request)
        } catch {
            throw Self.map(error)
        }
    }

    func deleteCustomFood(id: String) async throws {
        do {
            try await client.deleteCustomFood(id: id)
        } catch {
            throw Self.map(error)
        }
    }

    /// Reads have no side effects, so a lost response is never "may have completed".
    static func mapRead(_ error: Error) -> CustomFoodServiceError {
        switch error as? CalCoAPIError {
        case .network, .timeout:
            return .unreachable
        case .invalidResponse, .decoding:
            return .failed(String(localized: "library.error.server"))
        case .cancelled:
            return .failed(String(localized: "library.error.request"))
        default:
            if case let .uncertain(message) = map(error) {
                return .failed(message)
            }
            return map(error)
        }
    }

    static func map(_ error: Error) -> CustomFoodServiceError {
        if let serviceError = error as? CustomFoodServiceError {
            return serviceError
        }
        guard let apiError = error as? CalCoAPIError else {
            return .uncertain(error.localizedDescription)
        }
        switch apiError {
        case .unauthorized:
            return .unauthorized
        case let .rateLimited(retryAfter):
            return .rateLimited(retryAfterSeconds: retryAfter)
        case let .badStatus(statusCode, payload):
            let message = nonEmpty(payload.message)
                ?? String(localized: "library.error.server")
            switch statusCode {
            case 404:
                return .notFound(message)
            case 409:
                return .conflict(message)
            case 408, 300 ..< 400, 500...:
                return .uncertain(message)
            case 400 ..< 500:
                return .failed(message)
            default:
                return .uncertain(message)
            }
        case .timeout, .network, .cancelled, .invalidResponse, .decoding:
            return .uncertain(
                String(localized: "library.error.uncertain"),
            )
        case .invalidURL, .encoding:
            return .failed(String(localized: "library.error.request"))
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
