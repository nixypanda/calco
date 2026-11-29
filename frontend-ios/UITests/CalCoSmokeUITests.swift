import XCTest

#if os(iOS) && targetEnvironment(simulator)
    import UIKit
    import UniformTypeIdentifiers
#endif

private enum SmokePasteAttempt {
    case commandV
    case editMenu
}

// CalCo E2E harness for the shared CalCo-E2E scheme. It launches only the
// isolated Test app (dev.calco.CalCo.Test) against http://127.0.0.1:3002.
// Credentials come only from the private per-run xctestrun environment and are
// never written to source, logs, assertions, or attachments. Passwords are
// entered only through the simulator shared pasteboard and genuine native UI
// paste actions (Cmd+V or the text field's Edit > Paste menu); if no secure
// paste path can be verified the test FAILS, never falling back to typeText.

enum CalCoE2E {
    static let appBundleIdentifier = "dev.calco.CalCo.Test"
    static let defaultBaseURL = "http://127.0.0.1:3002"
    static let baseURLEnvironmentKey = "CALCO_E2E_BASE_URL"
    static let appBaseURLEnvironmentKey = "CALCO_API_BASE_URL"
    static let credentialsEnvironmentKey = "CALCO_E2E_CREDENTIALS_JSON"

    struct ConfigurationError: Error, CustomStringConvertible {
        let description: String
    }

    static let supportsSecurePasswordEntry: Bool = {
        #if os(iOS) && targetEnvironment(simulator)
            return true
        #else
            return false
        #endif
    }()

    struct Credentials {
        let username: String
        let password: String
    }

    struct StateError: Error, CustomStringConvertible {
        let description: String
    }

    static func credentials(
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) -> Credentials? {
        guard let json = environment[credentialsEnvironmentKey],
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let username = object["username"] as? String,
              let password = object["password"] as? String,
              !username.isEmpty,
              !password.isEmpty
        else {
            return nil
        }
        return Credentials(username: username, password: password)
    }

    static func makeApp(
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) throws -> XCUIApplication {
        let baseURL = try resolvedBaseURL(environment: environment)
        let app = XCUIApplication(bundleIdentifier: appBundleIdentifier)
        app.launchEnvironment[appBaseURLEnvironmentKey] = baseURL.absoluteString
        return app
    }

