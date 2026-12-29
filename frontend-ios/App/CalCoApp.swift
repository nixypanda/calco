import SwiftUI

@main
struct CalCoApp: App {
    #if CALCO_E2E
        init() {
            // XCUITest waits for the app to go idle after every event, so
            // each animation is paid for in full.
            if ProcessInfo.processInfo.environment["CALCO_E2E_DISABLE_ANIMATIONS"] == "1" {
                UIView.setAnimationsEnabled(false)
            }
            CalCoE2ECookieSeeder.prepareFromEnvironment()
        }
    #endif

    var body: some Scene {
        WindowGroup {
            if isHostedUnitTest {
                // Starting the app here would make network calls while the tests run.
                Color.clear
            } else if let message = CalCoRuntimeConfiguration.startupConfigurationError {
                VStack(spacing: Spacing.m) {
                    RingoView(pose: .unreachable, size: 120)
                    Text(String(localized: "app.config.error.title"))
                        .font(.headline)
                    Text(message)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .accessibilityIdentifier("app.configuration.error")
            } else {
                AppRoot()
            }
        }
    }

    private var isHostedUnitTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}
