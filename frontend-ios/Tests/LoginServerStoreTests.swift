@testable import CalCo
import XCTest

final class LoginServerStoreTests: XCTestCase {
    func testInitialBaseURLUsesValidRememberedServerAndNeverBlocksOnInvalidDrafts() {
        XCTAssertNil(CalCoRuntimeConfiguration.initialBaseURL(
            environmentOverride: nil,
            configured: "",
            environment: .release,
        ))
        XCTAssertEqual(CalCoRuntimeConfiguration.initialBaseURL(
            rememberedServer: "https://my-server.example.org/",
            environmentOverride: nil,
            configured: "",
            environment: .release,
        )?.absoluteString, "https://my-server.example.org")
        XCTAssertNil(CalCoRuntimeConfiguration.normalizedServerURL(
            from: "http://my-server.example.org",
            environment: .release,
        ))

        let saved = "https://old.example.org"
        for entered in ["", "https://"] {
            XCTAssertNil(CalCoRuntimeConfiguration.initialBaseURL(
                savedServer: saved,
                rememberedServer: entered,
                environmentOverride: nil,
                configured: saved,
                environment: .test,
            ), "An unfinished remembered server must not fall back to the saved one")
        }
        XCTAssertEqual(CalCoRuntimeConfiguration.initialBaseURL(
            savedServer: saved,
            rememberedServer: " new.example.org/path/ ",
            environmentOverride: nil,
            configured: saved,
            environment: .test,
        )?.absoluteString, "https://new.example.org/path")
        XCTAssertEqual(CalCoRuntimeConfiguration.initialBaseURL(
            savedServer: saved,
            rememberedServer: "https://new.example.org",
            environmentOverride: "http://127.0.0.1:3002",
            configured: saved,
            environment: .test,
        )?.absoluteString, "http://127.0.0.1:3002")
    }

    func testPreferenceSurvivesStoreRecreationIncludingEmptyAndUnfinishedInput() throws {
        let suite = "LoginServerStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(LoginServerStore(defaults: defaults).load())
        for entered in ["  example.org/path/ ", "", "https://"] {
            LoginServerStore(defaults: defaults).save(entered)
            let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
            XCTAssertEqual(LoginServerStore(defaults: reopened).load(), entered)
        }
    }
}
