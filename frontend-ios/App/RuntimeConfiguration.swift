import Foundation

enum CalCoRuntimeConfiguration {
    static let baseURLEnvironmentKey = "CALCO_API_BASE_URL"

    enum Environment {
        case debug
        case test
        case release

        static var current: Environment {
            #if DEBUG
                .debug
            #else
                .release
            #endif
        }
    }

    static var currentEnvironment: Environment {
        Environment.current
    }

    static var environmentServerOverride: String? {
        guard let override = ProcessInfo.processInfo.environment[baseURLEnvironmentKey],
              !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return override
    }

    static var startupConfigurationError: String? {
        startupConfigurationError(environmentOverride: environmentServerOverride)
    }

    /// Pure form of the startup check: a malformed `CALCO_API_BASE_URL`
    /// override is a configuration error; no override (or a blank one) is not.
    static func startupConfigurationError(environmentOverride: String?) -> String? {
        guard let override = environmentOverride,
              !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        return validatedBaseURL(override) == nil
            ? "The CALCO_API_BASE_URL override is not a valid server URL."
            : nil
    }

    static func initialBaseURL(
        savedServer: String? = nil,
        rememberedServer: String? = nil,
        environmentOverride: String? = ProcessInfo.processInfo.environment[baseURLEnvironmentKey],
        configured: String? = Bundle.main.object(forInfoDictionaryKey: "CALCOAPIBaseURL") as? String,
        environment: Environment = currentEnvironment,
    ) -> URL? {
        if let override = environmentOverride, !override.isEmpty {
            return validatedBaseURL(override, environment: environment)
        }
        if let rememberedServer {
            return normalizedServerURL(from: rememberedServer, environment: environment)
        }
        if let savedServer,
           let saved = normalizedServerURL(from: savedServer, environment: environment)
        {
            return saved
        }
        guard let configured, !configured.isEmpty else { return nil }
        return validatedBaseURL(configured, environment: environment)
    }

    static func normalizedServerURL(
        from input: String,
        environment: Environment = currentEnvironment,
    ) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowercased = trimmed.lowercased()
        let candidate: String
        if trimmed.contains("://") {
            guard lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://") else {
                return nil
            }
            candidate = trimmed
        } else {
            candidate = "\(inferredScheme(for: trimmed))://\(trimmed)"
        }
        guard let url = validatedBaseURL(candidate, environment: environment) else {
            return nil
        }
        return withoutTrailingPathSlash(url)
    }

    private static func withoutTrailingPathSlash(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        while components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
        }
        return components.url ?? url
    }

    private static func inferredScheme(for input: String) -> String {
        let hostPort = input.split(separator: "/", maxSplits: 1).first.map(String.init) ?? input
        let host: String = if hostPort.hasPrefix("[") {
            String(hostPort.dropFirst().prefix { $0 != "]" })
        } else {
            hostPort.split(separator: ":").first.map(String.init) ?? hostPort
        }
        switch host.lowercased() {
        case "localhost", "127.0.0.1", "::1":
            return "http"
        default:
            return "https"
        }
    }

    static func validatedBaseURL(
        _ candidate: String?,
        environment: Environment = currentEnvironment,
    ) -> URL? {
        guard let candidate else { return nil }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return validatedBaseURL(url, environment: environment)
    }

    static func validatedBaseURL(
        _ candidate: URL?,
        environment: Environment = currentEnvironment,
    ) -> URL? {
        guard let url = candidate, let scheme = url.scheme?.lowercased(), !scheme.isEmpty, let host = url.host,
              !host.isEmpty, url.user == nil, url.password == nil, url.query == nil else { return nil }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let queryItems = components.queryItems, !queryItems.isEmpty
        {
            return nil
        }
        guard url.fragment == nil else { return nil }

        let pathSegments = url.path.split(separator: "/")
        guard !pathSegments.contains("..") else { return nil }

        switch environment {
        case .release:
            guard scheme == "https", !isPlaceholder(url) else { return nil }
            return url
        case .debug, .test:
            if scheme == "http" {
                let lowerHost = host.lowercased()
                guard lowerHost == "localhost"
                    || lowerHost == "127.0.0.1"
                    || lowerHost == "::1"
                else {
                    return nil
                }
            } else if scheme != "https" {
                return nil
            }
            return url
        }
    }

    static func isPlaceholder(_ url: URL) -> Bool {
        url.host?.lowercased() == "calco.example.com"
    }
}
