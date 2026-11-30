import Foundation

/// The editable login target is a preference, not a successful-login credential.
/// Keep empty and unfinished entries too, so relaunch never replaces user input.
final class LoginServerStore: @unchecked Sendable {
    static let shared = LoginServerStore()
    private let defaults: UserDefaults
    private let key = "login.server"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> String? {
        defaults.string(forKey: key)
    }

    func save(_ server: String) {
        defaults.set(server, forKey: key)
    }
}
