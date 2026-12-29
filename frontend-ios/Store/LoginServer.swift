import Foundation

/// The server the app talks to: a test override, else what the user last typed or signed in to.
enum LoginServer {
    static var current: URL? {
        CalCoRuntimeConfiguration.initialBaseURL(
            savedServer: KeychainLoginCredentialsStore.shared.load()?.server,
            rememberedServer: LoginServerStore.shared.load(),
        )
    }

    /// What the server field starts with. An unfinished address stays as the user left it.
    static var draft: String {
        CalCoRuntimeConfiguration.environmentServerOverride
            ?? LoginServerStore.shared.load()
            ?? current?.absoluteString
            ?? ""
    }

    static func areSame(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = CalCoRuntimeConfiguration.normalizedServerURL(from: lhs) else { return false }
        return left == CalCoRuntimeConfiguration.normalizedServerURL(from: rhs)
    }
}
