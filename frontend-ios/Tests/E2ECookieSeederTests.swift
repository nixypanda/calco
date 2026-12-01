#if CALCO_TEST
    @testable import CalCo
    import Foundation
    import XCTest

    private struct CookieBackedSessionService: SessionServicing, @unchecked Sendable {
        let baseURL: URL
        let storage: HTTPCookieStorage
        let cookieValue: String

        func updateBaseURL(_: URL) {}

        func restoreSession() async throws -> SessionRestoreOutcome {
            let cookies = storage.cookies(for: baseURL) ?? []
            let cookieHeader = HTTPCookie.requestHeaderFields(with: cookies)["Cookie"]
            guard cookieHeader == "calco_session=\(cookieValue)" else {
                return .unauthenticated(.signedOut)
            }
            return .authenticated(LoginSession(
                identity: AuthIdentity(id: "qa-user", username: "native-qa", role: .user),
                profile: AuthProfile(id: "qa-profile", displayName: "Native QA"),
            ))
        }

        func login(username _: String, password _: String) async throws -> LoginSession {
            throw CalCoAPIError.unauthorized(nil)
        }

        func logout(sessionCookies _: [HTTPCookie]) async throws {}
    }

    @MainActor
    final class E2ECookieSeederTests: XCTestCase {
        private let baseURL = URL(string: "http://127.0.0.1:3932")!

        func testFreshCookieIsInsertedForLoopbackHost() throws {
            let storage = makeStorage()

            let result = CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: "fresh-session-123",
                freshSession: false,
                storage: storage,
            )

            XCTAssertEqual(result, .seeded)
            let sessionCookie = try XCTUnwrap(sessionCookies(in: storage).first)
            XCTAssertEqual(sessionCookie.value, "fresh-session-123")
            XCTAssertEqual(sessionCookie.domain, "127.0.0.1")
            XCTAssertEqual(sessionCookie.path, "/")
            XCTAssertTrue(sessionCookie.isHTTPOnly)
        }

        func testFreshCookieReplacesStaleCookieForHost() throws {
            let storage = makeStorage()
            try storage.setCookie(cookie(name: "calco_session", value: "stale"))

            let result = CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: "fresh",
                freshSession: false,
                storage: storage,
            )

            XCTAssertEqual(result, .seeded)
            XCTAssertEqual(sessionCookies(in: storage).map(\.value), ["fresh"])
        }

        func testSeedingKeepsOtherCookieNamesAndHosts() throws {
            let storage = makeStorage()
            let otherName = try cookie(name: "preferences", value: "dark")
            let otherHost = try cookie(
                name: "calco_session",
                value: "other-host",
                domain: "localhost",
            )
            storage.setCookie(otherName)
            storage.setCookie(otherHost)

            let result = CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: "fresh",
                freshSession: false,
                storage: storage,
            )

            XCTAssertEqual(result, .seeded)
            let remaining = storage.cookies ?? []
            XCTAssertTrue(remaining.contains { $0.name == "preferences" && $0.value == "dark" })
            XCTAssertTrue(remaining.contains { $0.name == "calco_session" && $0.value == "other-host" })
            XCTAssertTrue(remaining.contains { $0.name == "calco_session" && $0.value == "fresh" })
        }

        func testSeederRejectsNonLoopbackBaseURLWithoutChangingCookies() throws {
            let storage = makeStorage()
            let existing = try cookie(name: "calco_session", value: "still-present")
            storage.setCookie(existing)

            let result = CalCoE2ECookieSeeder.prepare(
                baseURL: URL(string: "https://example.com"),
                cookieValue: "fresh",
                freshSession: false,
                storage: storage,
            )

            XCTAssertEqual(result, .rejected(.nonLoopbackBaseURL))
            XCTAssertTrue(storage.cookies?.contains(existing) == true)
        }

        func testSeederRejectsMissingAndInvalidInputs() {
            let storage = makeStorage()

            XCTAssertEqual(
                CalCoE2ECookieSeeder.prepare(
                    baseURL: nil,
                    cookieValue: "fresh",
                    freshSession: false,
                    storage: storage,
                ),
                .rejected(.missingBaseURL),
            )
            XCTAssertEqual(
                CalCoE2ECookieSeeder.prepare(
                    baseURL: baseURL,
                    cookieValue: nil,
                    freshSession: false,
                    storage: storage,
                ),
                .rejected(.missingCookie),
            )
            XCTAssertEqual(
                CalCoE2ECookieSeeder.prepare(
                    baseURL: baseURL,
                    cookieValue: "bad; cookie",
                    freshSession: false,
                    storage: storage,
                ),
                .rejected(.invalidCookie),
            )
            XCTAssertTrue(sessionCookies(in: storage).isEmpty)
        }

        func testFreshSessionModeClearsCookieWithoutSeeding() throws {
            let storage = makeStorage()
            try storage.setCookie(cookie(name: "calco_session", value: "stale"))
            let unrelated = try cookie(name: "preferences", value: "dark")
            storage.setCookie(unrelated)

            let result = CalCoE2ECookieSeeder.prepare(
                baseURL: baseURL,
                cookieValue: "ignored",
                freshSession: true,
                storage: storage,
            )

            XCTAssertEqual(result, .cleared)
            XCTAssertTrue(sessionCookies(in: storage).isEmpty)
            XCTAssertTrue(storage.cookies?.contains(unrelated) == true)
        }

        func testSeededCookieFlowsThroughNormalSessionRestore() async {
            let storage = makeStorage()
            let cookieValue = "restore-session"
            XCTAssertEqual(
                CalCoE2ECookieSeeder.prepare(
                    baseURL: baseURL,
                    cookieValue: cookieValue,
                    freshSession: false,
                    storage: storage,
                ),
                .seeded,
            )
            let session = SessionCoordinator(
                service: CookieBackedSessionService(
                    baseURL: baseURL,
                    storage: storage,
                    cookieValue: cookieValue,
                ),
                cookieBaseURL: baseURL,
                cookieClearer: HostCookieSessionClearer(storage: storage),
            )

            let phase = await session.start()

            XCTAssertEqual(
                phase,
                .signedIn(AuthUser(
                    id: "qa-user",
                    username: "native-qa",
                    role: .user,
                    displayName: "Native QA",
                )),
            )
            XCTAssertEqual(
                HTTPCookie.requestHeaderFields(with: storage.cookies(for: baseURL) ?? [])["Cookie"],
                "calco_session=\(cookieValue)",
                "The normal restore path did not receive a request-ready seeded cookie.",
            )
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
            try XCTUnwrap(HTTPCookie(properties: [
                .domain: domain,
                .path: "/",
                .name: name,
                .value: value,
            ]))
        }
    }
#endif
