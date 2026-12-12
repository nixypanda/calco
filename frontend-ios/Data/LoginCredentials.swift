import Foundation

public struct LoginCredentials: Codable, Equatable, Sendable {
    public var server: String
    public var username: String
    public var password: String

    public init(server: String, username: String, password: String) {
        self.server = server
        self.username = username
        self.password = password
    }
}

public protocol LoginCredentialsStoring: Sendable {
    func load() -> LoginCredentials?
    func save(_ credentials: LoginCredentials)
}
