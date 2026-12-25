import XCTest

#if os(iOS) && targetEnvironment(simulator)
    import UIKit
    import UniformTypeIdentifiers
#endif

private enum SmokePasteAttempt {
    case commandV
    case editMenu
}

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
            true
        #else
            false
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
        app.launchEnvironment["CALCO_DIARY_PREFETCH"] = "0"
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
        condition: () -> Bool,
    ) -> Bool {
        // XCTNSPredicateExpectation and waitForExistence first check after about
        // a second, which was a third of the suite's runtime.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return true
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

        let settings = app.descendants(matching: .any).matching(identifier: "app.tab.settings")
        let semanticSettings = app.tabBars.buttons["Settings"]
        if waitUntil(timeout: 10, condition: {
            settings.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
                || semanticSettings.isHittable
        }) {
            let tab = settings.allElementsBoundByIndex.first { $0.exists && $0.isHittable }
                ?? semanticSettings
            tab.tap()
            let root = app.descendants(matching: .any)["settings.root"]
            guard waitUntil(timeout: timeout, condition: {
                root.exists || ["settings.goals", "settings.slots", "settings.apiKeys"].contains {
                    app.descendants(matching: .any)[$0].exists
                }
            }) else {
                throw StateError(description: "The Settings tab did not show its root or a retained page.")
            }
            for _ in 0 ..< 4 {
                if root.exists {
                    break
                }
                let page = ["settings.goals", "settings.slots", "settings.apiKeys"]
                    .map { app.descendants(matching: .any)[$0] }.first { $0.exists }
                let guardedBack = ["settings.goals.back", "settings.slots.back"]
                    .map { app.buttons[$0] }.first { $0.exists && $0.isHittable && $0.isEnabled }
                if let guardedBack {
                    guardedBack.tap()
                    let discard = app.alerts.buttons["Discard changes"]
                    guard discard.appears(within: timeout) else {
                        throw StateError(description: "The retained Settings draft did not offer guarded discard.")
                    }
                    discard.tap()
                } else {
                    let backs = app.navigationBars.buttons.matching(
                        NSPredicate(format: "label == %@ OR label == %@", "Settings", "Back"),
                    ).allElementsBoundByIndex.filter { $0.exists && $0.isHittable && $0.isEnabled }
                    guard backs.count == 1, let back = backs.first else {
                        throw StateError(description: "Cannot return the retained Settings page to its root.")
                    }
                    back.tap()
                }
                guard waitUntil(timeout: timeout, condition: {
                    root.exists || (page != nil && page?.exists == false)
                }) else {
                    throw StateError(description: "Settings navigation did not settle.")
                }
            }
            guard root.appears(within: timeout) else {
                throw StateError(description: "Settings root did not appear before Sign Out.")
            }
            let signOut = app.buttons["auth.signOut"]
            guard signOut.isHittable(within: timeout) else {
                throw StateError(description: "Settings root Sign Out is not reachable.")
            }
            signOut.tap()
            let confirm = app.buttons["settings.signOut.confirm"]
            guard confirm.appears(within: timeout) else {
                throw StateError(description: "Sign Out did not offer its confirmation.")
            }
            confirm.tap()
            guard waitForLogin(in: app, timeout: timeout) else {
                throw StateError(description: "Confirmed Sign Out did not return to the login form.")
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
        guard notNow.isHittable(within: timeout) else { return }
        // The system sheet still animates; a tap while it slides up misses.
        _ = waitUntil(timeout: timeout) {
            if notNow.exists, notNow.isHittable {
                notNow.tap()
            }
            return !notNow.exists
        }
    }

    static func signIn(_ credentials: Credentials, in app: XCUIApplication) throws {
        let username = app.textFields["auth.login.username"]
        let password = app.secureTextFields["auth.login.password"]
        let submit = app.buttons["auth.login.submit"]

        guard username.appears(within: 20),
              password.appears(within: 20),
              submit.appears(within: 20)
        else {
            throw StateError(description: "The login form disappeared before credential entry.")
        }

        username.tap()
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
            guard container.appears(within: 2) else { continue }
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
            if candidate.isHittable(within: 1.5) {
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

            func clearFieldAndReadBaseline() -> String {
                field.typeKey("a", modifierFlags: .command)
                field.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
                return field.value as? String ?? ""
            }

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

                baseline = clearFieldAndReadBaseline()
                try writeVerifiedCredential()

                switch attempt {
                case .commandV:
                    field.typeKey("v", modifierFlags: .command)
                case .editMenu:
                    guard tapNativePasteMenu(in: field, app: app) else { continue }
                }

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
                    "native paste path; a physical device is not supported "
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

    func testMalformedBaseURLShowsConfigurationError() {
        app.launchEnvironment[CalCoE2E.appBaseURLEnvironmentKey] = "ftp://x"
        app.launch()

        let error = app.descendants(matching: .any)["app.configuration.error"]
        XCTAssertTrue(
            error.appears(within: 20),
            "The configuration error screen did not expose app.configuration.error.",
        )
        // The message is code-owned (the env var name is not localised), so it
        // stays stable when the title copy changes.
        let message = app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@", "CALCO_API_BASE_URL"))
            .firstMatch
        XCTAssertTrue(message.appears(within: 5), "The configuration error message is missing.")
    }

    func testSignInWhenCredentialsAvailable() throws {
        guard CalCoE2E.supportsSecurePasswordEntry else {
            throw XCTSkip(
                "Credentialed E2E requires the iOS Simulator secure paste path; "
                    + "a physical device is not supported by this simulator-only E2E harness.",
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

extension XCUIElement {
    func appears(within timeout: TimeInterval) -> Bool {
        CalCoE2E.waitUntil(timeout: timeout) { exists }
    }

    func isHittable(within timeout: TimeInterval) -> Bool {
        CalCoE2E.waitUntil(timeout: timeout) { exists && isHittable }
    }
}