    /// The default isolated Test app backend is loopback port 3002. A runner may
    /// inject another isolated backend, but only on an explicit loopback host:
    /// credential-bearing tests must never be pointed at a LAN or Internet URL.
    static func resolvedBaseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
    ) throws -> URL {
        guard let override = environment[baseURLEnvironmentKey] else {
            return URL(string: defaultBaseURL)!
        }
        let trimmed = override.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace),
              let url = validatedBaseURL(trimmed)
        else {
            throw ConfigurationError(
                description: "\(baseURLEnvironmentKey) must be an explicit loopback "
                    + "http(s) base URL without user info, a query, or a fragment. "
                    + "Allowed hosts: localhost, 127.0.0.1, ::1.",
            )
        }
        return url
    }

    /// Validates before any app launch or credential use. This intentionally
    /// rejects remote and LAN hosts even when they use HTTPS.
    static func validatedBaseURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              isLoopbackHost(host),
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil
        else {
            return nil
        }
        return url
    }

    private static func isLoopbackHost(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    static func waitUntil(
        timeout: TimeInterval,
        condition: @escaping () -> Bool,
    ) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: NSObject())
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    static func isLoginFormVisible(in app: XCUIApplication) -> Bool {
        app.textFields["auth.login.server"].exists
            && app.textFields["auth.login.username"].exists
            && app.secureTextFields["auth.login.password"].exists
            && app.buttons["auth.login.submit"].exists
    }

    static func waitForLogin(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { isLoginFormVisible(in: app) }
    }

    static func isLoadedDiary(in app: XCUIApplication) -> Bool {
        // Strict stable-child readiness restored for final acceptance after
        // the Diary source fix; do not fall back to the container identifier.
        app.descendants(matching: .any)["diary.summary.calories"].exists
    }

    static func waitForLoadedDiary(in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { isLoadedDiary(in: app) }
    }

    static func requireFreshLogin(in app: XCUIApplication, timeout: TimeInterval = 20) throws {
        dismissSavePasswordPrompt(in: app)
        if waitForLogin(in: app, timeout: timeout) {
            return
        }

        let signOut = app.buttons["auth.signOut"]
        if signOut.waitForExistence(timeout: 10) {
            signOut.tap()
            guard waitForLogin(in: app, timeout: timeout) else {
                throw StateError(description: "Sign Out did not return to the login form.")
            }
            return
        }

        let observed = [
            "auth.session.restoreFailed",
            "app.configuration.error",
            "diary.sessionExpired",
            "diary.error",
        ].filter { app.descendants(matching: .any)[$0].exists }
        throw StateError(
            description: "No login form or signed-in shell after launch. Observed: "
                + (observed.isEmpty ? "neither state" : observed.joined(separator: ", ")),
        )
    }

    static func dismissSavePasswordPrompt(in app: XCUIApplication) {
        let notNow = app.buttons["Not Now"]
        if notNow.exists, notNow.isHittable {
            notNow.tap()
        }
    }

    static func dismissSavePasswordPromptWhenPresent(
        in app: XCUIApplication,
        timeout: TimeInterval = 5,
    ) {
        let notNow = app.buttons["Not Now"]
        if notNow.waitForExistence(timeout: timeout), notNow.isHittable {
            notNow.tap()
        }
    }

    static func signIn(_ credentials: Credentials, in app: XCUIApplication) throws {
        let username = app.textFields["auth.login.username"]
        let password = app.secureTextFields["auth.login.password"]
        let submit = app.buttons["auth.login.submit"]

        guard username.waitForExistence(timeout: 20),
              password.waitForExistence(timeout: 20),
              submit.waitForExistence(timeout: 20)
        else {
            throw StateError(description: "The login form disappeared before credential entry.")
        }

        username.tap()
        // A saved login may prefill the username; always start from an empty
        // field so the typed fixture account is what gets submitted.
        username.typeKey("a", modifierFlags: .command)
        username.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        username.typeText(credentials.username)
        try pastePassword(credentials.password, into: password, in: app)
        submit.tap()
    }

    /// iOS can ask whether the app may paste from another process. Only a
    /// container whose own text/title is explicitly about pasting qualifies,
    /// and only its exact affirmative "Allow Paste"/"Allow" button is tapped.
    /// A generic permission ("OK", tracking, notifications, "Don't Allow") is
    /// never selected: no substring matching and no first-arbitrary-button.
    /// The result reports whether a paste prompt was actually approved.
    @discardableResult
    private static func approvePastePromptIfPresent(in app: XCUIApplication) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let containers: [XCUIElement] = [
            app.alerts.firstMatch,
            app.sheets.firstMatch,
            springboard.alerts.firstMatch,
            springboard.sheets.firstMatch,
        ]
        for container in containers {
            guard container.waitForExistence(timeout: 2) else { continue }
            let pasteContext = container.label.localizedCaseInsensitiveContains("paste")
                || container.staticTexts.allElementsBoundByIndex.contains {
                    $0.label.localizedCaseInsensitiveContains("paste")
                }
            guard pasteContext else { continue }
            for title in ["Allow Paste", "Allow"] {
                let affirmative = container.buttons.matching(
                    NSPredicate(format: "label ==[c] %@", title),
                ).firstMatch
                if affirmative.exists, affirmative.isHittable {
                    affirmative.tap()
                    return true
                }
            }
        }
        return false
    }

    /// Opens and activates the native Edit > Paste menu on the focused field.
    /// This is the iOS 26-safe visible paste gesture: it uses only the shared
    /// pasteboard already verified to contain the fixture credential.
    @discardableResult
    private static func tapNativePasteMenu(in field: XCUIElement, app: XCUIApplication) -> Bool {
        field.press(forDuration: 1.0)
        let candidates = [
            app.menuItems["Paste"],
            app.menuItems.matching(NSPredicate(format: "label CONTAINS[c] %@", "Paste")).firstMatch,
            app.buttons["Paste"],
            app.keyboards.buttons["Paste"],
            app.keyboards.descendants(matching: .button)
                .matching(NSPredicate(format: "label CONTAINS[c] %@", "Paste")).firstMatch,
        ]
        for candidate in candidates {
            if candidate.waitForExistence(timeout: 1.5), candidate.isHittable {
                candidate.tap()
                return true
            }
        }
        return false
    }

    /// Reads only the masked representation to detect change; the credential
    /// itself is never logged or attached.
    private static func passwordFieldDidPopulate(
        _ field: XCUIElement,
        after before: String,
    ) -> Bool {
        let masked = field.value as? String ?? ""
        return !masked.isEmpty && masked != before
    }

    static func pastePassword(
        _ password: String,
        into field: XCUIElement,
        in app: XCUIApplication,
    ) throws {
        #if os(iOS) && targetEnvironment(simulator)
            let pasteboard = UIPasteboard.general
            // An "owned receipt" is the pasteboard change count at our own write —
            // the same verification production uses (SystemAPIKeySecretClipboard).
            // It never reads pasteboard contents, so no paste permission is needed.
            var ownedReceipt: Int?
            defer {
                if let receipt = ownedReceipt, pasteboard.changeCount == receipt {
                    pasteboard.items = []
                }
            }

            field.tap()

            // iPadOS may use a hardware/external keyboard with no on-screen
            // keyboard. The proof is the masked field change verified below plus
            // the signed-in screen postcondition, never software-keyboard presence.

            /// Native gestures only; never types a secret and never reads/logs the
            /// credential itself. Returns the refreshed masked baseline.
            func clearFieldAndReadBaseline() -> String {
                field.typeKey("a", modifierFlags: .command)
                field.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
                return field.value as? String ?? ""
            }

            /// Mirrors the app's API-key clipboard hardening: local-only plaintext
            /// with a short expiry. The write is verified by an owned change-count
            /// receipt, never by reading `pasteboard.string` back: reading general
            /// pasteboard contents from the runner is gated by iOS paste permission
            /// (PBErrorDomain Code=13 "Operation not authorized" on some devices)
            /// and can stall until the bounded TTL expires, failing before any
            /// native paste gesture. The expected token is verified privately by
            /// the native paste, the masked field change and the signed-in diary
            /// postcondition below — never logged, screenshotted or attached.
            func writeVerifiedCredential() throws {
                pasteboard.items = []
                let options: [UIPasteboard.OptionsKey: Any] = [
                    .localOnly: true,
                    .expirationDate: Date().addingTimeInterval(30),
                ]
                let before = pasteboard.changeCount
                pasteboard.setItems([[UTType.utf8PlainText.identifier: password]], options: options)
                let after = pasteboard.changeCount
                guard after > before else {
                    throw StateError(
                        description: "The simulator pasteboard did not accept the fixture "
                            + "credential write; refusing unverified password entry.",
                    )
                }
                ownedReceipt = after
            }

            var baseline = clearFieldAndReadBaseline()
            let attempts: [SmokePasteAttempt] = [.commandV, .editMenu, .commandV]

            for attempt in attempts {
                // Never paste blind: stop as soon as the field is already populated.
                if passwordFieldDidPopulate(field, after: baseline) {
                    break
                }

                // Re-clear with native gestures and refresh `before` for this try.
                baseline = clearFieldAndReadBaseline()
                // Renew the owned, local-only credential immediately before the
                // native paste gesture, after the field is focused and cleared.
                // The bounded 30s TTL now covers the gesture itself, not a blocked
                // content read that used to consume the whole window.
                try writeVerifiedCredential()

                switch attempt {
                case .commandV:
                    field.typeKey("v", modifierFlags: .command)
                case .editMenu:
                    // A failed gesture must not consume a blind retry: move on only
                    // after confirming the field is still unpopulated above.
                    guard tapNativePasteMenu(in: field, app: app) else { continue }
                }

                // The prompt consumes its originating gesture, so approval means
                // we wait for the settled post-prompt state before deciding.
                let approved = approvePastePromptIfPresent(in: app)
                let settled = waitUntil(timeout: approved ? 3 : 2) {
                    passwordFieldDidPopulate(field, after: baseline)
                }
                if settled {
                    break
                }
            }

            guard waitUntil(timeout: 3, condition: { passwordFieldDidPopulate(field, after: baseline) }) else {
                throw StateError(
                    description: "No native secure paste path populated the password "
                        + "field (Cmd+V and Edit > Paste were each retried from a "
                        + "verified empty field); refusing to typeText a secret.",
                )
            }

            // Final masked proof: the visible field changed and never exposes the
            // plaintext credential. No masked-character count is assumed.
            let masked = field.value as? String ?? ""
            guard !masked.isEmpty, !masked.contains(password) else {
                throw StateError(
                    description: "The password field did not mask the pasted value; "
                        + "refusing credentialed E2E.",
                )
            }
        #else
            throw XCTSkip(
                "Credentialed E2E requires the iOS Simulator shared pasteboard and "
                    +
                    "native paste path; macOS secure password entry is not supported/verified "
                    + "by this simulator-only E2E harness.",
            )
        #endif
    }
}

