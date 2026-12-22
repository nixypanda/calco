@testable import CalCo
import Foundation
import Testing

final class LoginServerStoreTests {
    @Test func initialBaseURLUsesValidRememberedServerAndNeverBlocksOnInvalidDrafts() {
        #expect(CalCoRuntimeConfiguration.initialBaseURL(
            environmentOverride: nil,
            configured: "",
            environment: .release,
        ) == nil)
        #expect(CalCoRuntimeConfiguration.initialBaseURL(
            rememberedServer: "https://my-server.example.org/",
            environmentOverride: nil,
            configured: "",
            environment: .release,
        )?.absoluteString == "https://my-server.example.org")
        #expect(CalCoRuntimeConfiguration.normalizedServerURL(
            from: "http://my-server.example.org",
            environment: .release,
        ) == nil)

        let saved = "https://old.example.org"
        for entered in ["", "https://"] {
            #expect(CalCoRuntimeConfiguration.initialBaseURL(
                savedServer: saved,
                rememberedServer: entered,
                environmentOverride: nil,
                configured: saved,
                environment: .test,
            ) == nil, "An unfinished remembered server must not fall back to the saved one")
        }
        #expect(CalCoRuntimeConfiguration.initialBaseURL(
            savedServer: saved,
            rememberedServer: " new.example.org/path/ ",
            environmentOverride: nil,
            configured: saved,
            environment: .test,
        )?.absoluteString == "https://new.example.org/path")
        #expect(CalCoRuntimeConfiguration.initialBaseURL(
            savedServer: saved,
            rememberedServer: "https://new.example.org",
            environmentOverride: "http://127.0.0.1:3002",
            configured: saved,
            environment: .test,
        )?.absoluteString == "http://127.0.0.1:3002")
    }

    @Test func startupConfigurationErrorOnlyForMalformedOverride() {
        for override in [nil, "", "   "] as [String?] {
            #expect(
                CalCoRuntimeConfiguration.startupConfigurationError(environmentOverride: override) == nil,
                "override \(override ?? "nil") must not be an error",
            )
        }
        for override in ["http://localhost:3001", "https://my-server.example.org"] {
            #expect(
                CalCoRuntimeConfiguration.startupConfigurationError(environmentOverride: override) == nil,
                "valid override \(override) must not be an error",
            )
        }
        for override in ["ftp://x", "https://", "http://example.com"] {
            #expect(
                CalCoRuntimeConfiguration.startupConfigurationError(environmentOverride: override) != nil,
                "malformed override \(override) must be an error",
            )
        }
    }

    @Test func preferenceSurvivesStoreRecreationIncludingEmptyAndUnfinishedInput() throws {
        let suite = "LoginServerStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(LoginServerStore(defaults: defaults).load() == nil)
        for entered in ["  example.org/path/ ", "", "https://"] {
            LoginServerStore(defaults: defaults).save(entered)
            let reopened = try #require(UserDefaults(suiteName: suite))
            #expect(LoginServerStore(defaults: reopened).load() == entered)
        }
    }
}
