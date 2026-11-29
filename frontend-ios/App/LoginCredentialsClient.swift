import ComposableArchitecture
import Foundation

/// TCA boundary for the persistent login target. Reducers never touch the
/// keychain directly.
public struct LoginCredentialsClient: Sendable {
    public var load: @Sendable () -> LoginCredentials?
    public var save: @Sendable (LoginCredentials) -> Void
    public var defaultServer: @Sendable () -> String
    /// An explicit process/test override that must outrank a previously saved
    /// server without overwriting the stored login target.
    public var serverOverride: @Sendable () -> String?

    public init(
        load: @escaping @Sendable () -> LoginCredentials?,
        save: @escaping @Sendable (LoginCredentials) -> Void,
        defaultServer: @escaping @Sendable () -> String,
        serverOverride: @escaping @Sendable () -> String? = { nil },
    ) {
        self.load = load
        self.save = save
        self.defaultServer = defaultServer
        self.serverOverride = serverOverride
    }
}

private enum LoginCredentialsClientDependencyKey: DependencyKey {
    static let liveValue = LoginCredentialsClient(
        load: {
            KeychainLoginCredentialsStore.shared.load()
        },
        save: { credentials in
            KeychainLoginCredentialsStore.shared.save(credentials)
        },
        defaultServer: {
            CalCoRuntimeConfiguration.baseURL?.absoluteString ?? ""
        },
        serverOverride: {
            CalCoRuntimeConfiguration.environmentServerOverride
        },
    )

    static let testValue = LoginCredentialsClient(
        load: { nil },
        save: { _ in },
        defaultServer: { "" },
    )
}

public extension DependencyValues {
    var loginCredentials: LoginCredentialsClient {
        get { self[LoginCredentialsClientDependencyKey.self] }
        set { self[LoginCredentialsClientDependencyKey.self] = newValue }
    }
}
