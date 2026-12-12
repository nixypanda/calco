import Foundation
import Security

/// Keychain-backed persistence for the last successful login target. The whole
/// credential bundle is one generic-password item so server, username and
/// password can never be partially updated. It is replaced on each successful
/// sign-in and is intentionally not cleared by sign-out.
public final class KeychainLoginCredentialsStore: LoginCredentialsStoring, @unchecked Sendable {
    public static let shared = KeychainLoginCredentialsStore()

    private let service: String
    private let account: String
    private let lock = NSLock()

    public init(
        service: String = Bundle.main.bundleIdentifier ?? "dev.calco.CalCo",
        account: String = "login-credentials",
    ) {
        self.service = service
        self.account = account
    }

    public func load() -> LoginCredentials? {
        lock.lock()
        defer { lock.unlock() }

        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else {
            return nil
        }
        return try? JSONDecoder().decode(LoginCredentials.self, from: data)
    }

    public func save(_ credentials: LoginCredentials) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }

        lock.lock()
        defer { lock.unlock() }

        let query = baseQuery
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary,
        )
        guard updateStatus == errSecItemNotFound else { return }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
