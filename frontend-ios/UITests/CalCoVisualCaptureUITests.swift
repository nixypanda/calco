import Foundation
import XCTest

/// Opt-in evidence capture, not a pixel golden or critical-journeys suite.
@MainActor
final class CalCoVisualCaptureUITests: XCTestCase {
    private var app: XCUIApplication!
    private var baseURL = ""
    private var fixtureDay = ""
    private var swipeCount = 0
    private var captures = Set<String>()

    private struct HarnessError: Error {
        let message: String
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        if let requested = ProcessInfo.processInfo.environment["CALCO_VISUAL_ORIENTATION"] {
            switch requested {
            case "portrait":
                XCUIDevice.shared.orientation = .portrait
            case "landscape":
                XCUIDevice.shared.orientation = .landscapeRight
            default:
                throw HarnessError(message: "Unsupported CALCO_VISUAL_ORIENTATION '\(requested)'")
            }
        }
    }

    private func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw HarnessError(message: message) }
    }

    private func day() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private func request(
        _ method: String, _ path: String, body: [String: Any]? = nil, cookie: String? = nil,
    ) async throws -> (Data, HTTPURLResponse) {
        var request = try URLRequest(url: XCTUnwrap(URL(string: baseURL + path)))
        request.httpMethod = method
        request.timeoutInterval = 10
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let cookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return try (data, XCTUnwrap(response as? HTTPURLResponse))
    }

    private func health() async throws {
        let (data, response) = try await request("GET", "/__qa/health")
        try require(response.statusCode == 200, "Fixture health failed")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        try require(payload["fixture"] as? String == "native-completion-qa", "Wrong fixture")
        try require(fixtureDay == day(), "Date rollover invalidates paired evidence")
    }

    private func seed() async throws -> String {
        let body: [String: Any] = [
            "today": fixtureDay, "log_post": "success", "seed_logs": true, "assistant_enabled": false,
        ]
        let reset = try XCTAttachment(
            data: JSONSerialization.data(withJSONObject: body),
            uniformTypeIdentifier: "public.json",
        )
        reset.name = "fixture-reset"
        reset.lifetime = .keepAlways
        add(reset)
        let (_, resetResponse) = try await request("POST", "/__qa/reset", body: body)
        try require(resetResponse.statusCode == 200, "Reset failed")
        let (_, login) = try await request(
            "POST", "/api/auth/login", body: ["username": "native-qa", "password": "native-qa"],
        )
        try require(login.statusCode == 200, "Seed login failed")
        let cookie = (login.value(forHTTPHeaderField: "Set-Cookie") ?? "").split(separator: ";").first.map(String.init)
        let food: [String: Any] = [
            "name": "Native QA Custom Oats", "brand": "Native QA", "categories": ["Breakfast"],
            "default_quantity": "100", "default_unit": "g",
            "nutrients": [
                ["code": "ENERGY_KCAL", "amount_per_100g": "380"],
                ["code": "PROTEIN_G", "amount_per_100g": "13"],
                ["code": "CARBS_G", "amount_per_100g": "60"],
                ["code": "FAT_G", "amount_per_100g": "7"],
                ["code": "FIBER_G", "amount_per_100g": "10"],
            ],
            "servings": [["unit": "serving", "grams_per_unit": "40"]],
        ]
        let (data, response) = try await request("POST", "/api/foods/custom", body: food, cookie: cookie)
        try require(response.statusCode == 201, "Oats seed failed")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(object["id"] as? String)
    }

    private func marker(_ id: String) throws {
        try require(app.descendants(matching: .any)[id].firstMatch.waitForExistence(timeout: 20), "Missing \(id)")
    }

    private func swipe(up upward: Bool) {
        swipeCount += 1
        if upward {
            app.swipeUp(velocity: .slow)
        } else {
            app.swipeDown(velocity: .slow)
        }
    }

    private func reveal(_ id: String, up upward: Bool = true) throws -> XCUIElement {
        for attempt in 0 ... 8 {
            if let element = app.descendants(matching: .any).matching(identifier: id)
                .allElementsBoundByIndex.first(where: isRevealed)
            {
                return element
            }
            if attempt < 8 {
                swipe(up: upward)
            }
        }
        throw HarnessError(message: "Not hittable: \(id)")
    }

    /// Use runtime chrome/keyboard frames, not assumed status/nav-bar heights.
    private func isRevealed(_ element: XCUIElement) -> Bool {
        guard element.exists, element.isHittable,
              let window = app.windows.allElementsBoundByIndex.first(where: {
                  let frame = $0.frame.intersection(app.frame)
                  return $0.exists && frame.width > 0 && frame.height > 0
              }) else { return false }
        var region = window.frame.intersection(app.frame)
        let bars = app.navigationBars.allElementsBoundByIndex
            + app.tabBars.allElementsBoundByIndex
            + app.keyboards.allElementsBoundByIndex
            + app.toolbars.allElementsBoundByIndex
        for bar in bars where bar.exists {
            let obstruction = bar.frame.intersection(region)
            guard !obstruction.isNull, !obstruction.isEmpty else { continue }
            if obstruction.midY < region.midY {
                region = CGRect(x: region.minX, y: obstruction.maxY,
                                width: region.width, height: max(0, region.maxY - obstruction.maxY))
            } else {
                region.size.height = max(0, obstruction.minY - region.minY)
            }
        }
        let frame = element.frame
        return !frame.isEmpty && region.contains(frame)
    }

    private func tap(_ id: String, up upward: Bool = true) throws {
        let toolbar = app.navigationBars.buttons[id].firstMatch
        if toolbar.exists, toolbar.isHittable {
            toolbar.tap()
            return
        }
        try reveal(id, up: upward).tap()
    }

    private func back(_ label: String) throws {
        let named = app.navigationBars.buttons[label].firstMatch
        let button = named.exists ? named : app.navigationBars.buttons["BackButton"].firstMatch
        try require(button.waitForExistence(timeout: 8) && button.isHittable, "Missing explicit Back \(label)")
        try require([label, "Back"].contains(button.label), "Unexpected explicit back label")
        button.tap()
    }

    private func backToDiary(from destination: String) throws {
        try marker(destination)
        let customBack = app.navigationBars.buttons["diary.editor.back"].firstMatch
        let button = customBack.exists ? customBack : app.navigationBars.buttons["BackButton"].firstMatch
        try require(button.waitForExistence(timeout: 8) && button.isHittable, "Missing Diary BackButton")
        try require(["Back", "Diary"].contains(button.label), "Unexpected Diary back label")
        button.tap()
        if !CalCoE2E.waitForLoadedDiary(in: app, timeout: 4) {
            // The taller Diary hero can leave the summary outside the List's
            // window; reveal it before declaring the return failed.
            _ = try? reveal("diary.summary.calories", up: false)
        }
        try require(CalCoE2E.waitForLoadedDiary(in: app, timeout: 20), "Back did not return to Diary")
    }

    private func tab(_ label: String) throws {
        let button = app.tabBars.buttons[label].firstMatch
        try require(button.waitForExistence(timeout: 8) && button.isHittable, "Missing tab \(label)")
        button.tap()
    }

    /// A fresh simulator presents a one-time multilingual keyboard introduction
    /// that replaces the keyboard and blocks the login controls. Tap its visible
    /// Continue action; never guess at an unseen button.
    private func dismissKeyboardIntroduction() throws -> Bool {
        let markers = ["Type English and Hindi", "Type both languages on the same keyboard."]
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for scope in [app.keyboards.firstMatch, app!, springboard] {
            guard markers.contains(where: { scope.staticTexts[$0].exists }) else { continue }
            let continueButton = scope.buttons["Continue"].firstMatch
            try require(
                continueButton.waitForExistence(timeout: 8) && continueButton.isHittable,
                "Keyboard introduction Continue not hittable",
            )
            continueButton.tap()
            try require(CalCoE2E.waitUntil(timeout: 8) {
                !markers.contains(where: { scope.staticTexts[$0].exists })
            }, "Keyboard introduction did not dismiss")
            let note = XCTAttachment(string: "Dismissed multilanguage keyboard introduction via Continue")
            note.name = "keyboard-introduction-dismissed"
            note.lifetime = .keepAlways
            add(note)
            return true
        }
        return false
    }

    private func dismissKeyboardIntroductions() throws {
        for _ in 0 ..< 3 {
            guard try dismissKeyboardIntroduction() else { return }
        }
        throw HarnessError(message: "Keyboard introduction did not clear")
    }

    private func prompts(wait: TimeInterval = 2) throws {
        try dismissKeyboardIntroductions()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for owner in [app!, springboard] {
            let notNow = owner.buttons["Not Now"].firstMatch
            if notNow.waitForExistence(timeout: wait), notNow.isHittable {
                notNow.tap()
            }
            // Record actual visible actions; never guess a Keyboard Detected button.
            if owner.staticTexts["Keyboard Detected"].exists {
                let diagnostic = XCTAttachment(string: owner.debugDescription)
                diagnostic.name = "keyboard-detected-visible-actions"
                diagnostic.lifetime = .keepAlways
                add(diagnostic)
                throw HarnessError(message: "Keyboard Detected requires inspection of actual visible action")
            }
            try require(owner.alerts.count == 0, "Unexpected prompt")
        }
    }

    private func submitCredentials() throws {
        let username = app.textFields["auth.login.username"]
        let password = app.secureTextFields["auth.login.password"]
        username.tap()
        try prompts()
        // Return puts the keyboard away: its accessory bar otherwise covers the
        // password row on a phone and swallows the tap.
        username.typeText("native-qa\n")
        try dismissKeyboardIntroductions()
        password.tap()
        password.typeText("native-qa")
        try dismissKeyboardIntroductions()
        let keyboardSubmit = app.buttons["auth.login.keyboard.submit"].firstMatch
        if keyboardSubmit.exists, keyboardSubmit.isHittable {
            keyboardSubmit.tap()
        } else {
            try tap("auth.login.submit")
        }
    }

    private func snap(_ name: String, _ destination: String) async throws {
        try await health()
        try marker(destination)
        try prompts()
        try require(app.wait(for: .runningForeground, timeout: 8), "App not foreground")
        try require(captures.insert(name).inserted, "Duplicate screenshot")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testScreenTour() async throws {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else {
            throw XCTSkip("Opt-in evidence capture")
        }
        continueAfterFailure = false
        let port = try XCTUnwrap(Int(ProcessInfo.processInfo.environment["CALCO_FIXTURE_PORT"] ?? ""))
        try require((1024 ... 65535).contains(port), "Invalid fixture port")
        baseURL = "http://127.0.0.1:\(port)"
        fixtureDay = day()
        try await health()
        let oatsID = try await seed()
        app = XCUIApplication(bundleIdentifier: "dev.calco.CalCo.Test")
        app.launchEnvironment["CALCO_API_BASE_URL"] = baseURL
        app.launchEnvironment["CALCO_E2E_FRESH_SESSION"] = "1"
        app.launchEnvironment["CALCO_DIARY_PREFETCH"] = "0"
        app.launch()
        try marker("auth.login.username")
        try prompts()
        let username = app.textFields["auth.login.username"]
        let password = app.secureTextFields["auth.login.password"]
        try require(
            (username.value as? String ?? "").isEmpty || username.value as? String == username.placeholderValue,
            "Login username must be empty",
        )
        try require(
            (password.value as? String ?? "").isEmpty || password.value as? String == password.placeholderValue,
            "Login password must be empty",
        )
        try await snap("01-login", "auth.login.username")
        try submitCredentials()
        try prompts(wait: 15)
        try require(CalCoE2E.waitForLoadedDiary(in: app, timeout: 40), "Diary failed")
        try prompts()
        try await snap("02-diary-today", "diary.calendar")
        _ = try reveal("diary.addFood.late_night_snack")
        try await snap("03-diary-scrolled-bottom", "diary.addFood.late_night_snack")
        let calendar = app.navigationBars.buttons["diary.calendar"].firstMatch
        if calendar.exists, calendar.isHittable {
            calendar.tap()
        } else {
            try reveal("diary.calendar", up: false).tap()
        }
        try await snap("04-calendar", "diary.calendar.sheet")
        try tap("diary.calendar.cancel")
        try tap("diary.previousDay")
        try await snap("05-diary-historical-day", "diary.log.hist-log-001")
        try tap("diary.addFood.breakfast")
        let search = app.searchFields.firstMatch
        try require(search.waitForExistence(timeout: 20), "Missing inline search")
        try await snap("06-add-food-search", "search.recents")
        search.tap()
        search.typeText("apple")
        try await snap("07-add-food-search-query", "search.result.qa-apple")
        try tap("search.result.qa-apple")
        try marker("foodDetail.amount.field")
        try await snap("08-food-detail-top", "foodLog.sheet")
        _ = try reveal("foodDetail.nutritionPreview")
        try await snap("09-food-nutrition", "foodDetail.nutritionPreview")
        try tap("foodLog.cancel")
        try backToDiary(from: "search.loggingContext")
        try tab("Search")
        try await snap("10-search-tab", "search.recents")
        let rootSearch = app.searchFields.firstMatch
        try require(rootSearch.waitForExistence(timeout: 20) && rootSearch.isHittable, "Missing native search")
        rootSearch.tap()
        try tap("search.scanBarcode")
        _ = try reveal("search.barcode.idle")
        try await snap("11-search-scanner-sheet", "search.barcode.idle")
        if app.buttons["search.barcode.cancelButton"].exists {
            try tap("search.barcode.cancelButton")
        }
        try tap("search.scanner.cancel")
        try require(CalCoE2E.waitUntil(timeout: 8) {
            !self.app.descendants(matching: .any)["search.barcode.field"].exists
        }, "Scanner sheet did not dismiss")
        try tab("Diary")
        try tap("diary.log.hist-log-001", up: false)
        try await snap("12-log-editor", "diary.editor.save")
        try backToDiary(from: "diary.editor.save")
        try tap("diary.nutrition", up: false)
        try await snap("13-nutrition-details", "nutrition.details")
        try backToDiary(from: "nutrition.details")
        try tab("Library")
        try marker("library.row.\(oatsID)")
        try await snap("14-library-hub", "library.segment")
        try await snap("15-library-foods", "library.row.\(oatsID)")
        try tap("library.row.\(oatsID)")
        try await snap("16-library-food-detail", "library.detail")
        try back("Library")
        let meals = app.segmentedControls["library.segment"].buttons["Meals"]
        try require(meals.isHittable, "Meals segment not hittable")
        meals.tap()
        try await snap("17-library-meals", "meals.list.row.qa-meal-1")
        try tap("meals.list.row.qa-meal-1")
        try await snap("18-meal-detail", "meals.detail")
        try tab("Settings")
        try await snap("19a-settings-root", "settings.root")
        try tap("settings.row.goals")
        try marker("settings.goals.calories")
        try await snap("19b-goals", "settings.goals")
        try back("Settings")
        try tap("settings.row.slots")
        try marker("settings.slots.breakfast")
        try await snap("20a-slots", "settings.slots")
        try back("Settings")
        try tap("settings.apiKeys.entry")
        // The fixture always seeds one read-only key, so revoke it through the UI
        // to capture the frozen empty state without inventing a fixture mode.
        let revoke = app.descendants(matching: .any)["settings.apiKeys.revoke.qa-api-key-1"].firstMatch
        if revoke.waitForExistence(timeout: 4) {
            try tap("settings.apiKeys.revoke.qa-api-key-1")
            let confirm = app.alerts.buttons["Revoke"].firstMatch
            try require(confirm.waitForExistence(timeout: 8), "Missing revoke confirmation")
            confirm.tap()
        }
        try await snap("20b-api-keys-empty", "settings.apiKeys.empty")
        try back("Settings")
        try tap("auth.signOut")
        try await snap("20c-sign-out-confirm", "settings.signOut.confirm")
        // iOS 26 presents the sign-out confirmation as a popover with no Cancel
        // button; an outside tap is the system-provided dismissal.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        try require(CalCoE2E.waitUntil(timeout: 8) {
            !self.app.descendants(matching: .any)["settings.signOut.confirm"].exists
        }, "Sign-out confirmation did not dismiss")
        try require(captures.count == 23, "Incomplete inventory")
        let trace = XCTAttachment(string: "Reveal/scroll swipes: \(swipeCount)")
        trace.name = "tour-scroll-count"
        trace.lifetime = .keepAlways
        add(trace)
    }

    /// Walks the layouts that broke at the largest accessibility text size.
    func testLargestTextTour() async throws {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else {
            throw XCTSkip("Opt-in evidence capture")
        }
        // Layout checks are independent, so one failure still captures the rest.
        continueAfterFailure = true
        let port = try XCTUnwrap(Int(ProcessInfo.processInfo.environment["CALCO_FIXTURE_PORT"] ?? ""))
        try require((1024 ... 65535).contains(port), "Invalid fixture port")
        baseURL = "http://127.0.0.1:\(port)"
        fixtureDay = day()
        try await health()
        let oatsID = try await seed()
        let (_, login) = try await request(
            "POST", "/api/auth/login", body: ["username": "native-qa", "password": "native-qa"],
        )
        let session = try XCTUnwrap(
            (login.value(forHTTPHeaderField: "Set-Cookie") ?? "")
                .split(separator: ";").first?.split(separator: "=", maxSplits: 1).last,
        )
        app = XCUIApplication(bundleIdentifier: "dev.calco.CalCo.Test")
        app.launchArguments += [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launchEnvironment["CALCO_API_BASE_URL"] = baseURL
        app.launchEnvironment["CALCO_E2E_SESSION_COOKIE"] = String(session)
        app.launchEnvironment["CALCO_DIARY_PREFETCH"] = "0"
        app.launch()
        try require(CalCoE2E.waitForLoadedDiary(in: app, timeout: 40), "Diary failed")

        let opened = Date()
        try tap("diary.calendar", up: false)
        try await snap("ax-calendar", "diary.calendar.day.\(fixtureDay)")
        XCTAssertLessThan(Date().timeIntervalSince(opened), 15, "The calendar stalled while opening.")
        let today = app.buttons["diary.calendar.day.\(fixtureDay)"].firstMatch
        XCTAssertTrue(today.isHittable && app.frame.contains(today.frame), "Today is off screen: \(today.frame)")
        try tap("diary.calendar.cancel")

        try tap("diary.previousDay")
        try marker("diary.nutrition")
        try tap("diary.nutrition", up: false)
        try await snap("ax-nutrition-top", "nutrition.overview")
        app.swipeUp(velocity: .slow)
        try await snap("ax-nutrition-scrolled", "nutrition.details")
        try backToDiary(from: "nutrition.details")

        try tab("Search")
        try marker("scopeBar")
        try await snap("ax-search", "search.recents")
        let field = app.searchFields["search.inline.field"].firstMatch
        let title = app.navigationBars.firstMatch
        let scopes = app.segmentedControls["scopeBar"].firstMatch
        XCTAssertGreaterThanOrEqual(field.frame.minY, title.frame.maxY - 1, "The search field covers the title.")
        XCTAssertGreaterThanOrEqual(scopes.frame.minY, field.frame.maxY - 1, "The search field covers the scopes.")
        field.tap()
        field.typeText("apple\n")
        try marker("search.result.qa-apple")
        try await snap("ax-search-results", "search.result.qa-apple")
        // The row is taller than the visible region `reveal` requires.
        app.buttons["search.result.qa-apple"].firstMatch.tap()
        try marker("foodLog.sheet")
        _ = try reveal("foodDetail.liveNutrition.energy")
        try await snap("ax-log-macros", "foodDetail.liveNutrition.energy")
        app.swipeUp(velocity: .slow)
        try await snap("ax-log-nutrients", "foodLog.sheet")
        try tap("foodLog.cancel")

        try tab("Library")
        try tap("library.row.\(oatsID)")
        try marker("library.detail")
        app.swipeUp(velocity: .slow)
        try await snap("ax-library-food", "library.detail")
    }

    // MARK: - iPad refinement tour (soft navigation, either orientation)

    private func snapSoft(_ name: String, markers: [String], timeout: TimeInterval = 8) {
        for markerID in markers where app.descendants(matching: .any)[markerID].firstMatch
            .waitForExistence(timeout: timeout)
        {
            do {
                try require(captures.insert(name).inserted, "Duplicate screenshot \(name)")
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            } catch {
                let note = XCTAttachment(string: "snapSoft \(name) failed: \(error)")
                note.name = "snapsoft-failed-\(name)"
                note.lifetime = .keepAlways
                add(note)
            }
            return
        }
        let note = XCTAttachment(string: "snapSoft \(name): none of \(markers) appeared")
        note.name = "snapsoft-missing-\(name)"
        note.lifetime = .keepAlways
        add(note)
        let actual = XCTAttachment(screenshot: app.screenshot())
        actual.name = "\(name)-actual"
        actual.lifetime = .keepAlways
        add(actual)
    }

    private func softTap(_ id: String, scrollsUp: Bool = true) {
        let toolbar = app.navigationBars.buttons[id].firstMatch
        if toolbar.exists, toolbar.isHittable {
            toolbar.tap()
            return
        }
        if let element = try? reveal(id, up: scrollsUp) {
            element.tap()
        }
    }

    private func softBack() {
        let candidates = app.navigationBars.buttons.allElementsBoundByIndex
            .filter { $0.exists && $0.isHittable && $0.identifier != "foodLog.cancel" }
        if let back = candidates.first(where: {
            $0.identifier == "BackButton" || $0.label == "Back" || $0.label == "Diary"
                || $0.label.localizedCaseInsensitiveContains("Apple")
        }) {
            back.tap()
        }
    }

    private func dismissLogSheetIfPresented() {
        for _ in 0 ..< 6 {
            let sheet = app.descendants(matching: .any)["foodLog.sheet"].firstMatch
            guard sheet.waitForExistence(timeout: 3) else { return }
            let cancel = app.navigationBars.buttons["foodLog.cancel"].firstMatch
            if cancel.exists, cancel.isHittable {
                cancel.tap()
            } else {
                softTap("foodLog.cancel")
            }
            _ = CalCoE2E.waitUntil(timeout: 3) { !sheet.exists }
            if !sheet.exists {
                return
            }
        }
    }

    private func softTab(_ label: String) {
        let identifier = [
            "Diary": "app.tab.diary",
            "Search": "app.tab.search",
            "Library": "app.tab.library",
            "Settings": "app.tab.settings",
        ][label]
        let queries = [
            identifier.map { app.descendants(matching: .any)[$0].firstMatch },
            app.tabBars.buttons[label].firstMatch,
            app.buttons[label].firstMatch,
        ].compactMap(\.self)
        for query in queries where query.waitForExistence(timeout: 6) && query.isHittable {
            query.tap()
            return
        }
    }

    func testIpadRefinementTour() async throws {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else {
            throw XCTSkip("Opt-in evidence capture")
        }
        continueAfterFailure = false
        let port = try XCTUnwrap(Int(ProcessInfo.processInfo.environment["CALCO_FIXTURE_PORT"] ?? ""))
        try require((1024 ... 65535).contains(port), "Invalid fixture port")
        baseURL = "http://127.0.0.1:\(port)"
        fixtureDay = day()
        try await health()
        let oatsID = try await seed()
        app = XCUIApplication(bundleIdentifier: "dev.calco.CalCo.Test")
        app.launchEnvironment["CALCO_API_BASE_URL"] = baseURL
        app.launchEnvironment["CALCO_E2E_FRESH_SESSION"] = "1"
        app.launchEnvironment["CALCO_DIARY_PREFETCH"] = "0"
        app.launch()
        snapSoft("login", markers: ["auth.login.username"])
        try prompts()
        try submitCredentials()
        _ = CalCoE2E.waitForLoadedDiary(in: app, timeout: 40)
        try prompts()
        snapSoft("diary", markers: ["diary.calendar", "diary.summary.calories"])
        app.swipeUp(velocity: .slow)
        snapSoft("diary-scrolled", markers: ["diary.list"])
        app.swipeDown()

        // Diary Add food context, then the log sheet and its food preview.
        softTap("diary.addFood.breakfast")
        snapSoft("diary-addfood", markers: ["search.loggingContext", "search.recents"])
        if let search = app.searchFields.allElementsBoundByIndex.first(where: { $0.isHittable }) {
            search.tap()
            search.typeText("apple")
        }
        snapSoft("addfood-results", markers: ["search.result.qa-apple"])
        softTap("search.result.qa-apple")
        snapSoft("log-sheet", markers: ["foodLog.sheet"])
        dismissLogSheetIfPresented()
        softBack()

        // Nutrition details from the Diary summary.
        softTap("diary.nutrition", scrollsUp: false)
        snapSoft("nutrition-details", markers: ["nutrition.details", "nutrition.overview"])
        softBack()
        softTap("diary.calendar.cancel", scrollsUp: false)

        // Library: cold foods, Meals segment both ways, detail, rotation.
        softTab("Library")
        snapSoft("library-foods", markers: ["library.row.\(oatsID)", "library.list", "library.loading"])
        let mealsSegment = app.segmentedControls["library.segment"].buttons["Meals"].firstMatch
        if mealsSegment.exists, mealsSegment.isHittable {
            mealsSegment.tap()
        }
        snapSoft("library-meals", markers: ["meals.list.row.qa-meal-1", "meals.list"])
        softTap("meals.list.row.qa-meal-1")
        snapSoft("library-meal-detail", markers: ["meals.detail"])
        softTap("meals.detail.edit")
        snapSoft("meal-editor", markers: ["meals.editor.name", "meals.editor"])
        softBack()
        let foodsSegment = app.segmentedControls["library.segment"].buttons["Foods"].firstMatch
        if foodsSegment.exists, foodsSegment.isHittable {
            foodsSegment.turnSafeTap()
        }
        snapSoft("library-foods-again", markers: ["library.row.\(oatsID)", "library.list"])
        softTap("library.row.\(oatsID)")
        snapSoft("library-detail", markers: ["library.detail", "library.detail.empty"])
        app.swipeUp(velocity: .slow)
        snapSoft("library-detail-scrolled", markers: ["library.detail"])
        app.swipeDown()
        let wasLandscape = app.frame.width > app.frame.height
        XCUIDevice.shared.orientation = wasLandscape ? .portrait : .landscapeRight
        _ = CalCoE2E.waitUntil(timeout: 8) { self.app.frame.width != self.app.frame.height || true }
        snapSoft("library-rotated", markers: ["library.detail", "library.list", "library.row.\(oatsID)"],
                 timeout: 12)
        XCUIDevice.shared.orientation = wasLandscape ? .landscapeRight : .portrait
        snapSoft("library-rotated-back", markers: ["library.detail", "library.list"])
        if mealsSegment.exists, mealsSegment.isHittable {
            mealsSegment.tap()
        }
        snapSoft("library-meals-after-rotation", markers: ["meals.list.row.qa-meal-1", "meals.list"])

        // Settings root and one drill-down.
        softTab("Settings")
        snapSoft("settings-root", markers: ["settings.root"])
        softTap("settings.row.goals")
        snapSoft("settings-goals", markers: ["settings.goals", "settings.goals.calories"])
        softBack()
        softTap("settings.apiKeys.entry")
        snapSoft("api-keys", markers: ["settings.apiKeys", "settings.apiKeys.empty"])
        // Search tab: catalog tap outcome (detail browse vs direct sheet).
        softTab("Search")
        snapSoft("search-tab", markers: ["search.recents", "search.loggingContext"])
        if let search = app.searchFields.allElementsBoundByIndex.first(where: { $0.isHittable }) {
            search.tap()
            search.typeText("apple")
        }
        snapSoft("search-results", markers: ["search.result.qa-apple"])
        softTap("search.result.qa-apple")
        snapSoft("search-after-tap", markers: ["search.detail.log", "foodLog.sheet"])
        dismissLogSheetIfPresented()
    }
}

private extension XCUIElement {
    func turnSafeTap() {
        if isHittable {
            tap()
        }
    }
}
