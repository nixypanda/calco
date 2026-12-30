#if CALCO_TEST
    @testable import CalCo
    import Foundation
    import Testing

    @MainActor
    final class E2ECookieSeederTests {
        private let baseURL = URL(string: "http://127.0.0.1:3932")!

        @Test func seedingWritesFreshScopedCookieAndPreservesUnrelatedCookies() throws {
            let storage = makeStorage()
            try storage.setCookie(cookie(name: "calco_session", value: "stale"))
            try storage.setCookie(cookie(name: "preferences", value: "dark"))
            try storage.setCookie(cookie(name: "calco_session", value: "other-host", domain: "localhost"))

            let result = CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: "fresh",
                freshSession: false,
                storage: storage,
            )

            #expect(result == .seeded)
            let sessionCookie = try #require(sessionCookies(in: storage).first)
            #expect(sessionCookies(in: storage).map(\.value) == ["fresh"])
            #expect(sessionCookie.domain == "127.0.0.1")
            #expect(sessionCookie.path == "/")
            #expect(sessionCookie.isHTTPOnly)
            #expect(HTTPCookie.requestHeaderFields(with: storage.cookies(for: baseURL) ?? [])["Cookie"]?
                .contains("calco_session=fresh") == true)
            let remaining = storage.cookies ?? []
            #expect(remaining.contains { $0.name == "preferences" && $0.value == "dark" })
            #expect(remaining.contains { $0.name == "calco_session" && $0.value == "other-host" })

            let refreshed = CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: "ignored",
                freshSession: true,
                storage: storage,
            )
            #expect(refreshed == .cleared)
            #expect(sessionCookies(in: storage).isEmpty)
            #expect((storage.cookies ?? []).contains { $0.name == "preferences" && $0.value == "dark" })
        }

        @Test func prepareRejectsInvalidInputsWithoutChangingCookies() throws {
            let storage = makeStorage()
            try storage.setCookie(cookie(name: "calco_session", value: "still-present"))

            #expect(CalCoE2ECookieSeeder.prepare(
                baseURL: URL(string: "https://example.com"),
                cookieValue: "fresh",
                freshSession: false,
                storage: storage,
            ) == .rejected(.nonLoopbackBaseURL))
            #expect(CalCoE2ECookieSeeder.prepare(
                baseURL: nil,
                cookieValue: "fresh",
                freshSession: false,
                storage: storage,
            ) == .rejected(.missingBaseURL))
            #expect(CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: nil,
                freshSession: false,
                storage: storage,
            ) == .rejected(.missingCookie))
            #expect(CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: "bad; cookie",
                freshSession: false,
                storage: storage,
            ) == .rejected(.invalidCookie))
            #expect((storage.cookies ?? []).contains { $0.value == "still-present" })
        }

        private func makeStorage() -> HTTPCookieStorage {
            URLSessionConfiguration.ephemeral.httpCookieStorage!
        }

        private func sessionCookies(in storage: HTTPCookieStorage) -> [HTTPCookie] {
            (storage.cookies ?? []).filter {
                $0.name == CalCoE2ECookieSeeder.cookieName && $0.domain == "127.0.0.1"
            }
        }

        private func cookie(
            name: String,
            value: String,
            domain: String = "127.0.0.1",
        ) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [
                .domain: domain,
                .path: "/",
                .name: name,
                .value: value,
            ]))
        }
    }
#endif
