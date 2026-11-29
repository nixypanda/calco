// Bridges GET /api/foods/barcode/{barcode} to the manual barcode feature and
// keeps not-found, upstream, validation, and session failures distinct.

import Foundation

public struct CalCoBarcodeServiceAdapter: BarcodeServicing {
    public let client: CalCoAPIClient

    public init(client: CalCoAPIClient) {
        self.client = client
    }

    public func lookupBarcode(_ barcode: String) async throws -> BarcodeLookup {
        guard case let .success(value) = BarcodeValidation.validated(barcode) else {
            if case let .failure(error) = BarcodeValidation.validated(barcode) {
                throw BarcodeServiceError.invalidBarcode(error)
            }
            throw BarcodeServiceError.invalidBarcode(.empty)
        }

        do {
            // Reuse the same endpoint call and DTOs as Search's barcode mode.
            return try await client.lookupBarcode(value)
        } catch let error as CalCoAPIError {
            throw Self.map(error, barcode: value)
        } catch {
            throw BarcodeServiceError.server(error.localizedDescription)
        }
    }

    private static func map(
        _ error: CalCoAPIError,
        barcode: String,
    ) -> BarcodeServiceError {
        switch error {
        case .cancelled:
            .cancelled
        case .unauthorized:
            .unauthorized
        case .timeout:
            .timedOut
        case .network:
            .networkUnavailable
        case let .rateLimited(seconds):
            .rateLimited(retryAfterSeconds: seconds)
        case let .badStatus(statusCode, payload):
            switch statusCode {
            case 404:
                .notFound(barcode: barcode)
            case 400:
                .server(payload.message)
            case 502:
                .upstreamInvalidResponse
            case 503:
                .upstreamUnavailable
            default:
                .server(payload.message)
            }
        case .invalidURL, .invalidResponse, .decoding, .encoding:
            .invalidResponse
        }
    }
}