final class CalCoSmokeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = try CalCoE2E.makeApp()
    }

    override func tearDownWithError() throws {
        app = nil
    }

    func testLaunchShowsLoginOrDiary() {
        app.launch()

        let reached = CalCoE2E.waitUntil(timeout: 20) {
            CalCoE2E.isLoginFormVisible(in: self.app)
                || CalCoE2E.isLoadedDiary(in: self.app)
        }
        guard reached else {
            let observed = [
                "auth.session.restoreFailed",
                "app.configuration.error",
                "diary.sessionExpired",
                "diary.error",
                "diary.retry",
                "diary.loading",
            ].filter { app.descendants(matching: .any)[$0].exists }
            XCTFail(
                "Expected the sign-in form or a loaded diary after launch. Observed: "
                    + (observed.isEmpty ? "neither state" : observed.joined(separator: ", ")),
            )
            return
        }
    }

    func testSignInWhenCredentialsAvailable() throws {
        guard CalCoE2E.supportsSecurePasswordEntry else {
            throw XCTSkip(
                "Credentialed E2E requires the iOS Simulator secure paste path; "
                    + "macOS secure password entry is not supported/verified by this simulator-only E2E harness.",
            )
        }
        guard let credentials = CalCoE2E.credentials() else {
            throw XCTSkip(
                "No private E2E credentials were supplied; skipping the authenticated smoke.",
            )
        }

        app.launch()
        try CalCoE2E.requireFreshLogin(in: app)
        try CalCoE2E.signIn(credentials, in: app)
        CalCoE2E.dismissSavePasswordPromptWhenPresent(in: app)

        let loginError = app.descendants(matching: .any)["auth.login.error"]
        let loaded = CalCoE2E.waitForLoadedDiary(in: app, timeout: 30)
        if loaded {
            CalCoE2E.dismissSavePasswordPrompt(in: app)
        }
        XCTAssertTrue(
            loaded,
            loginError.exists
                ? "Login failed: \(loginError.label)"
                : "Signed in but the diary did not load.",
        )
    }
}
