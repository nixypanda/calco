// Authentication wire models.

import Foundation

public enum IdentityRole: String, Codable, Sendable {
    case admin
    case user
    case other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = IdentityRole(rawValue: raw) ?? .other
    }
}

public struct AuthIdentity: Codable, Equatable, Sendable {
    public let id: String
    public let username: String
    public let role: IdentityRole
}

public struct AuthProfile: Codable, Equatable, Sendable {
    public let id: String
    public let displayName: String

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
    }
}

public struct LoginSession: Codable, Equatable, Sendable {
    public let identity: AuthIdentity
    public let profile: AuthProfile?

    public var isAdmin: Bool {
        identity.role == .admin
    }

    public var isRegularUser: Bool {
        identity.role == .user
    }

    public var displayName: String {
        profile?.displayName ?? identity.username
    }
}

public struct LoginRequest: Encodable, Equatable, Sendable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}
