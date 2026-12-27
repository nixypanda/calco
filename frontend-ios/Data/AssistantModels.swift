import Foundation

public struct AssistantStatus: Decodable, Equatable, Sendable {
    public let enabled: Bool
    public let supportsImages: Bool

    public init(enabled: Bool, supportsImages: Bool) {
        self.enabled = enabled
        self.supportsImages = supportsImages
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case supportsImages = "supports_images"
    }
}

public struct AssistantPhoto: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let jpegData: Data
    public let thumbnail: Data

    public init(id: UUID = UUID(), jpegData: Data, thumbnail: Data) {
        self.id = id
        self.jpegData = jpegData
        self.thumbnail = thumbnail
    }

    public var byteCount: Int {
        jpegData.count
    }
}

public enum AssistantPhotoLimits {
    public static let maxPerMessage = 4
    /// Every photo goes back to the server with each message, so the chat has its own limit.
    public static let maxPerChat = 8
    public static let maxBytesPerPhoto = 4 * 1024 * 1024
}

public enum AssistantPhotoError: Error, Equatable, Sendable {
    case tooMany
    case unreadable
    case tooLarge

    public var message: String {
        switch self {
        case .tooMany:
            String(localized: "assistant.photos.error.tooMany")
        case .unreadable:
            String(localized: "assistant.photos.error.unreadable")
        case .tooLarge:
            String(localized: "assistant.photos.error.tooLarge")
        }
    }
}

public enum AssistantPhotoProcessingOutcome: Equatable, Sendable {
    case success([AssistantPhoto])
    case partial([AssistantPhoto])
    case failure(AssistantPhotoError)
}

public enum AssistantConversationRole: String, Codable, Equatable, Sendable {
    case user
    case assistant
}

enum AssistantConversationError: Error, Equatable, Sendable {
    case empty
    case tooManyTurns
    case emptyMessage
    case messageTooLong

    var message: String {
        switch self {
        case .empty, .emptyMessage:
            String(localized: "assistant.error.conversationEmpty")
        case .tooManyTurns:
            String(localized: "assistant.error.conversationFull")
        case .messageTooLong:
            String(localized: "assistant.error.conversationTooLong")
        }
    }
}

public struct AssistantConversationTurn: Encodable, Equatable, Sendable {
    public static let maximumMessageCharacters = 4000

    public let role: AssistantConversationRole
    public let text: String
    /// How many of the chat's photos came with this message.
    public let photos: Int
    public let barcode: String?

    public init(
        role: AssistantConversationRole, text: String, photos: Int = 0, barcode: String? = nil,
    ) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || photos > 0 || barcode != nil else {
            throw AssistantConversationError.emptyMessage
        }
        guard trimmed.count <= Self.maximumMessageCharacters else {
            throw AssistantConversationError.messageTooLong
        }
        self.role = role
        self.text = trimmed
        self.photos = photos
        self.barcode = barcode
    }
}

public struct AssistantConversation: Equatable, Sendable {
    public static let maximumTurns = 20

    public let turns: [AssistantConversationTurn]

    public init(turns: [AssistantConversationTurn]) throws {
        guard !turns.isEmpty else { throw AssistantConversationError.empty }
        guard turns.count <= Self.maximumTurns else {
            throw AssistantConversationError.tooManyTurns
        }
        self.turns = turns
    }
}

public struct AssistantDraftNutrient: Codable, Equatable, Sendable {
    public let code: String
    public let amountPer100g: String

    public init(code: String, amountPer100g: String) {
        self.code = code
        self.amountPer100g = amountPer100g
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case amountPer100g = "amount_per_100g"
    }
}

public struct AssistantDraftServing: Codable, Equatable, Sendable {
    public let unit: String
    public let gramsPerUnit: String

    public init(unit: String, gramsPerUnit: String) {
        self.unit = unit
        self.gramsPerUnit = gramsPerUnit
    }

    private enum CodingKeys: String, CodingKey {
        case unit
        case gramsPerUnit = "grams_per_unit"
    }
}

/// The draft exactly as the server serialised it. Decimal values are strings,
/// matching the web contract and avoiding binary floating-point rounding.
public struct AssistantFoodDraftPayload: Codable, Equatable, Sendable {
    public var name: String
    public var brand: String?
    public var categories: [String]
    public var defaultQuantity: String?
    public var defaultUnit: String?
    public var barcode: String?
    public var nutrients: [AssistantDraftNutrient]
    public var servings: [AssistantDraftServing]

    private enum CodingKeys: String, CodingKey {
        case name
        case brand
        case categories
        case defaultQuantity = "default_quantity"
        case defaultUnit = "default_unit"
        case barcode
        case nutrients
        case servings
    }
}

public enum AssistantServiceError: Error, Equatable, Sendable {
    case disabled
    case rateLimited(retryAfterSeconds: Int?)
    case invalidInput(String)
    case photosRejected(String)
    case providerUnavailable
    case sessionExpired
    case networkUnavailable
    case timedOut
    case incomplete
    case server(String)
    case invalidResponse
    case cancelled

    public var message: String {
        switch self {
        case .disabled:
            return String(localized: "chat.disabled.message")
        case let .rateLimited(seconds):
            if let seconds {
                return String(
                    format: String(localized: "assistant.error.rateLimited"),
                    seconds,
                )
            }
            return String(localized: "assistant.error.rateLimitedShort")
        case .invalidInput:
            return String(localized: "assistant.error.invalid")
        case .photosRejected:
            return String(localized: "assistant.error.photos")
        case .providerUnavailable:
            return String(localized: "assistant.error.provider")
        case .sessionExpired:
            return String(localized: "foodDetail.error.sessionExpired")
        case .networkUnavailable:
            return String(localized: "assistant.error.network")
        case .timedOut:
            return String(localized: "assistant.error.timeout")
        case .incomplete:
            return String(localized: "chat.error.incomplete")
        case .server:
            return String(localized: "assistant.error.server")
        case .invalidResponse:
            return String(localized: "assistant.error.generic")
        case .cancelled:
            return ""
        }
    }
}
