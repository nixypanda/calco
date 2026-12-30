#if CALCO_E2E
    import Foundation

    public enum CalCoE2ECookieSeeder {
        public enum Result: Equatable {
            case seeded
            case cleared
            case rejected(Reason)
        }

        public enum Reason: Equatable {
            case missingBaseURL
            case nonLoopbackBaseURL
            case missingCookie
            case invalidCookie
        }

        public static let cookieEnvironmentKey = "CALCO_E2E_SESSION_COOKIE"
        public static let freshSessionEnvironmentKey = "CALCO_E2E_FRESH_SESSION"
        public static let cookieName = "calco_session"

        static func prepareFromEnvironment() {
            let environment = ProcessInfo.processInfo.environment
            let cookie = environment[cookieEnvironmentKey]
            let isFresh = environment[freshSessionEnvironmentKey] == "1"
            guard cookie != nil || isFresh else { return }
            prepare(baseURL: LoginServer.current, cookieValue: cookie, freshSession: isFresh)
        }

        @discardableResult
        public static func prepare(
            baseURL: URL?,
            cookieValue: String?,
            freshSession: Bool,
            storage: HTTPCookieStorage = .shared,
        ) -> Result {
            guard let baseURL else {
                return .rejected(.missingBaseURL)
            }
            guard isLoopback(baseURL) else {
                return .rejected(.nonLoopbackBaseURL)
            }

            removeSessionCookies(for: baseURL, from: storage)
            if freshSession {
                return .cleared
            }
            guard let cookieValue else {
                return .rejected(.missingCookie)
            }
            guard isValidCookieValue(cookieValue),
                  let host = baseURL.host,
                  let cookie = HTTPCookie(properties: [
                      .domain: host,
                      .path: "/",
                      .name: cookieName,
                      .value: cookieValue,
                      HTTPCookiePropertyKey(rawValue: "HttpOnly"): "TRUE",
                  ])
            else {
                return .rejected(.invalidCookie)
            }

            storage.setCookie(cookie)
            return .seeded
        }

        private static func removeSessionCookies(
            for baseURL: URL,
            from storage: HTTPCookieStorage,
        ) {
            guard let host = baseURL.host else { return }
            for cookie in storage.cookies ?? []
                where cookie.name == cookieName
                && domainMatches(cookie.domain, host: host)
            {
                storage.deleteCookie(cookie)
            }
        }

        private static func domainMatches(_ domain: String, host: String) -> Bool {
            let domain = domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            return host.lowercased() == bare || (domain.hasPrefix(".") && host.lowercased().hasSuffix(domain))
        }

        private static func isLoopback(_ url: URL) -> Bool {
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host?.lowercased(),
                  host == "localhost" || host == "127.0.0.1" || host == "::1",
                  url.user == nil,
                  url.password == nil,
                  url.query == nil,
                  url.fragment == nil
            else {
                return false
            }
            return true
        }

        private static func isValidCookieValue(_ value: String) -> Bool {
            guard !value.isEmpty,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            else {
                return false
            }
            return value.utf8.allSatisfy { byte in
                switch byte {
                case 0x21, 0x23 ... 0x2B, 0x2D ... 0x3A, 0x3C ... 0x5B, 0x5D ... 0x7E:
                    true
                default:
                    false
                }
            }
        }
    }
#endif
