import Foundation
import XCTest

final class CalCoCriticalJourneysUITests: XCTestCase {
    private var app: XCUIApplication!
    private var fixtureSessionCookie: String?
    private var ownedBatchHold = false
    private var ownedLogsGetHold = false

    private enum Fixture {
        static let defaultPort = 3932
        static let portEnvironmentKey = "CALCO_FIXTURE_PORT"
        static func port(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Int {
            guard let value = environment[portEnvironmentKey] else { return defaultPort }
            guard !value.isEmpty,
                  value.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let port = Int(value),
                  (1024 ... 65535).contains(port)
            else {
                throw HarnessError(description:
                    "CALCO_FIXTURE_PORT must be a port number in 1024...65535, got '\(value)'.")
            }
            return port
        }

        static var baseURL: String {
            "http://127.0.0.1:\((try? port()) ?? defaultPort)"
        }

        static let fixtureMarker = "native-completion-qa"
        static let username = "native-qa"
        static let password = "native-qa"
    }

    private enum Identifier {
        static let calories = "diary.summary.calories"
        static let remaining = "diary.summary.remaining"
        static let progress = "diary.summary.progress"
        static let protein = "diary.summary.protein"
        static let carbs = "diary.summary.carbs"
        static let fat = "diary.summary.fat"
        static let macroMode = "diary.summary.macroMode"
        static let calendar = "diary.calendar"
        static let calendarSheet = "diary.calendar.sheet"
        static let calendarCancel = "diary.calendar.cancel"
        static let previousDay = "diary.previousDay"
        static let nextDay = "diary.nextDay"
        static let manageSlots = "diary.manageSlots"
        static let editGoals = "diary.editGoals"
        static let menu = "diary.menu"
        static let nutrition = "diary.nutrition"

        static func calendarDay(_ isoDate: String) -> String {
            "diary.calendar.day.\(isoDate)"
        }

        static let latestBreakfast = "diary.latest.breakfast"
        static let addFoodBreakfast = "diary.addFood.breakfast"
        static let latestReview = "diary.latest.review"
        static let latestCancel = "diary.latest.cancel"
        static let latestSubmit = "diary.latest.submit"
        static let sheetLatestError = "diary.latest.error"

        static let historicalLogIDs = (1 ... 8).map { String(format: "diary.log.hist-log-%03d", $0) }
        static let historicalItemIDs = ["diary.latest.item.hist-log-001", "diary.latest.item.hist-log-002"]

        static let settingsRoot = "settings.root"
        static let settingsGoals = "settings.goals"
        static let settingsSlots = "settings.slots"
        static let settingsCalories = "settings.goals.calories"
        static let settingsProtein = "settings.goals.protein"
        static let settingsCarbs = "settings.goals.carbs"
        static let settingsFat = "settings.goals.fat"
        static let settingsSave = "settings.goals.save"
        static let settingsSaved = "settings.saved"
        static let diaryTab = "app.tab.diary"

        static let settingsSlotsSave = "settings.slots.save"
        static let settingsBreakfast = "settings.slots.breakfast"
        static let settingsLunch = "settings.slots.lunch"
        static let settingsDinner = "settings.slots.dinner"
        static let settingsSnack = "settings.slots.snack"
        static let settingsLateNightSnack = "settings.slots.late_night_snack"
        static let addFoodDinner = "diary.addFood.dinner"
        static let addFoodSnack = "diary.addFood.snack"
        static let addFoodLunch = "diary.addFood.lunch"
        static let addFoodLateNightSnack = "diary.addFood.late_night_snack"
        static let latestLunch = "diary.latest.lunch"
    }

    private enum Timeout {
        static let short: TimeInterval = 8
        static let normal: TimeInterval = 20
        static let long: TimeInterval = 40
    }

    private var usesAccessibilityContentSize: Bool {
        (ProcessInfo.processInfo.environment["CALCO_CONTENT_SIZE"] ?? "large")
            .contains("accessibility")
    }

    private func heroMacroLabel(protein: String, carbs: String, fat: String) -> String {
        "Protein\u{00A0}\(protein)\u{00A0}g · Carbs\u{00A0}\(carbs)\u{00A0}g · Fat\u{00A0}\(fat)\u{00A0}g"
    }

    private func heroMacroPercentLabel(protein: String, carbs: String, fat: String) -> String {
        "Protein\u{00A0}\(protein) · Carbs\u{00A0}\(carbs) · Fat\u{00A0}\(fat)"
    }

    /// Visual QA must never capture the password form, the Save Password prompt, or the API-key secret.
    private func captureVisual(_ name: String) {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else { return }
        // Fail fast: an unready screenshot must never be attached.
        guard app.wait(for: .runningForeground, timeout: Timeout.short) else {
            XCTFail("CalCo was not foreground for \(name); no screenshot was attached.")
            return
        }
        // App-visible readiness, read once instead of re-querying a proxy.
        // This only gates capture; the explicit layout checks in the
        // summary/report capture helpers remain in force.
        let hasVisibleWindow = app.windows.allElementsBoundByIndex.contains { window in
            guard window.exists else { return false }
            let frame = window.frame
            return frame.width > 0 && frame.height > 0
                && frame.intersection(app.frame).width > 0
                && frame.intersection(app.frame).height > 0
        }
        guard hasVisibleWindow else {
            XCTFail("CalCo had no visible app window for \(name); no screenshot was attached.")
            return
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Records the visible List cell frames so loading/loaded anchors can be
    /// compared from one visual run. Test-only evidence; never gates the journey.
    private func captureDiaryAnchors(_ name: String) {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else { return }
        let cells = app.cells.allElementsBoundByIndex
        var lines = ["\(name) app=\(app.frame)"]
        for (index, cell) in cells.prefix(10).enumerated() {
            let identifiers = cell.descendants(matching: .any)
                .allElementsBoundByIndex
                .map(\.identifier)
                .filter { !$0.isEmpty }
            lines.append(
                "cell[\(index)] id=\(cell.identifier) frame=\(cell.frame) ids=\(identifiers.joined(separator: ","))",
            )
        }
        let text = lines.joined(separator: "\n")
        print("T4A_ANCHORS_BEGIN\n\(text)\nT4A_ANCHORS_END")
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func captureDiarySummaryVisual(_ name: String) {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else { return }
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The Diary top date control was not genuinely hittable for \(name).")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) {
                self.isDiarySummaryFrameInViewport()
            },
            "The Diary summary card was not visibly inside the app viewport for \(name).",
        )
        captureVisual(name)
    }

    private func uniqueNutritionOverviewLabel(_ identifier: String) throws -> String {
        let predicate = NSPredicate(format: "identifier ==[c] %@", identifier)
        let matches = app.descendants(matching: .any).matching(predicate)
            .allElementsBoundByIndex.filter(\.exists)
        XCTAssertFalse(matches.isEmpty, "\(identifier) is missing from the report.")
        let labels = Set(matches.compactMap { element -> String? in
            let raw = element.label.isEmpty ? (element.value as? String ?? "") : element.label
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        })
        XCTAssertEqual(labels.count, 1,
                       "\(identifier) has conflicting AX labels: \(labels).")
        let frames = matches.map(\.frame)
        let canonical = frames.first ?? .zero
        XCTAssertTrue(frames.allSatisfy { frame in
            abs(frame.origin.x - canonical.origin.x) < 1
                && abs(frame.origin.y - canonical.origin.y) < 1
                && abs(frame.width - canonical.width) < 1
                && abs(frame.height - canonical.height) < 1
        }, "\(identifier) AX aliases do not share one canonical rendered frame.")
        guard labels.count == 1, let label = labels.first else {
            throw HarnessError(description: "No unique label for \(identifier).")
        }
        return label
    }

    /// Geometry-only viewport gate: an offscreen AX Group keeps a nonzero frame,
    /// so require a real intersection with the app window and a meaningful
    /// visible slice of the summary card — never `isHittable` on the Group/Text.
    private func isDiarySummaryFrameInViewport() -> Bool {
        let summary = app.descendants(matching: .any)[Identifier.calories]
        guard summary.exists else { return false }
        let frame = summary.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        let visible = frame.intersection(app.frame)
        return visible.width >= min(frame.width, 100)
            && visible.height >= min(frame.height, 80)
    }

    private func captureNutritionReportVisual(_ name: String) {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else { return }
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) {
                self.app.descendants(matching: .any)["nutrition.coverage"].isHittable
            },
            "The Nutrition report coverage banner was not in view for \(name).",
        )
        captureVisual("\(name)-top")
        // Scroll into the nutrient sections so progress bars are in frame.
        app.swipeUp(velocity: .slow)
        _ = CalCoE2E.waitUntil(timeout: Timeout.short) {
            self.app.descendants(matching: .any)["nutrition.progress.FIBER_G"].exists
        }
        captureVisual("\(name)-progress")
    }

    private enum ScrollDirection {
        case upward
        case down
    }

    private struct HarnessError: Error, CustomStringConvertible {
        let description: String
    }

    private struct MockResponse {
        let status: Int
        let data: Data
        let setCookie: String?
    }

    private final class ResponseBox: @unchecked Sendable {
        var status = -1
        var data = Data()
        var error: Error?
        var setCookie: String?
    }

    private struct CalorieSummary {
        let logged: Int
        let remaining: Int
        let goal: Int
    }

    private struct FixtureLog: Decodable, Equatable {
        let id: String
        let date: String
        let mealSlot: String?
        let amount: String
        let unit: String

        enum CodingKeys: String, CodingKey {
            case id, date, amount, unit
            case mealSlot = "meal_slot"
        }
    }

    private struct FixtureStatePayload: Decodable {
        let today: String
        let logCount: Int
        let logPostAttempts: Int
        let logBatchPostCommits: Int
        let logBatchPostInFlight: Int
        let failBatchOnce: Bool
        let batchFailOnceArmed: Bool
        let logPostHold: Bool
        let fixtureEpoch: Int
        let logs: [FixtureLog]
        let typedGoalCalories: Int?
        let nutritionDetailsRequestedDates: [String]?
        let mealCount: Int?
        let mealCreateCount: Int?
        let mealUpdateCount: Int?
        let mealDeleteCount: Int?
        let mealDeleteAttempts: Int?
        let customFoodDeleteAttempts: Int?
        let logsGetAttempts: Int?
        let logsGetInFlight: Int?
        let logsGetHoldArmed: Bool?
        let logsGetCommits: Int?
        let logDeleteAttempts: Int?
        let failLogDeleteOnce: Bool?
        let logDeleteFailOnceArmed: Bool?
        let logPutAttempts: Int?
        let failLogPutOnce: Bool?
        let logPutFailOnceArmed: Bool?

        enum CodingKeys: String, CodingKey {
            case today, logs
            case typedGoalCalories = "goal_calories"
            case nutritionDetailsRequestedDates = "nutrition_details_requested_dates"
            case mealCount = "meal_count"
            case mealCreateCount = "meal_create_count"
            case mealUpdateCount = "meal_update_count"
            case mealDeleteCount = "meal_delete_count"
            case mealDeleteAttempts = "meal_delete_attempts"
            case customFoodDeleteAttempts = "custom_food_delete_attempts"
            case logsGetAttempts = "logs_get_attempts"
            case logsGetInFlight = "logs_get_in_flight"
            case logsGetHoldArmed = "logs_get_hold_armed"
            case logsGetCommits = "logs_get_commits"
            case logDeleteAttempts = "log_delete_attempts"
            case failLogDeleteOnce = "fail_log_delete_once"
            case logDeleteFailOnceArmed = "log_delete_fail_once_armed"
            case logPutAttempts = "log_put_attempts"
            case failLogPutOnce = "fail_log_put_once"
            case logPutFailOnceArmed = "log_put_fail_once_armed"
            case logCount = "log_count"
            case logPostAttempts = "log_post_attempts"
            case logBatchPostCommits = "log_batch_post_commits"
            case logBatchPostInFlight = "log_batch_post_in_flight"
            case failBatchOnce = "fail_batch_once"
            case batchFailOnceArmed = "batch_fail_once_armed"
            case logPostHold = "log_post_hold"
            case fixtureEpoch = "fixture_epoch"
        }
    }

    private struct FixtureState {
        let canonical: String
        let today: String
        let logCount: Int
        let logPostAttempts: Int
        let batchCommits: Int
        let batchInFlight: Int
        let failBatchOnce: Bool
        let batchFailOnceArmed: Bool
        let holdEnabled: Bool
        let epoch: Int
        let logs: [FixtureLog]
        let typedGoalCalories: Int?
        let nutritionDetailsRequestedDates: [String]?
        let mealCount: Int?
        let mealCreateCount: Int?
        let mealUpdateCount: Int?
        let mealDeleteCount: Int?
        let mealDeleteAttempts: Int?
        let customFoodDeleteAttempts: Int?
        let logsGetAttempts: Int?
        let logsGetInFlight: Int?
        let logsGetHoldArmed: Bool?
        let logsGetCommits: Int?
        let logDeleteAttempts: Int?
        let failLogDeleteOnce: Bool?
        let logDeleteFailOnceArmed: Bool?
        let logPutAttempts: Int?
        let failLogPutOnce: Bool?
        let logPutFailOnceArmed: Bool?
    }

    private struct FixtureHealth: Decodable {
        let fixture: String
        let capabilities: [String: Bool]
        let injectedTransientMessage: String

        enum CodingKeys: String, CodingKey {
            case fixture, capabilities
            case injectedTransientMessage = "injected_transient_message"
        }
    }

    // XCTest exposes suite setup only as an overridable class method.
    // swiftlint:disable:next static_over_final_class
    override class func setUp() {
        super.setUp()
        do {
            try requireMockFixture()
        } catch {
            XCTFail("Critical UI fixture preflight failed: \(error)")
        }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        _ = try Fixture.port()
        if let requested = ProcessInfo.processInfo.environment["CALCO_VISUAL_ORIENTATION"] {
            switch requested {
            case "portrait":
                XCUIDevice.shared.orientation = .portrait
            case "landscape":
                // Layout-only runs can isolate rotation from fixture
                // credential entry without changing the normal login path.
                XCUIDevice.shared.orientation =
                    ProcessInfo.processInfo.environment["CALCO_VISUAL_ROTATE_AFTER_LOGIN"] == "1"
                        ? .portrait : .landscapeLeft
            default:
                throw HarnessError(description:
                    "Unsupported CALCO_VISUAL_ORIENTATION '\(requested)': "
                        + "expected exactly 'portrait' or 'landscape'.")
            }
        }
    }

    override func tearDownWithError() throws {
        // Best effort: release a hold this test armed BEFORE terminating the
        // app so no request is left parked against the next test's fixture.
        if ownedBatchHold {
            try? mockRequest(method: "POST", path: "/__qa/log-post/release")
            ownedBatchHold = false
        }
        if ownedLogsGetHold {
            try? mockRequest(method: "POST", path: "/__qa/logs-get/release")
            ownedLogsGetHold = false
        }
        app = nil
    }

    func testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt() throws {
        try resetFixture()
        XCTAssertTrue(
            try launchFirstLogin(),
            "The first fixture login did not load the QA-gated native diary.",
        )

        let summary = try XCTUnwrap(readCalorieSummary(), "The calorie summary was not readable.")
        XCTAssertEqual(summary.logged, 0, "Today must start with 0 kcal logged.")
        XCTAssertEqual(summary.remaining, 2000, "Today must show 2000 kcal remaining.")
        XCTAssertEqual(summary.goal, 2000, "Today must show a 2000 kcal goal.")

        for (identifier, target) in [
            (Identifier.protein, 150),
            (Identifier.carbs, 250),
            (Identifier.fat, 70),
        ] {
            let macro = try XCTUnwrap(readMacroNumbers(identifier), "\(identifier) was not readable.")
            XCTAssertEqual(macro.current, 0, "\(identifier) must start at 0 g.")
            XCTAssertEqual(macro.target, target, "\(identifier) has the wrong macro target.")
        }

        for identifier in [
            Identifier.calories,
            Identifier.remaining,
            Identifier.progress,
            Identifier.protein,
            Identifier.carbs,
            Identifier.fat,
            Identifier.macroMode,
            Identifier.calendar,
            Identifier.previousDay,
            Identifier.nextDay,
            Identifier.nutrition,
            Identifier.menu,
            Identifier.latestBreakfast,
            Identifier.addFoodBreakfast,
        ] {
            XCTAssertTrue(
                app.descendants(matching: .any)[identifier].exists,
                "Stable control \(identifier) is missing from the native diary.",
            )
        }
        captureVisual("diary-today-initial")

        try requireLogsGetHoldCapability()
        let refreshBaseline = try fixtureState()
        let attemptsBase = try XCTUnwrap(refreshBaseline.logsGetAttempts,
                                         "The logs_get_attempts diagnostic is absent.")
        let commitsBase = try XCTUnwrap(refreshBaseline.logsGetCommits,
                                        "The logs_get_commits diagnostic is absent.")
        XCTAssertEqual(refreshBaseline.logsGetInFlight, 0,
                       "A logs GET was already parked before the gesture.")
        XCTAssertEqual(refreshBaseline.logsGetHoldArmed, false,
                       "The logs GET hold was already armed.")
        let calendarBefore = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertTrue(isTodaySelected(), "Today was not selected before pull refresh.")
        XCTAssertTrue(waitForDiarySummaryVisible(),
                      "The summary/counter band was not visible before pull refresh.")
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.calendar].isHittable,
                      "The top date control was not visible before pull refresh.")
        // The held GET cannot append the row; this UI absence is supplementary.
        XCTAssertFalse(app.descendants(matching: .any)["diary.log.refresh-log-1"].exists,
                       "The server-added refresh row appeared before pull refresh.")

        let arm = try mockRequest(
            method: "POST", path: "/__qa/logs-get/arm",
            json: ["log_date": refreshBaseline.today, "changed_row": true],
        )
        XCTAssertEqual(arm.status, 200, "The logs GET gate could not be armed.")
        ownedLogsGetHold = true
        let externalRelease = ProcessInfo.processInfo.environment["CALCO_REFRESH_EXTERNAL_RELEASE"] == "1"
        func parked(_ state: FixtureState) -> Bool {
            state.logsGetInFlight == 1 && state.logsGetAttempts == attemptsBase + 1
        }
        let heldLock = NSLock()
        var observedHeld: FixtureState?
        let proof = DispatchSemaphore(value: 0)
        let cancelLock = NSLock()
        var observerCancelled = false
        let releaseLock = NSLock()
        var holdReleased = false
        func releaseHeldIfNeeded() {
            releaseLock.lock()
            defer { releaseLock.unlock() }
            guard !holdReleased else { return }
            holdReleased = true
            if ownedLogsGetHold {
                try? mockRequest(method: "POST", path: "/__qa/logs-get/release")
                ownedLogsGetHold = false
            }
        }
        defer {
            cancelLock.lock(); observerCancelled = true; cancelLock.unlock()
            releaseHeldIfNeeded()
        }
        DispatchQueue(label: "calco.refresh.fixture.observer").async {
            let deadline = Date().addingTimeInterval(14)
            while Date() < deadline {
                cancelLock.lock(); let stop = observerCancelled; cancelLock.unlock()
                if stop {
                    break
                }
                if let state = self.fixtureStateBackground(), parked(state) {
                    heldLock.lock(); observedHeld = state; heldLock.unlock()
                    // Release as soon as the definitely parked GET is observed so
                    // the fixture's bounded hold cannot expire before release.
                    if !externalRelease {
                        releaseHeldIfNeeded()
                    }
                    proof.signal()
                    return
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            proof.signal()
        }

        let container = try XCTUnwrap(scrollContainer(marker: Identifier.calories))
        let caloriesNode = app.descendants(matching: .any)[Identifier.calories]
        XCTAssertTrue(caloriesNode.exists, "The summary node for the pull anchor is missing.")
        let containerFrame = container.frame
        let tabLeaves = canonicalTabElements(Identifier.diaryTab)
        XCTAssertEqual(tabLeaves.count, 1,
                       "Expected one unique Diary tab leaf for gesture geometry.")
        let tabFrame = tabLeaves.count == 1 ? tabLeaves[0].frame : .zero
        let visibleFrame = containerFrame.intersection(app.frame)
        let startY = caloriesNode.frame.midY
        let safeBottom = tabFrame.minY > startY + 120
            ? tabFrame.minY - 8
            : visibleFrame.maxY - 8
        let endY = min(safeBottom, visibleFrame.maxY - 8)
        XCTAssertTrue(endY > startY && endY - startY >= 120,
                      "Insufficient real vertical travel for a native pull gesture: "
                          + "start=\(startY), end=\(endY), visible=\(visibleFrame), tab=\(tabFrame).")
        let start = caloriesNode.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let endDy = max(0, min(1, (endY - containerFrame.minY) / max(1, containerFrame.height)))
        let end = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endDy))
        // No public semantic API invokes SwiftUI's native .refreshable; this
        // single coordinate gesture is the smallest equivalent proof.
        start.press(forDuration: 0.05, thenDragTo: end,
                    withVelocity: .slow, thenHoldForDuration: 1.0)

        let observed = proof.wait(timeout: .now() + 12) == .success
        heldLock.lock(); let heldSnapshot = observedHeld; heldLock.unlock()
        let held = try XCTUnwrap(heldSnapshot,
                                 "The background observer never captured the held logs GET state.")
        XCTAssertTrue(observed && parked(held),
                      "The recorded held state is not exactly one parked authoritative logs GET.")
        XCTAssertEqual(held.logsGetCommits, commitsBase,
                       "The held GET committed before release.")
        XCTAssertEqual(held.logPostAttempts, refreshBaseline.logPostAttempts,
                       "Pull refresh wrote a log while held.")
        XCTAssertEqual(held.batchCommits, refreshBaseline.batchCommits,
                       "Pull refresh committed a batch while held.")
        XCTAssertEqual(held.mealCreateCount, refreshBaseline.mealCreateCount,
                       "Pull refresh wrote meal metadata while held.")
        XCTAssertEqual(held.logCount, refreshBaseline.logCount,
                       "Pull refresh changed logs while held.")
        XCTAssertEqual(held.today, refreshBaseline.today,
                       "Pull refresh changed the fixture today.")

        if externalRelease {
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short, condition: {
                self.fixtureStateBackground()?.logsGetInFlight == 0
            }), "The external runner did not release the held logs GET.")
            releaseHeldIfNeeded()
        } else {
            releaseHeldIfNeeded()
            XCTAssertTrue(
                CalCoE2E.waitUntil(timeout: Timeout.short) {
                    self.fixtureStateBackground()?.logsGetInFlight == 0
                },
                "The held logs GET did not settle after release.",
            )
        }
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label,
                       calendarBefore, "Pull refresh changed the selected day.")
        let releasedSummaryNode = app.descendants(matching: .any)[Identifier.calories]
        let releasedSummaryShown = releasedSummaryNode.exists
            ? releasedSummaryNode.frame.intersection(app.frame)
            : .zero
        XCTAssertTrue(releasedSummaryNode.exists && releasedSummaryShown.width > 0
            && releasedSummaryShown.height > 0,
            "The diary summary is not visible immediately after release.")

        var refreshRowVisible = CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.diaryRefreshRowVisible()
        }
        // Reveal the server-added row only by scrolling away from the
        // refresh edge. Scrolling down can trigger another pull refresh.
        if !refreshRowVisible {
            for _ in 0 ..< 8 {
                if let container = scrollContainer(marker: Identifier.calories) {
                    container.swipeUp()
                }
                if diaryRefreshRowVisible() {
                    refreshRowVisible = true
                    break
                }
            }
        }

        XCTAssertTrue(refreshRowVisible,
                      "The server-added refresh row did not become visible after release. "
                          + "fixture=\(String(describing: fixtureStateBackground()))")
        XCTAssertTrue(diaryRefreshRowVisible(),
                      "The server-added refresh row is not truly visible after release.")
        XCTAssertTrue(app.descendants(matching: .any)["diary.log.refresh-log-1"].label
            .localizedCaseInsensitiveContains("Native QA Refresh Row"),
            "The visible refresh row is not the server-added row.")
        let settled = try fixtureState()
        XCTAssertEqual(settled.logsGetAttempts, attemptsBase + 1,
                       "Pull refresh did not issue exactly one authoritative logs GET.")
        XCTAssertEqual(settled.logsGetCommits, commitsBase + 1,
                       "The held GET did not commit exactly once after release.")
        XCTAssertEqual(settled.logsGetInFlight, 0, "A logs GET is still parked.")
        XCTAssertEqual(settled.logPostAttempts, refreshBaseline.logPostAttempts,
                       "Pull refresh wrote a log after release.")
        XCTAssertEqual(settled.batchCommits, refreshBaseline.batchCommits,
                       "Pull refresh committed a batch after release.")
        XCTAssertEqual(settled.logCount, refreshBaseline.logCount,
                       "The response-only refresh row must not be persisted.")
    }

    func testNativeDiaryLatestBreakfastSubmitHoldsThenCommitsExactBatch() throws {
        try requireBatchWriteCapabilities()
        try resetFixture(holdBatchPost: true)
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")

        let before = try fixtureState()
        XCTAssertEqual(before.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(before.logPostAttempts, 0, "The fixture already saw a write.")
        XCTAssertEqual(before.batchCommits, 0, "The fixture already committed a batch.")
        XCTAssertEqual(before.batchInFlight, 0, "The fixture already has a parked POST.")

        try openLatestBreakfastReview()
        assertHistoricalReviewItems()
        XCTAssertEqual(
            try fixtureState().canonical, before.canonical,
            "Opening the review wrote to the fixture.",
        )
        captureVisual("diary-review-breakfast-items")

        XCTAssertTrue(submitLatest(), "The review Log all button is not reachable.")
        XCTAssertTrue(
            waitForFixtureState { $0.batchInFlight == 1 },
            "The batch POST never parked on the fixture gate.",
        )
        XCTAssertTrue(waitForSubmitBusy(), "Both review buttons stayed enabled while busy.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.latestReview].exists,
            "The review sheet closed before the write completed.",
        )
        assertHistoricalReviewItems()

        let parked = try fixtureState()
        XCTAssertEqual(parked.logPostAttempts, 1, "The batch must count as one attempt.")
        XCTAssertEqual(parked.batchCommits, 0, "No batch may commit while parked.")
        XCTAssertEqual(parked.logCount, 8, "No log may be appended before release.")
        XCTAssertEqual(parked.batchInFlight, 1, "The parked request was not registered.")

        let release = try mockRequest(method: "POST", path: "/__qa/log-post/release")
        XCTAssertEqual(release.status, 200, "The fixture gate could not be released.")

        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.latestReview].exists
            },
            "The review sheet did not dismiss after the batch committed.",
        )
        XCTAssertTrue(
            waitForFixtureState {
                $0.batchCommits == 1 && $0.batchInFlight == 0
                    && $0.logPostAttempts == 1 && $0.logCount == 10
            },
            "The fixture did not settle at one commit and ten logs.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 200, remaining: 1800, goal: 2000),
            "The reconciled summary is not 200 / 1800 / 2000.",
        )
        assertExactMacroTotals(protein: 2, carbs: 40, fat: 1)
        try assertCreatedBatchLogs(fixtureState(), day: before.today)
        captureDiarySummaryVisual("diary-today-after-batch-commit")
    }

    func testNativeDiaryLatestBreakfastFailOnceThenExplicitRetryCommits() throws {
        try requireBatchWriteCapabilities()
        let expectedMessage = try injectedTransientMessage()
        try resetFixture(failBatchOnce: true)
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")

        let before = try fixtureState()
        XCTAssertEqual(before.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(before.logPostAttempts, 0, "The fixture already saw a write.")

        try openLatestBreakfastReview()
        assertHistoricalReviewItems()

        XCTAssertTrue(submitLatest(), "The review Log all button is not reachable.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.sheetLatestError]
                .waitForExistence(timeout: Timeout.normal),
            "The failed batch did not surface the review error.",
        )
        let message = try XCTUnwrap(readSheetError(), "The review error has no text.")
        XCTAssertFalse(message.isEmpty, "The review error text is empty.")
        XCTAssertEqual(
            message, expectedMessage,
            "A 503 must surface the API/LogSubmissionService mapped message.",
        )
        XCTAssertTrue(waitForSubmitEnabled(), "The review stayed busy after the failure.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.latestReview].exists,
            "The failed review was discarded; explicit retry is impossible.",
        )
        assertHistoricalReviewItems()

        let failed = try fixtureState()
        XCTAssertEqual(failed.logPostAttempts, 1, "A single tap made more than one POST.")
        XCTAssertEqual(failed.batchCommits, 0, "The failed batch committed logs.")
        XCTAssertEqual(failed.logCount, 8, "The failed batch appended logs.")
        XCTAssertFalse(failed.batchFailOnceArmed, "The fail-once arm was not consumed.")
        captureVisual("diary-review-error")

        XCTAssertTrue(submitLatest(), "The explicit retry button is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.latestReview].exists
            },
            "The review sheet did not dismiss after the explicit retry.",
        )
        XCTAssertTrue(
            waitForFixtureState {
                $0.batchCommits == 1 && $0.logPostAttempts == 2 && $0.logCount == 10
            },
            "The retry did not commit exactly one batch of two logs.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 200, remaining: 1800, goal: 2000),
            "The retried summary is not 200 / 1800 / 2000.",
        )
        assertExactMacroTotals(protein: 2, carbs: 40, fat: 1)
        try assertCreatedBatchLogs(fixtureState(), day: before.today)
    }

    func testNativeDiarySettingsGoalWritebackUpdatesTodayWithoutFetch() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "The native screen marker is missing; the QA host is not active.",
        )
        let baselineState = try fixtureState()
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(baselineState.logsGetCommits), 1,
                                    "No initial logs GET was counted.")
        let stateBefore = baselineState
        XCTAssertEqual(stateBefore.typedGoalCalories, 2000, "The fixture default goal must stay 2000.")

        openGoalsFromDiary()
        let caloriesField = app.textFields.matching(
            NSPredicate(format: "identifier ==[c] %@", Identifier.settingsCalories),
        ).firstMatch
        XCTAssertTrue(
            caloriesField.waitForExistence(timeout: Timeout.normal),
            "settings.goals.calories is missing.",
        )
        // Macros stay at the loaded 150/250/70; 2230 is the only valid calorie
        // value for that formula, so validation is exercised, not bypassed.
        XCTAssertEqual(goalFieldValue(Identifier.settingsProtein), "150")
        XCTAssertEqual(goalFieldValue(Identifier.settingsCarbs), "250")
        XCTAssertEqual(goalFieldValue(Identifier.settingsFat), "70")
        XCTAssertTrue(
            replaceGoalField(Identifier.settingsCalories, with: "2230"),
            "The exact 2230 calorie draft was not typed.",
        )
        captureVisual("settings-goals-2230")

        let save = app.buttons[Identifier.settingsSave]
        XCTAssertTrue(save.waitForExistence(timeout: Timeout.normal), "settings.goals.save is missing.")
        XCTAssertEqual(save.label, "Save",
                       "settings.goals.save must drop the noun.")
        XCTAssertTrue(save.isEnabled, "Save is disabled for a valid 2230 goal.")
        save.tap()
        waitForSettingsSaveReturn()
        XCTAssertTrue(
            waitForFixtureState(timeout: Timeout.long) { $0.typedGoalCalories == 2230 },
            "The fixture did not persist goal_calories 2230.",
        )

        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsRoot].exists
            },
            "Settings root remained visible on Diary.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2230, goal: 2230),
            "Today did not settle at 0 logged / 2230 remaining / 2230 goal.",
        )
        assertExactMacroTotals(protein: 0, carbs: 0, fat: 0)
        let afterSaveState = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterSaveState.logsGetCommits),
                       try XCTUnwrap(baselineState.logsGetCommits),
                       "The local goal save must not fetch.")
        let stateAfterSave = afterSaveState
        XCTAssertEqual(stateAfterSave.typedGoalCalories, 2230)
        XCTAssertEqual(stateAfterSave.logCount, stateBefore.logCount, "Goal save appended logs.")
        XCTAssertEqual(
            stateAfterSave.logPostAttempts, stateBefore.logPostAttempts,
            "Goal save posted logs.",
        )

        let beforePreviousState = try fixtureState()
        XCTAssertTrue(
            swipeDiaryHeader(toNextDay: false),
            "The Diary header was not hittable for the previous-day swipe.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "Swiping to the historical day did not keep its 2000 goal.",
        )
        captureVisual("diary-history-goal-2000")
        let afterPreviousState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(afterPreviousState.logsGetAttempts),
            try XCTUnwrap(beforePreviousState.logsGetAttempts) + 1,
            "Previous Day did not issue a real logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(afterPreviousState.logsGetCommits),
            try XCTUnwrap(beforePreviousState.logsGetCommits) + 1,
            "Previous Day did not complete a real logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(afterPreviousState.logsGetInFlight), 0,
            "A logs GET is still parked after Previous Day.",
        )
        let beforeNextState = afterPreviousState
        XCTAssertTrue(
            swipeDiaryHeader(toNextDay: true),
            "The Diary header was not hittable for the next-day swipe.",
        )
        XCTAssertTrue(
            try waitForSummaryAndCommit(
                logged: 0, remaining: 2230, goal: 2230,
                baselineCommits: XCTUnwrap(beforeNextState.logsGetCommits),
            ),
            "Swiping back to Today did not show the saved 2230 goal and commit its read.",
        )
        captureVisual("diary-today-goal-2230")
        let afterNextState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(afterNextState.logsGetAttempts),
            try XCTUnwrap(beforeNextState.logsGetAttempts) + 1,
            "Next Day did not issue a real logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(afterNextState.logsGetCommits),
            try XCTUnwrap(beforeNextState.logsGetCommits) + 1,
            "Next Day did not complete a real logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(afterNextState.logsGetInFlight), 0,
            "A logs GET is still parked after Next Day.",
        )
    }

    func testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections() throws {
        try resetFixture()
        let initial = try fixtureState()
        XCTAssertEqual(initial.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(initial.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "The native screen marker is missing; the QA host is not active.",
        )

        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not settle at 800/1200/2000.",
        )

        XCTAssertTrue(app.descendants(matching: .any)["diary.section.breakfast"].exists,
                      "The Breakfast hero is missing on history.")
        XCTAssertEqual(
            app.staticTexts["diary.section.macros.breakfast"].label,
            heroMacroLabel(protein: "2", carbs: "40", fat: "1"),
            "The Breakfast macro line is wrong on history.",
        )
        XCTAssertFalse(app.buttons["Breakfast"].exists,
                       "The Breakfast hero must not be a Button.")

        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.macroMode]
                .waitForExistence(timeout: Timeout.normal),
            "Macro mode toggle is missing.",
        )
        XCTAssertTrue(setMacroMode("Percent"), "The Percent mode was not selectable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { self.assertMacroModePercent() },
            "Macro mode did not switch to Percent.",
        )
        let expectedBreakfastPercent = heroMacroPercentLabel(protein: "1%", carbs: "16%", fat: "1%")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) {
                self.app.staticTexts["diary.section.macros.breakfast"].label == expectedBreakfastPercent
            },
            "The Breakfast macro line did not switch to section percentages.",
        )

        let baselineState = try fixtureState()

        openSlotsFromDiary()

        setSlotToggle(Identifier.settingsBreakfast, on: false)
        setSlotToggle(Identifier.settingsLunch, on: false)
        setSlotToggle(Identifier.settingsDinner, on: true)
        setSlotToggle(Identifier.settingsSnack, on: true)
        setSlotToggle(Identifier.settingsLateNightSnack, on: true)
        captureVisual("settings-meal-slots")

        let save = app.buttons[Identifier.settingsSlotsSave]
        XCTAssertTrue(save.waitForExistence(timeout: Timeout.normal), "settings.slots.save is missing.")
        XCTAssertEqual(save.label, "Save",
                       "settings.slots.save must drop the noun.")
        XCTAssertTrue(save.isEnabled, "Save is disabled for a valid preference draft.")
        save.tap()
        waitForSettingsSaveReturn()

        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsRoot].exists
            },
            "Settings root remained visible on Diary.",
        )

        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical summary changed after the preference save.",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { self.assertMacroModePercent() },
            "Macro mode did not survive on history.",
        )
        captureVisual("diary-history-percent")
        let afterSaveState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(afterSaveState.logsGetCommits),
            try XCTUnwrap(baselineState.logsGetCommits),
            "The save must not issue a diary GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(afterSaveState.logsGetInFlight), 0,
            "A logs GET is still parked after the preference save.",
        )
        XCTAssertEqual(
            collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs),
            "The historical log rows were not all retained.",
        )
        XCTAssertTrue(
            revealDiaryTopControl(Identifier.calendar), "The historical date control is unreachable.",
        )
        for identifier in [
            "diary.log.hist-log-001", Identifier.addFoodBreakfast,
            "diary.log.hist-log-003", Identifier.addFoodLunch,
        ] {
            guard let control = scrollToElement(
                identifier, marker: Identifier.calories, direction: .upward,
            ) else {
                XCTFail("The retained historical control \(identifier) was hidden.")
                return
            }
            XCTAssertTrue(control.isHittable, "The retained historical control is not reachable.")
        }

        XCTAssertTrue(revealDiaryTopControl(Identifier.nextDay), "Next Day could not be revealed.")
        XCTAssertTrue(tap(Identifier.nextDay), "Next Day is not reachable.")
        XCTAssertTrue(
            try waitForSummaryAndCommit(
                logged: 0, remaining: 2000, goal: 2000,
                baselineCommits: XCTUnwrap(afterSaveState.logsGetCommits),
            ),
            "Today did not settle at 0/2000/2000 after the read committed.",
        )
        XCTAssertFalse(app.descendants(matching: .any)["diary.section.breakfast"].exists,
                       "Disabled empty Breakfast must have no Today section.")
        XCTAssertFalse(app.descendants(matching: .any)["diary.section.lunch"].exists,
                       "Disabled empty Lunch must have no Today section.")
        XCTAssertTrue(app.descendants(matching: .any)["diary.section.dinner"].exists,
                      "Enabled empty Dinner keeps its hero.")
        XCTAssertFalse(app.descendants(matching: .any)["diary.section.macros.dinner"].exists,
                       "An empty enabled section must hide the macro line.")
        XCTAssertFalse(app.buttons["Dinner"].exists,
                       "An empty hero must not become a Button.")
        let afterNextState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(afterNextState.logsGetCommits),
            try XCTUnwrap(afterSaveState.logsGetCommits) + 1,
            "Today did not complete a real logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(afterNextState.logsGetInFlight), 0,
            "A logs GET is still parked after Next Day.",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { self.assertMacroModePercent() },
            "Macro mode did not survive on Today.",
        )
        XCTAssertTrue(
            assertDisabledEmptySectionsAbsentOnToday(),
            "A disabled empty breakfast/lunch section was rendered on Today.",
        )
        captureVisual("diary-today-slots-hidden")

        openSlotsFromDiary()
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsBreakfast), false, "Breakfast did not persist OFF.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsLunch), false, "Lunch did not persist OFF.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsDinner), true, "Dinner did not persist ON.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsSnack), true, "Snack did not persist ON.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsLateNightSnack), true, "Late-night did not persist ON.")

        try backToSettingsRoot()
        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsRoot].exists
            },
            "Settings root remained visible after the persistence check.",
        )
        let afterReturnState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(afterReturnState.logsGetCommits),
            try XCTUnwrap(afterNextState.logsGetCommits),
            "Returning from Settings fetched the diary.",
        )
        XCTAssertEqual(
            try XCTUnwrap(afterReturnState.logsGetInFlight), 0,
            "A logs GET is still parked after returning from Settings.",
        )

        let final = try fixtureState()
        XCTAssertEqual(final.logCount, initial.logCount)
        XCTAssertEqual(final.logPostAttempts, initial.logPostAttempts)
        XCTAssertEqual(final.logs.map(\.id), initial.logs.map(\.id))
    }

    private func historicalDayDate(fromFixtureToday fixtureToday: String) -> Date {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.timeZone = .current
        parser.dateFormat = "yyyy-MM-dd"
        guard !fixtureToday.isEmpty, let anchor = parser.date(from: fixtureToday) else {
            return Date()
        }
        return Calendar.current.date(byAdding: .day, value: -1, to: anchor) ?? anchor
    }

    private func diaryRefreshRowVisible() -> Bool {
        let row = app.descendants(matching: .any)["diary.log.refresh-log-1"]
        guard row.exists else { return false }
        let shown = row.frame.intersection(app.frame)
        return shown.width > 0 && shown.height > 0 && row.isHittable
    }

    private func waitForDiarySummaryVisible() -> Bool {
        if isDiarySummaryFrameInViewport() {
            return true
        }
        guard let container = scrollContainer(marker: Identifier.calories) else {
            return CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.isDiarySummaryFrameInViewport()
            }
        }
        for _ in 0 ..< 8 {
            container.swipeDown()
            if isDiarySummaryFrameInViewport() {
                return true
            }
        }
        return CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.isDiarySummaryFrameInViewport()
        }
    }

    func testNativeDiaryRecentOpensPortionSheetShortcutReturnsToHistoricalDayWithOneWriteAndRead() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")

        let preNavigationState = try fixtureState()
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            try waitForSummaryAndCommit(
                logged: 800, remaining: 1200, goal: 2000,
                baselineCommits: XCTUnwrap(preNavigationState.logsGetCommits),
            ),
            "The historical day did not settle at 800 logged / 1200 remaining.",
        )
        let navigationState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetAttempts), try XCTUnwrap(preNavigationState.logsGetAttempts) + 1,
            "Previous Day did not issue exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetCommits), try XCTUnwrap(preNavigationState.logsGetCommits) + 1,
            "Previous Day did not complete exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetInFlight), 0,
            "A logs GET is still parked after Previous Day.",
        )

        let preWriteState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(preWriteState.logsGetCommits), try XCTUnwrap(navigationState.logsGetCommits),
            "An unexpected logs GET settled before logging the recent.",
        )

        let historicalDate = historicalDayDate(fromFixtureToday: baseline.today)
        let historicalDay = Self.isoDay(historicalDate)

        guard let addFood = scrollToElement(
            Identifier.addFoodBreakfast,
            marker: Identifier.calories,
            direction: .upward,
        ) else {
            XCTFail("The historical Breakfast Add food control is not reachable.")
            return
        }
        addFood.tap()

        let context = app.descendants(matching: .any)["search.loggingContext"]
        XCTAssertTrue(
            context.waitForExistence(timeout: Timeout.long),
            "Add food did not open the shared Search screen.",
        )
        let components = Calendar.current.dateComponents([.year, .month, .day], from: historicalDate)
        var displayCalendar = Calendar(identifier: .gregorian)
        displayCalendar.locale = .current
        guard let displayDate = displayCalendar.date(from: DateComponents(
            year: components.year,
            month: components.month,
            day: components.day,
        )) else {
            XCTFail("Could not build the expected diary display date")
            return
        }
        let expectedContextDate = displayDate.formatted(
            Date.FormatStyle()
                .weekday(.wide)
                .month(.wide)
                .day(.defaultDigits)
                .locale(.current),
        )
        XCTAssertTrue(
            context.label.localizedCaseInsensitiveContains(expectedContextDate),
            "The Search logging context did not carry the captured historical date: "
                + "\(context.label), expected \(expectedContextDate)",
        )
        XCTAssertTrue(context.label.localizedCaseInsensitiveContains("Breakfast"),
                      "The Search context did not retain the Breakfast slot.")
        captureVisual("search-logging-context")

        let created = try logRecentAppleUsing50gShortcut()
        XCTAssertFalse(
            app.descendants(matching: .any)["search.loggingContext"].exists,
            "Successful Add food did not return to the Diary root.",
        )
        let row = app.descendants(matching: .any)["diary.log.\(created.id)"]
        XCTAssertTrue(row.waitForExistence(timeout: Timeout.long),
                      "The recent portion-sheet log is not visible on the historical Diary.")
        XCTAssertTrue(row.isHittable, "The recent logged row is not visible before scrolling.")
        XCTAssertEqual(created.date, historicalDay, "The write lost the captured historical date.")
        XCTAssertEqual(created.mealSlot, "breakfast", "The write lost the captured meal slot.")
        XCTAssertEqual(created.amount, "50", "The explicit portion shortcut did not select 50 g.")
        XCTAssertEqual(created.unit, "g")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts + 1)
        XCTAssertEqual(try fixtureState().logCount, baseline.logCount + 1)
        XCTAssertTrue(
            waitForSummary(logged: 850, remaining: 1150, goal: 2000),
            "The historical summary did not include the new 50 kcal portion.",
        )
        captureDiarySummaryVisual("diary-history-after-recent-log")
        let after = try fixtureState()
        XCTAssertEqual(
            after.logPostAttempts, baseline.logPostAttempts + 1,
            "Logging one recent portion must issue exactly one POST.",
        )
        XCTAssertEqual(after.logCount, baseline.logCount + 1, "Logging one recent must create exactly one row.")
        XCTAssertTrue(after.logs.contains { $0.id == created.id })
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                guard let state = try? self.fixtureState() else { return false }
                return state.logsGetCommits == preWriteState.logsGetCommits.map { $0 + 1 }
                    && state.logsGetInFlight == 0
            },
            "The visible portion mutation did not complete one authoritative logs GET.",
        )
        let postWriteState = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(postWriteState.logsGetAttempts), try XCTUnwrap(preWriteState.logsGetAttempts) + 1)
        XCTAssertEqual(try XCTUnwrap(postWriteState.logsGetCommits), try XCTUnwrap(preWriteState.logsGetCommits) + 1)
        XCTAssertEqual(
            try XCTUnwrap(postWriteState.logsGetInFlight), 0,
            "A logs GET is still parked after the recent portion was logged.",
        )
    }

    func testNativeDiaryEditorSaveFreshRecentLoggedRowAppliesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let seed = try fixtureState()
        XCTAssertEqual(seed.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(seed.logPostAttempts, 0, "The fixture already saw a log write.")

        let created = try logRecentHistoricalBreakfastApple(baseline: seed)
        XCTAssertTrue(
            created.id.contains("new-log-"),
            "The recent portion-sheet path did not create a fresh row.",
        )

        let preSaveState = try fixtureState()

        let row = app.descendants(matching: .any)["diary.log.\(created.id)"]
        guard scrollToElement(
            "diary.log.\(created.id)",
            marker: Identifier.calories,
            direction: .upward,
        ) != nil else {
            XCTFail("The fresh recent portion-sheet row is not visible on the diary.")
            return
        }
        XCTAssertTrue(row.exists, "The fresh row lost its stable AX identity.")
        row.tap()

        let amount = app.descendants(matching: .textField)["diary.editor.amount"]
        XCTAssertTrue(
            amount.waitForExistence(timeout: Timeout.long),
            "The legacy editor amount field did not open.",
        )
        XCTAssertTrue(
            amount.label.localizedCaseInsensitiveContains("Amount"),
            "The amount field lost its AX label.",
        )
        XCTAssertTrue(replaceAmount(with: "250"), "Could not set the editor amount to 250.")
        try tapFanoutButton("diary.editor.back")
        let discardDialog = app.buttons["diary.editor.discard.confirm"]
        XCTAssertTrue(discardDialog.waitForExistence(timeout: Timeout.normal),
                      "The dirty editor did not present its discard guard.")
        let cancelDiscard = app.buttons["Cancel"]
        if cancelDiscard.waitForExistence(timeout: Timeout.short) {
            cancelDiscard.tap()
        } else {
            let popoverDismissRegion = app.otherElements["PopoverDismissRegion"]
            XCTAssertTrue(popoverDismissRegion.waitForExistence(timeout: Timeout.normal),
                          "The dirty editor discard popover has no dismissal region.")
            popoverDismissRegion.tap()
        }
        XCTAssertTrue(amount.exists, "Cancel dismissed the dirty editor.")
        XCTAssertEqual(amount.value as? String, "250", "Cancel did not preserve the edited amount.")
        XCTAssertTrue(replaceAmount(with: "200"), "Could not restore the save amount to 200.")
        captureVisual("diary-editor-amount-200")

        let keyboardDone = app.buttons["diary.editor.keyboardDone"]
        XCTAssertTrue(keyboardDone.waitForExistence(timeout: Timeout.normal),
                      "The log editor keyboard Done control is missing.")
        keyboardDone.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.keyboards.firstMatch.exists
        }, "The log editor keyboard did not dismiss before the one-Save check.")
        XCTAssertEqual(
            app.buttons.matching(identifier: "diary.editor.save")
                .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count,
            1,
            "The log editor must show exactly one Save control without the keyboard.",
        )

        let saveButtons = app.buttons.matching(
            NSPredicate(format: "identifier ==[c] %@", "diary.editor.save"),
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                saveButtons.allElementsBoundByIndex.contains {
                    $0.exists && $0.isHittable && $0.isEnabled
                        && $0.label.localizedCaseInsensitiveContains("Save")
                }
            },
            "The editor Save control is not reachable by label.",
        )

        amount.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.app.keyboards.firstMatch.exists
        }, "The amount field did not regain the keyboard before the focused save.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                saveButtons.allElementsBoundByIndex.contains {
                    $0.exists && $0.isHittable && $0.isEnabled
                        && $0.label.localizedCaseInsensitiveContains("Save")
                }
            },
            "The toolbar Save is not reachable while the amount field is focused.",
        )
        try tapFanoutButton("diary.editor.save")

        XCTAssertTrue(
            waitForSummary(logged: 1000, remaining: 1000, goal: 2000),
            "The saved row did not reconcile to 1000 / 1000 / 2000.",
        )
        captureDiarySummaryVisual("diary-today-after-editor-save")
        let after = try fixtureState()
        XCTAssertEqual(
            after.logPostAttempts, seed.logPostAttempts + 1,
            "Editing must not add a POST.",
        )
        XCTAssertEqual(after.logCount, seed.logCount + 1, "Editing must not add a row.")
        guard let savedRow = after.logs.first(where: { $0.id == created.id }) else {
            XCTFail("The edited row lost its original server ID.")
            return
        }
        XCTAssertEqual(savedRow.amount, "200", "The PUT did not persist the new amount.")
        XCTAssertEqual(savedRow.date, created.date, "The PUT changed the captured date.")

        XCTAssertTrue(
            waitForDiarySummaryVisible(),
            "The summary did not return into view after Save.",
        )

        let postSaveState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(postSaveState.logsGetAttempts), try XCTUnwrap(preSaveState.logsGetAttempts) + 1,
            "The store-backed editor must trigger exactly one logs GET after Save.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postSaveState.logsGetCommits), try XCTUnwrap(preSaveState.logsGetCommits) + 1,
            "The store-backed editor must complete exactly one logs GET after Save.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postSaveState.logsGetInFlight), 0,
            "A logs GET is still parked after Save.",
        )
    }

    func testNativeDiaryEditorDeleteHistoricalRowAppliesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let seed = try fixtureState()
        XCTAssertEqual(seed.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(seed.logPostAttempts, 0, "The fixture already saw a log write.")

        let preNavigationState = try fixtureState()
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            try waitForSummaryAndCommit(
                logged: 800, remaining: 1200, goal: 2000,
                baselineCommits: XCTUnwrap(preNavigationState.logsGetCommits),
            ),
            "The historical day did not settle at 800 / 1200 / 2000.",
        )
        let navigationState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetAttempts), try XCTUnwrap(preNavigationState.logsGetAttempts) + 1,
            "Previous Day did not issue exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetCommits), try XCTUnwrap(preNavigationState.logsGetCommits) + 1,
            "Previous Day did not complete exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetInFlight), 0,
            "A logs GET is still parked after Previous Day.",
        )

        let preDeleteState = try fixtureState()

        let rowID = "diary.log.hist-log-001"
        guard scrollToElement(
            rowID, marker: Identifier.calories, direction: .upward,
        ) != nil else {
            XCTFail("The historical row hist-log-001 is not visible.")
            return
        }
        app.descendants(matching: .any)[rowID].tap()

        let amount = app.textFields["diary.editor.amount"]
        XCTAssertTrue(
            amount.waitForExistence(timeout: Timeout.long),
            "The editor amount field did not open for the historical row.",
        )
        XCTAssertEqual(
            (amount.value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            "100",
            "The historical row's amount was expected to remain 100 before Delete.",
        )
        captureVisual("diary-editor-history")

        XCTAssertEqual(
            app.buttons.matching(identifier: "diary.editor.save")
                .allElementsBoundByIndex.filter(\.exists).count,
            1,
            "The log editor must show exactly one Save control.",
        )

        guard let editorList = editorCollectionView() else {
            XCTFail("The editor CollectionView is not uniquely reachable; cannot reveal Delete.")
            return
        }
        guard let delete = revealEditorDeleteButton(in: editorList) else {
            XCTFail("The typed editor Delete button did not become present and hittable.")
            return
        }
        XCTAssertEqual(
            hittableCount("diary.editor.delete"), 1,
            "The log editor must show exactly one Delete row.",
        )
        captureVisual("diary-editor-delete-row")
        XCTAssertEqual(
            delete.label, "Delete",
            "The editor Delete button label is not the exact English Delete string.",
        )
        delete.tap()

        guard let confirm = uniqueDeleteConfirmationButton() else {
            XCTFail("The unique destructive Delete confirmation leaf was not found in the presentation.")
            return
        }
        XCTAssertTrue(
            confirm.waitForExistence(timeout: Timeout.normal),
            "The destructive Delete confirmation did not appear.",
        )
        XCTAssertTrue(
            confirm.isHittable,
            "The destructive Delete confirmation leaf is not hittable.",
        )
        XCTAssertTrue(
            confirm.label.localizedCaseInsensitiveContains("Delete"),
            "The confirm action lost its AX label: \(confirm.label)",
        )
        confirm.tap()

        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                !self.app.descendants(matching: .any)[rowID].exists
            },
            "The deleted row is still visible.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 700, remaining: 1300, goal: 2000),
            "The historical day did not settle at 700 / 1300 / 2000.",
        )
        XCTAssertTrue(
            waitForFixtureState { $0.logCount == 7 && !$0.logs.contains { $0.id == "hist-log-001" } },
            "The fixture still contains the deleted row.",
        )
        XCTAssertEqual(
            try fixtureState().logPostAttempts, seed.logPostAttempts,
            "A delete must not issue a POST.",
        )

        XCTAssertTrue(
            waitForDiarySummaryVisible(),
            "The summary did not return into view after Delete.",
        )

        let postDeleteState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(postDeleteState.logsGetAttempts), try XCTUnwrap(preDeleteState.logsGetAttempts) + 1,
            "Delete must trigger exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postDeleteState.logsGetCommits), try XCTUnwrap(preDeleteState.logsGetCommits) + 1,
            "Delete must complete exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postDeleteState.logsGetInFlight), 0,
            "A logs GET is still parked after Delete.",
        )
    }

    private func logRecentHistoricalBreakfastApple(baseline: FixtureState) throws -> FixtureLog {
        let beforePreviousState = try fixtureState()
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not settle at 800 / 1200 / 2000.",
        )
        let navigationState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetAttempts),
            try XCTUnwrap(beforePreviousState.logsGetAttempts) + 1,
            "Previous Day did not issue exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetCommits),
            try XCTUnwrap(beforePreviousState.logsGetCommits) + 1,
            "Previous Day did not complete exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(navigationState.logsGetInFlight), 0,
            "A logs GET is still parked after Previous Day.",
        )

        guard let addFood = scrollToElement(
            Identifier.addFoodBreakfast,
            marker: Identifier.calories,
            direction: .upward,
        ) else {
            throw HarnessError(description: "The historical Breakfast Add food control is missing.")
        }
        addFood.tap()
        let context = app.descendants(matching: .any)["search.loggingContext"]
        guard context.waitForExistence(timeout: Timeout.long) else {
            throw HarnessError(description: "Add food did not open the shared Search screen.")
        }
        guard context.label.localizedCaseInsensitiveContains("Breakfast") else {
            throw HarnessError(description: "Add food lost its captured Breakfast context.")
        }
        let created = try logRecentAppleUsing50gShortcut()
        XCTAssertTrue(
            waitForSummary(logged: 850, remaining: 1150, goal: 2000),
            "The recent portion-sheet log did not reconcile to 850 / 1150 / 2000.",
        )
        let after = try fixtureState()
        XCTAssertEqual(after.logPostAttempts, baseline.logPostAttempts + 1)
        XCTAssertEqual(after.logCount, baseline.logCount + 1)
        guard after.logs.contains(where: { $0.id == created.id }) else {
            throw HarnessError(description: "The recent portion-sheet log was not written.")
        }
        XCTAssertEqual(created.amount, "50")
        XCTAssertEqual(created.unit, "g")
        return created
    }

    private func logRecentAppleUsing50gShortcut() throws -> FixtureLog {
        let recent = app.buttons["search.recent.product:qa-apple"]
        guard CalCoE2E.waitUntil(timeout: Timeout.long, condition: {
            recent.exists && recent.isHittable
        }) else {
            throw HarnessError(description: "Recent apple row is not reachable.\n\(app.debugDescription)")
        }
        let beforeLog = try fixtureState()
        recent.tap()

        let sheet = app.descendants(matching: .any)["foodLog.sheet"]
        guard sheet.waitForExistence(timeout: Timeout.long) else {
            throw HarnessError(
                description: "Tapping the recent apple did not open the portion sheet.\n\(app.debugDescription)",
            )
        }
        let amount = app.textFields["foodDetail.amount.field"]
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(amount.value as? String, "100", "The recent's last-used portion was not prefilled.")
        XCTAssertTrue(app.buttons["foodLog.shortcut.100.g"].waitForExistence(timeout: Timeout.normal))
        try revealFanoutControl("foodLog.shortcut.50.g", marker: "foodDetail.amount.field").tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { amount.value as? String == "50" })
        let unit = app.buttons["foodDetail.unit.picker"]
        XCTAssertTrue(unit.waitForExistence(timeout: Timeout.normal))
        let unitText = unit.label + " " + (unit.value as? String ?? "")
        XCTAssertNotNil(unitText.range(of: "(?:^|\\W)Gram(?:$|\\W)", options: .regularExpression))

        let afterShortcut = try fixtureState()
        XCTAssertEqual(afterShortcut.logPostAttempts, beforeLog.logPostAttempts,
                       "Selecting a recent or shortcut must not write before Log.")
        XCTAssertEqual(afterShortcut.logCount, beforeLog.logCount,
                       "Selecting a recent or shortcut must not create a row before Log.")
        try revealFanoutControl("foodLog.submit", marker: "foodDetail.amount.field").tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !sheet.exists })

        XCTAssertTrue(waitForFixtureState {
            $0.logPostAttempts == beforeLog.logPostAttempts + 1
                && $0.logCount == beforeLog.logCount + 1
        }, "The recent Log action did not settle at exactly one POST and one row.")
        let afterLog = try fixtureState()
        let beforeIDs = Set(beforeLog.logs.map(\.id))
        let newLogs = afterLog.logs.filter { !beforeIDs.contains($0.id) }
        XCTAssertEqual(newLogs.count, 1, "The recent Log action did not create exactly one row.")
        return try XCTUnwrap(newLogs.first)
    }

    private func focusTextField(_ field: XCUIElement) {
        field.tap()
    }

    /// Drag inside the exposed form, not over the keyboard. Full-frame
    /// XCUIElement swipes can start below the keyboard's top edge.
    private func revealFieldAboveKeyboard(
        _ field: XCUIElement,
        scrollAnchor: XCUIElement? = nil,
    ) -> Bool {
        let keyboard = app.keyboards.firstMatch
        _ = keyboard.waitForExistence(timeout: 2)
        func ready(in viewport: CGRect) -> Bool {
            guard field.exists else { return false }
            let frame = field.frame
            return !frame.isEmpty && viewport.contains(frame) && field.isHittable
        }
        let appFrame = app.frame
        let keyboardTop = keyboard.exists ? min(keyboard.frame.minY, appFrame.maxY) : appFrame.maxY
        // iPad's input assistant and our accessory can sit well above the
        // keyboard's AX frame. A fixed inset leaves a "hittable" field behind
        // the transparent accessory, where a long press cannot edit its text.
        let donePredicate = NSPredicate(format: "identifier ENDSWITH %@", ".keyboard.done")
        let accessoryTop = app.toolbars.allElementsBoundByIndex.compactMap { toolbar -> CGFloat? in
            guard toolbar.buttons.matching(donePredicate).count > 0 else { return nil }
            let frame = toolbar.frame
            guard !frame.isEmpty, frame.intersects(appFrame) else { return nil }
            return frame.minY
        }.min() ?? keyboardTop
        let nav = app.navigationBars.firstMatch
        let top = nav.exists ? max(appFrame.minY, nav.frame.maxY) : appFrame.minY
        let bottom = min(keyboardTop, accessoryTop) - (keyboard.exists ? 8 : 0)
        let exposed = CGRect(x: appFrame.minX, y: top, width: appFrame.width, height: bottom - top)
        if ready(in: exposed) {
            return true
        }
        let anchor = scrollAnchor ?? field
        guard let form = scrollContainer(marker: anchor.identifier) else {
            XCTFail("No scroll container for focused field \(field.identifier).")
            return false
        }
        let viewport = form.frame.intersection(exposed)
        guard !viewport.isEmpty, viewport.height >= 80 else {
            XCTFail("No exposed scroll area for focused field \(field.identifier): \(viewport).")
            return false
        }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func at(_ verticalPosition: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: viewport.midX - appFrame.minX, dy: verticalPosition - appFrame.minY))
        }
        for _ in 0 ..< 6 {
            if ready(in: viewport) {
                return true
            }
            // The form can unload its top rows; an explicit anchor means
            // the target is above the currently visible section.
            let towardBottom = field.exists ? field.frame.midY >= viewport.midY : scrollAnchor == nil
            let upper = at(viewport.minY + 20)
            let lower = at(viewport.maxY - 20)
            let start = towardBottom ? lower : upper
            let end = towardBottom ? upper : lower
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
        }
        if ready(in: viewport) {
            return true
        }
        let state = field.exists ? "frame=\(field.frame), hittable=\(field.isHittable)" : "not rendered"
        XCTFail("Field \(field.identifier) was not revealed above the keyboard: \(state), viewport=\(viewport).")
        return false
    }

    /// Public iOS edit-menu Select All, independently verified on iPhone and
    /// iPad by the Library CRUD journey. Focus + long press, tap the uniquely
    /// hittable actual "Select All" edit-menu item, then one software
    /// text-input Delete and an exact empty/placeholder check.
    private func clearFieldText(_ field: XCUIElement) -> Bool {
        guard field.elementType != .secureTextField else {
            XCTFail("Fixture text helpers must not operate on secure fields.")
            return false
        }
        focusTextField(field)
        let existing = field.value as? String ?? ""
        // XCTest can report the placeholder as the value of an empty field.
        // No edit menu is needed, or expected, for an already empty field.
        if existing.isEmpty || existing == field.placeholderValue {
            return true
        }
        guard revealFieldAboveKeyboard(field) else { return false }
        let predicate = NSPredicate(format: "label ==[c] %@", "Select All")
        func hittableSelectAllItems() -> [XCUIElement] {
            let matches = app.menuItems.matching(predicate).allElementsBoundByIndex
                + app.buttons.matching(predicate).allElementsBoundByIndex
            var seenFrames: Set<String> = []
            return matches.filter { element in
                guard element.exists, element.isHittable else { return false }
                let frame = element.frame
                guard frame.width > 0, frame.height > 0 else { return false }
                let key = "\(Int(frame.origin.x)),\(Int(frame.origin.y)),"
                    + "\(Int(frame.width)),\(Int(frame.height))"
                return seenFrames.insert(key).inserted
            }
        }
        // Menu presentation is not synchronous (notably iPad landscape):
        // press, then poll briefly; retry the press a bounded number of times.
        var items: [XCUIElement] = []
        for _ in 0 ..< 3 {
            field.press(forDuration: 0.6)
            _ = CalCoE2E.waitUntil(timeout: 3) { hittableSelectAllItems().count == 1 }
            items = hittableSelectAllItems()
            if items.count == 1 {
                break
            }
        }
        guard items.count == 1, let selectAll = items.first else {
            XCTFail("Expected exactly one hittable Select All edit-menu item for "
                + "\(field.identifier); found \(items.count). "
                + "menuItems=\(app.menuItems.allElementsBoundByIndex.map(\.label)), "
                + "field=\(field.frame), keyboard=\(app.keyboards.firstMatch.frame).\n"
                + app.debugDescription)
            return false
        }
        selectAll.tap()
        // A hardware typeKey(Delete) was a no-op after menu selection.
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        let cleared = field.value as? String ?? ""
        guard cleared.isEmpty || cleared == field.placeholderValue else {
            XCTFail("Edit-menu Select All + Delete did not clear \(field.identifier): "
                + "value=\(String(describing: field.value)), "
                + "placeholder=\(String(describing: field.placeholderValue)).")
            return false
        }
        return true
    }

    private func replaceFieldText(_ field: XCUIElement, with value: String) -> Bool {
        guard clearFieldText(field) else { return false }
        field.typeText(value)
        let observed = field.value as? String ?? ""
        guard observed == value else {
            XCTFail("Select-all replacement failed for \(field.identifier): "
                + "expected=\(value), actual=\(observed), "
                + "placeholder=\(String(describing: field.placeholderValue)).")
            return false
        }
        return true
    }

    private func replaceAmount(with value: String) -> Bool {
        let field = app.textFields.matching(
            NSPredicate(
                format: "identifier ==[c] %@ AND label ==[c] %@",
                "diary.editor.amount", "Amount",
            ),
        ).firstMatch
        guard field.waitForExistence(timeout: Timeout.normal), field.isHittable else {
            return false
        }
        return replaceFieldText(field, with: value)
    }

    private func editorCollectionView() -> XCUIElement? {
        let byAmount = app.collectionViews.containing(
            .textField, identifier: "diary.editor.amount",
        )
        if byAmount.count == 1, byAmount.element.exists {
            return byAmount.element
        }
        let byHeader = app.collectionViews.containing(
            .staticText, identifier: "diary.editor.header",
        )
        if byHeader.count == 1, byHeader.element.exists {
            return byHeader.element
        }
        return nil
    }

    private func revealEditorDeleteButton(in editorList: XCUIElement) -> XCUIElement? {
        let delete = app.buttons["diary.editor.delete"]
        if delete.exists, delete.isHittable {
            return delete
        }
        for _ in 0 ..< 8 {
            editorList.swipeUp()
            if delete.exists, delete.isHittable {
                return delete
            }
        }
        return nil
    }

    private func uniqueDeleteConfirmationButton() -> XCUIElement? {
        let confirmID = "diary.editor.delete.confirm"
        func leafConfirm() -> XCUIElement? {
            let candidates = app.descendants(matching: .button)
                .matching(identifier: confirmID).allElementsBoundByIndex
            let leaves = candidates.filter { candidate in
                candidate.descendants(matching: .button)
                    .matching(identifier: confirmID).count == 0
            }
            guard leaves.count == 1, let leaf = leaves.first, leaf.exists else { return nil }
            return leaf
        }
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            leafConfirm() != nil
        }) else { return nil }
        return leafConfirm()
    }

    private func makeApp(freshSession: Bool = false) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "dev.calco.CalCo.Test")
        app.launchEnvironment["CALCO_API_BASE_URL"] = Fixture.baseURL
        // Exact GET counts are asserted throughout these journeys; a neighbour
        // prefetch would steal one-shot holds and inflate them.
        app.launchEnvironment["CALCO_DIARY_PREFETCH"] = "0"
        if freshSession {
            app.launchEnvironment["CALCO_E2E_FRESH_SESSION"] = "1"
        } else if let fixtureSessionCookie {
            app.launchEnvironment["CALCO_E2E_SESSION_COOKIE"] = fixtureSessionCookie
        } else {
            XCTFail("No fresh fixture session cookie is available for this app launch.")
        }
        return app
    }

    private func launchSignedIn() throws -> Bool {
        app = makeApp()
        app.launch()
        guard CalCoE2E.waitUntil(timeout: Timeout.short, condition: {
            self.app.state == .runningForeground
                && (CalCoE2E.isLoginFormVisible(in: self.app)
                    || CalCoE2E.isLoadedDiary(in: self.app)
                    || self.app.descendants(matching: .any)["auth.session.restoreFailed"].exists)
        }) else {
            XCTFail("The Test app did not reach a live launch surface.")
            return false
        }
        guard CalCoE2E.waitForLoadedDiary(in: app, timeout: Timeout.long) else {
            XCTFail(
                "The seeded fixture cookie did not restore a loaded diary. \(app.debugDescription)",
            )
            return false
        }
        return verifyInitialDiaryAfterLaunch()
    }

    private func launchFirstLogin() throws -> Bool {
        app = makeApp(freshSession: true)
        app.launch()
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            self.app.state == .runningForeground
                && CalCoE2E.isLoginFormVisible(in: self.app)
        }) else {
            XCTFail("Fresh-session launch did not show the first-login form. \(app.debugDescription)")
            return false
        }

        try signInFixture()
        CalCoE2E.dismissSavePasswordPromptWhenPresent(in: app, timeout: Timeout.short)
        guard CalCoE2E.waitForLoadedDiary(in: app, timeout: Timeout.long) else {
            XCTFail("First fixture sign-in did not reach the diary. \(app.debugDescription)")
            return false
        }
        CalCoE2E.dismissSavePasswordPrompt(in: app)
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.buttons["Not Now"].exists
            },
            "The Save Password sheet still covers the Diary after Not Now.",
        )
        return verifyInitialDiaryAfterLaunch()
    }

    private func verifyInitialDiaryAfterLaunch() -> Bool {
        if ProcessInfo.processInfo.environment["CALCO_VISUAL_ROTATE_AFTER_LOGIN"] == "1",
           ProcessInfo.processInfo.environment["CALCO_VISUAL_ORIENTATION"] == "landscape"
        {
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                self.app.frame.width > self.app.frame.height
            }, "The signed-in layout did not rotate to landscape.")
        }
        guard waitForDiarySummaryVisible() else {
            XCTFail("The signed-in diary summary is not visible.")
            return false
        }
        guard let summary = readCalorieSummary(),
              summary.logged == 0,
              summary.remaining == 2000,
              summary.goal == 2000
        else {
            XCTFail("The signed-in diary summary is not the expected initial state.")
            return false
        }
        return true
    }

    private func signInFixture() throws {
        let username = app.textFields["auth.login.username"]
        let password = app.secureTextFields["auth.login.password"]
        guard username.waitForExistence(timeout: Timeout.normal),
              password.waitForExistence(timeout: Timeout.normal)
        else {
            throw HarnessError(description: "The fixture login form did not appear.")
        }
        guard clearFieldText(username) else {
            throw HarnessError(description: "The fixture username field could not be cleared.")
        }
        username.typeText(Fixture.username)
        XCTAssertEqual(username.value as? String ?? "", Fixture.username,
                       "The fixture username did not populate the login field.")
        password.tap()
        let existingPassword = password.value as? String ?? ""
        if !existingPassword.isEmpty, existingPassword != password.placeholderValue {
            password.typeKey("a", modifierFlags: .command)
            password.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        }
        password.typeText(Fixture.password)
        XCTAssertFalse(
            (password.value as? String ?? "").isEmpty,
            "The fixture password did not populate the secure field.",
        )
        let keyboardSubmit = app.buttons["auth.login.keyboard.submit"]
        if keyboardSubmit.exists, keyboardSubmit.isHittable {
            keyboardSubmit.tap()
        } else {
            app.buttons["auth.login.submit"].tap()
        }
    }

    private func tap(_ identifier: String) -> Bool {
        if let label = tabLabel(for: identifier) {
            return tapTab(label)
        }
        let matches = app.descendants(matching: .any).matching(identifier: identifier)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        let leaves = matches.filter { element in
            element.descendants(matching: .any).matching(identifier: identifier).count == 0
        }
        let pool = leaves.isEmpty ? matches : leaves
        guard let element = pool.first else { return false }
        element.tap()
        return true
    }

    private func selectLibrarySegment(_ index: Int) {
        let control = app.segmentedControls["library.segment"]
        XCTAssertTrue(control.waitForExistence(timeout: Timeout.normal), "The Library segment picker is missing.")
        let button = control.buttons.element(boundBy: index)
        XCTAssertTrue(button.waitForExistence(timeout: Timeout.normal), "Library segment \(index) is missing.")
        button.tap()
    }

    private func swipeDeleteDiaryLog(_ id: String) throws {
        let identifier = "diary.log.\(id)"
        let row = try XCTUnwrap(scrollToElement(
            identifier, marker: "diary.list", direction: .upward,
        ))
        XCTAssertTrue(row.isHittable)
        let cell = app.cells.containing(.button, identifier: identifier).firstMatch
        XCTAssertTrue(cell.exists)
        cell.swipeLeft()
        let delete = app.buttons["diary.log.delete.\(id)"]
        XCTAssertTrue(delete.waitForExistence(timeout: Timeout.normal) && delete.isHittable)
        delete.tap()
    }

    private func openDiaryRowContextMenu(_ id: String) throws {
        let identifier = "diary.log.\(id)"
        let row = try XCTUnwrap(scrollToElement(
            identifier, marker: "diary.list", direction: .upward,
        ))
        XCTAssertTrue(row.isHittable)
        row.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: Timeout.normal))
        captureVisual("diary-context-menu")
        XCTAssertTrue(app.buttons["Copy to today"].exists)
        XCTAssertTrue(app.buttons["Delete"].exists)
        XCTAssertTrue(app.buttons["diary.edit.\(id)"].exists,
                      "The flat Edit item lost its identifier.")
        XCTAssertTrue(app.buttons["diary.delete.\(id)"].exists,
                      "The flat Delete item lost its identifier.")
        let moveTargets = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "diary.move.\(id)."),
        )
        XCTAssertGreaterThan(moveTargets.count, 0,
                             "No flat Move targets were exposed.")
        let firstMove = moveTargets.element(boundBy: 0)
        XCTAssertTrue(firstMove.label.hasPrefix("Move to "),
                      "A Move item must say Move to <slot>: \(firstMove.label)")
    }

    private func moveRowViaContextMenu(_ id: String, to slot: String) throws {
        try openDiaryRowContextMenu(id)
        let move = app.buttons["diary.move.\(id).\(slot)"]
        XCTAssertTrue(move.waitForExistence(timeout: Timeout.normal),
                      "The flat Move target \(slot) is missing.")
        XCTAssertTrue(move.isHittable, "The flat Move target \(slot) is not hittable.")
        XCTAssertEqual(move.label, "Move to Lunch",
                       "The Move item's VoiceOver label must say Move to Lunch.")
        var previousBottom = -CGFloat.infinity
        for target in ["lunch", "dinner", "snack", "late_night_snack"] {
            let button = app.buttons["diary.move.\(id).\(target)"]
            XCTAssertTrue(button.exists, "Missing Move target \(target).")
            guard button.frame.height > 0 else { continue }
            XCTAssertGreaterThanOrEqual(button.frame.minY, previousBottom,
                                        "Move targets are out of order.")
            previousBottom = button.frame.maxY
        }
        XCTAssertFalse(app.buttons["diary.move.\(id).breakfast"].exists,
                       "The row's current slot must not be a Move target.")
        move.tap()
    }

    private func copyRowViaContextMenu(_ id: String) throws {
        try openDiaryRowContextMenu(id)
        let copy = app.buttons["diary.copy.\(id)"]
        XCTAssertTrue(copy.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(copy.isHittable)
        XCTAssertEqual(copy.label, "Copy to today",
                       "The Copy item's VoiceOver label must say Copy to today.")
        copy.tap()
    }

    private func requireRowActionCapabilities() throws {
        let response = try mockRequest(method: "GET", path: "/__qa/health")
        guard response.status == 200,
              let health = try? JSONDecoder().decode(FixtureHealth.self, from: response.data),
              health.fixture == Fixture.fixtureMarker,
              health.capabilities["fail_log_put_once"] == true
        else {
            throw HarnessError(description:
                "MANDATORY fixture capability missing: fail_log_put_once for row actions.")
        }
    }

    private func fixtureLog(_ state: FixtureState, id: String) -> FixtureLog? {
        state.logs.first { $0.id == id }
    }

    private func assertRowActionFixture(
        _ baseline: FixtureState,
        putAttempts: Int,
        posts: Int,
        deletes: Int,
        reads: Int,
    ) throws {
        let state = try fixtureState()
        XCTAssertEqual(state.logPutAttempts, putAttempts)
        XCTAssertEqual(state.logPostAttempts, posts)
        XCTAssertEqual(state.logDeleteAttempts, deletes)
        XCTAssertEqual(state.logsGetAttempts, (baseline.logsGetAttempts ?? -1) + reads)
        XCTAssertEqual(state.logsGetCommits, (baseline.logsGetCommits ?? -1) + reads)
        XCTAssertEqual(state.logsGetInFlight, 0)
        XCTAssertEqual(state.batchInFlight, 0)
        XCTAssertFalse(try XCTUnwrap(state.failLogPutOnce))
        XCTAssertFalse(try XCTUnwrap(state.logPutFailOnceArmed))
    }

    private func assertImmediateDeleteFixture(
        _ baseline: FixtureState, deletes: Int, removed: Set<String> = [], reads: Int = 0,
    ) throws {
        let state = try fixtureState()
        XCTAssertEqual(state.logPostAttempts, 0)
        XCTAssertEqual(state.logDeleteAttempts, deletes)
        XCTAssertEqual(state.logCount, 8 - removed.count)
        XCTAssertEqual(Set(state.logs.map(\.id)), Set(baseline.logs.map(\.id)).subtracting(removed))
        XCTAssertEqual(state.logsGetAttempts, (baseline.logsGetAttempts ?? -1) + reads)
        XCTAssertEqual(state.logsGetCommits, (baseline.logsGetCommits ?? -1) + reads)
        XCTAssertEqual(state.logsGetInFlight, 0)
        XCTAssertEqual(state.batchInFlight, 0)
    }

    func testDiaryUncachedDateChangeShowsLoadingPlaceholder() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        try requireLogsGetHoldCapability()
        let initial = try fixtureState()
        let history = Self.isoDay(historicalDayDate(fromFixtureToday: initial.today))
        let armed = try mockRequest(
            method: "POST", path: "/__qa/logs-get/arm",
            json: ["log_date": history, "changed_row": false],
        )
        XCTAssertEqual(armed.status, 200)
        ownedLogsGetHold = true
        defer {
            if ownedLogsGetHold {
                try? mockRequest(method: "POST", path: "/__qa/logs-get/release")
                ownedLogsGetHold = false
            }
        }
        XCTAssertTrue(swipeDiaryHeader(toNextDay: false))
        XCTAssertTrue(waitForFixtureState {
            $0.logsGetAttempts == (initial.logsGetAttempts ?? -1) + 1
                && $0.logsGetCommits == initial.logsGetCommits && $0.logsGetInFlight == 1
        })
        XCTAssertTrue(app.descendants(matching: .any)["diary.skeleton"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["diary.dateNavigation"].exists)
        XCTAssertTrue(app.collectionViews["diary.loading"].exists,
                      "The loading day must expose diary.loading.")
        XCTAssertFalse(app.collectionViews["diary.list"].exists,
                       "The placeholder must not expose diary.list.")
        XCTAssertFalse(CalCoE2E.isLoadedDiary(in: app),
                       "The placeholder must not count as a loaded diary.")
        XCTAssertEqual(
            app.otherElements.matching(identifier: "diary.skeleton").count, 1,
            "The placeholder must carry exactly one summary skeleton, not one per section.",
        )
        for identifier in [
            Identifier.calories, Identifier.remaining, Identifier.progress,
            Identifier.protein, Identifier.carbs, Identifier.fat, Identifier.macroMode,
            "diary.rowActionError",
            "diary.refreshError", "diary.latestError", Identifier.addFoodBreakfast, Identifier.latestBreakfast,
            "diary.list", "diary.section.breakfast", "diary.section.macros.breakfast",
            "diary.log.hist-log-001",
        ] {
            XCTAssertFalse(app.descendants(matching: .any)[identifier].exists)
        }
        for slotName in ["Breakfast", "Lunch", "Dinner", "Snack", "Late-night snack"] {
            XCTAssertFalse(
                app.staticTexts[slotName].exists,
                "The placeholder hero must be hidden from VoiceOver: \(slotName).",
            )
        }
        captureVisual("diary-loading-placeholder")
        captureDiaryAnchors("t4a-anchors-loading")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'diary.log.'")).count, 0)
        XCTAssertTrue(justLoggedDiaryRows().isEmpty)
        XCTAssertTrue(app.buttons["diary.menu"].isEnabled)
        XCTAssertFalse(app.buttons["diary.nutrition"].isEnabled)
        XCTAssertEqual(try mockRequest(method: "POST", path: "/__qa/logs-get/release").status, 200)
        ownedLogsGetHold = false
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        XCTAssertFalse(app.descendants(matching: .any)["diary.skeleton"].exists)
        XCTAssertTrue(app.collectionViews["diary.list"].exists,
                      "The loaded day must expose diary.list.")
        XCTAssertFalse(app.collectionViews["diary.loading"].exists,
                       "The placeholder must be gone after the read settles.")
        captureVisual("diary-history-loaded")
        captureDiaryAnchors("t4a-anchors-loaded")
        XCTAssertTrue(waitForFixtureState {
            $0.logsGetAttempts == (initial.logsGetAttempts ?? -1) + 1
                && $0.logsGetCommits == (initial.logsGetCommits ?? -1) + 1 && $0.logsGetInFlight == 0
        })
        if usesAccessibilityContentSize {
            XCTAssertNotNil(
                scrollToElement(
                    "diary.section.macros.breakfast",
                    marker: "diary.list",
                    direction: .upward,
                ),
                "The Breakfast macro line is unreachable at AX.",
            )
            let breakfastHero = app.descendants(matching: .any)["diary.section.breakfast"]
            XCTAssertTrue(breakfastHero.waitForExistence(timeout: Timeout.normal),
                          "The Breakfast hero is missing on the loaded historical day.")
            XCTAssertTrue(app.staticTexts["Breakfast"].exists,
                          "The hero title must stay an addressable text child.")
            XCTAssertFalse(app.buttons["Breakfast"].exists,
                           "The hero title must not be a Button.")
            XCTAssertFalse(app.buttons["diary.section.breakfast"].exists,
                           "The hero row must not be a Button.")
            XCTAssertEqual(breakfastHero.buttons.count, 0,
                           "The hero must not contain a Button.")
            XCTAssertEqual(app.buttons.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Breakfast"),
            ).count, 0, "The hero must not surface as a Button.")
            let breakfastHeroCell = app.cells
                .containing(.other, identifier: "diary.section.breakfast").firstMatch
            XCTAssertTrue(breakfastHeroCell.exists, "The Breakfast hero is not in a List cell.")
            XCTAssertEqual(breakfastHeroCell.buttons.count, 0,
                           "The hero cell must not contain a Button.")
            XCTAssertGreaterThan(breakfastHeroCell.frame.height, 120,
                                 "The AX hero stacks the art band above the text.")
            let breakfastMacros = app.staticTexts["diary.section.macros.breakfast"]
            XCTAssertTrue(breakfastMacros.exists, "The Breakfast macro line is missing.")
            XCTAssertEqual(
                breakfastMacros.label,
                heroMacroLabel(protein: "2", carbs: "40", fat: "1"),
                "The hero macro line lost its totals or order.",
            )
            captureVisual("diary-hero-history")
        } else {
            let lunchHero = app.descendants(matching: .any)["diary.section.lunch"]
            XCTAssertTrue(lunchHero.waitForExistence(timeout: Timeout.normal),
                          "The Lunch hero is missing on the loaded historical day.")
            XCTAssertTrue(app.staticTexts["Lunch"].exists,
                          "The hero title must stay an addressable text child.")
            XCTAssertFalse(app.buttons["Lunch"].exists,
                           "The hero title must not be a Button.")
            XCTAssertFalse(app.buttons["diary.section.lunch"].exists,
                           "The hero row must not be a Button.")
            XCTAssertEqual(lunchHero.buttons.count, 0,
                           "The hero must not contain a Button.")
            XCTAssertEqual(app.buttons.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Lunch"),
            ).count, 0, "The hero must not surface as a Button.")
            let lunchHeroCell = app.cells.containing(.other, identifier: "diary.section.lunch").firstMatch
            XCTAssertTrue(lunchHeroCell.exists, "The Lunch hero is not in a List cell.")
            XCTAssertEqual(lunchHeroCell.buttons.count, 0,
                           "The hero cell must not contain a Button.")
            XCTAssertEqual(lunchHeroCell.frame.height, 120, accuracy: 2,
                           "The phone hero is ~120 pt.")
            let lunchMacros = app.staticTexts["diary.section.macros.lunch"]
            XCTAssertTrue(lunchMacros.exists, "The Lunch macro line is missing.")
            XCTAssertEqual(
                lunchMacros.label,
                heroMacroLabel(protein: "2", carbs: "40", fat: "1"),
                "The hero macro line lost its totals or order.",
            )
            captureVisual("diary-hero-history")
        }
        XCTAssertFalse(app.images["lunch"].exists || app.images["breakfast"].exists,
                       "The decorative slot art must stay hidden from accessibility.")
        XCTAssertEqual(collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs))
    }

    func testDiarySwipeDeleteCommitsImmediatelyAndFailureOffersRetry() throws {
        try resetFixture(failLogDeleteOnce: true)
        XCTAssertTrue(try launchSignedIn())
        let initial = try fixtureState()
        XCTAssertTrue(swipeDiaryHeader(toNextDay: false))
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logsGetAttempts, (initial.logsGetAttempts ?? -1) + 1)
        XCTAssertEqual(baseline.logsGetCommits, (initial.logsGetCommits ?? -1) + 1)
        try swipeDeleteDiaryLog("hist-log-001")
        // The swipe sends its DELETE immediately; the fail-once fixture
        // rejects it, so the row is restored and the error offers Retry.
        XCTAssertTrue(
            waitForFixtureState { $0.logDeleteAttempts == 1 },
            "The swipe did not issue its DELETE immediately.",
        )
        XCTAssertTrue(revealDiaryTopControl(Identifier.calories))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.app.staticTexts["diary.rowActionError"].label == "Couldn't delete Historical Oats."
        })
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        XCTAssertTrue(app.buttons["diary.nutrition"].isEnabled)
        XCTAssertTrue(app.buttons["diary.rowActionError.dismiss"].exists)
        XCTAssertTrue(app.buttons["diary.rowActionError.retry"].exists)
        XCTAssertFalse(try fixtureState().logDeleteFailOnceArmed == true)
        try assertImmediateDeleteFixture(baseline, deletes: 1)
        XCTAssertFalse(CalCoE2E.waitUntil(timeout: 1.2) {
            (try? self.fixtureState().logDeleteAttempts) == 2
        }, "A failed DELETE automatically retried.")
        XCTAssertTrue(tap("diary.rowActionError.retry"))
        XCTAssertTrue(waitForSummary(logged: 700, remaining: 1300, goal: 2000))
        XCTAssertFalse(app.staticTexts["diary.rowActionError"].exists)
        XCTAssertTrue(waitForFixtureState {
            $0.logDeleteAttempts == 2 && $0.logCount == 7
                && $0.logsGetAttempts == (baseline.logsGetAttempts ?? -1) + 1
                && $0.logsGetCommits == (baseline.logsGetCommits ?? -1) + 1
                && $0.logsGetInFlight == 0
        })
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.app.buttons["diary.nutrition"].isEnabled
        })
        XCTAssertFalse(CalCoE2E.waitUntil(timeout: 7.1) {
            (try? self.fixtureState().logDeleteAttempts) != 2
        })
        try assertImmediateDeleteFixture(baseline, deletes: 2, removed: ["hist-log-001"], reads: 1)
    }

    func testDiaryCachedDateChangeShowsDayWhileRevalidating() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        try requireLogsGetHoldCapability()

        // Cache the historical day, then return to Today (also cached on launch).
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        let afterHistory = try fixtureState()
        XCTAssertTrue(tap(Identifier.nextDay), "Next Day is not reachable.")
        XCTAssertTrue(try waitForSummaryAndCommit(
            logged: 0, remaining: 2000, goal: 2000,
            baselineCommits: XCTUnwrap(afterHistory.logsGetCommits),
        ), "Returning to Today did not commit its read.")
        let cached = try fixtureState()
        XCTAssertEqual(cached.logsGetInFlight, 0)
        let history = Self.isoDay(historicalDayDate(fromFixtureToday: cached.today))

        let armed = try mockRequest(
            method: "POST", path: "/__qa/logs-get/arm",
            json: ["log_date": history, "changed_row": false],
        )
        XCTAssertEqual(armed.status, 200)
        ownedLogsGetHold = true
        defer {
            if ownedLogsGetHold {
                try? mockRequest(method: "POST", path: "/__qa/logs-get/release")
                ownedLogsGetHold = false
            }
        }

        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable on the cached visit.")
        XCTAssertTrue(waitForFixtureState {
            $0.logsGetInFlight == 1
                && $0.logsGetAttempts == (cached.logsGetAttempts ?? -1) + 1
                && $0.logsGetCommits == cached.logsGetCommits
        }, "The revalidation GET was not parked.")

        // The cached day must render while the GET is parked.
        XCTAssertTrue(CalCoE2E.isLoadedDiary(in: app),
                      "The cached day is not a loaded diary.")
        XCTAssertTrue(app.descendants(matching: .any)["diary.log.hist-log-001"]
            .waitForExistence(timeout: Timeout.normal),
            "The cached historical row is not visible during revalidation.")
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000),
                      "The cached summary is not visible during revalidation.")
        XCTAssertFalse(app.descendants(matching: .any)["diary.skeleton"].exists,
                       "The cache-seeded date change must not show the placeholder.")
        XCTAssertTrue(app.collectionViews["diary.list"].exists,
                      "The cached day must expose diary.list.")
        XCTAssertFalse(app.collectionViews["diary.loading"].exists,
                       "The cached day must not expose diary.loading.")
        XCTAssertTrue(app.descendants(matching: .any)["diary.section.lunch"].exists,
                      "The cached hero is missing during revalidation.")
        captureVisual("cached-revisit")

        XCTAssertEqual(try mockRequest(method: "POST", path: "/__qa/logs-get/release").status, 200)
        ownedLogsGetHold = false
        XCTAssertTrue(try waitForSummaryAndCommit(
            logged: 800, remaining: 1200, goal: 2000,
            baselineCommits: XCTUnwrap(cached.logsGetCommits),
        ), "The cached day did not commit its revalidation read.")
        let settled = try fixtureState()
        XCTAssertEqual(settled.logsGetAttempts, (cached.logsGetAttempts ?? -1) + 1,
                       "The cached date change must issue exactly one read.")
        XCTAssertEqual(settled.logsGetCommits, (cached.logsGetCommits ?? -1) + 1)
        XCTAssertEqual(settled.logsGetInFlight, 0)
        XCTAssertEqual(settled.logPutAttempts, cached.logPutAttempts)
        XCTAssertEqual(settled.logPostAttempts, cached.logPostAttempts)
        XCTAssertEqual(settled.logDeleteAttempts, cached.logDeleteAttempts)

        // Prefetch fires in the same turn as the settle, so absence needs an
        // explicit bounded window. With CALCO_DIARY_PREFETCH=0 nothing may move.
        let windowStart = try fixtureState()
        // Pin the absolute value first: a prefetch landing between the exact
        // count read above and the window start would otherwise be invisible.
        XCTAssertEqual(windowStart.logsGetAttempts, (cached.logsGetAttempts ?? -1) + 1)
        XCTAssertEqual(windowStart.logsGetCommits, (cached.logsGetCommits ?? -1) + 1)
        Thread.sleep(forTimeInterval: 1)
        let windowEnd = try fixtureState()
        XCTAssertEqual(
            windowEnd.logsGetAttempts, windowStart.logsGetAttempts,
            "A neighbour prefetch issued a logs GET with CALCO_DIARY_PREFETCH=0.",
        )
        XCTAssertEqual(windowEnd.logsGetCommits, windowStart.logsGetCommits)
        XCTAssertEqual(windowEnd.logsGetInFlight, 0)
    }

    func testDiaryDaySwipeFromSummaryCommitsOnceAndFetchesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        XCTAssertTrue(isTodaySelected())

        let baseline = try fixtureState()
        let summary = app.descendants(matching: .any)[Identifier.calories]
        XCTAssertTrue(summary.waitForExistence(timeout: Timeout.normal))

        // This drag is the proof that `dragDiaryPage` really moves the page:
        // it must land on the historical day, not silently do nothing.
        XCTAssertTrue(dragDiaryPage(
            from: summary, direction: .previous, distance: 0.6 * app.frame.width,
        ))
        XCTAssertTrue(try waitForSummaryAndCommit(
            logged: 800, remaining: 1200, goal: 2000,
            baselineCommits: XCTUnwrap(baseline.logsGetCommits),
        ), "The summary drag did not page to the historical day.")

        let settled = try fixtureState()
        XCTAssertEqual(settled.logsGetAttempts, (baseline.logsGetAttempts ?? -1) + 1,
                       "One drag must issue exactly one logs GET.")
        XCTAssertEqual(settled.logsGetCommits, (baseline.logsGetCommits ?? -1) + 1,
                       "One drag must commit exactly once.")
        XCTAssertEqual(settled.logsGetInFlight, 0)
        XCTAssertFalse(isTodaySelected())

        // One gesture = one day: no second read arrives afterwards.
        XCTAssertFalse(CalCoE2E.waitUntil(timeout: 1) {
            (try? self.fixtureState().logsGetAttempts) != settled.logsGetAttempts
        }, "A single drag issued a second logs GET.")
    }

    func testDiaryDaySwipeFromLogRowKeepsDayAndRevealsDelete() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        XCTAssertTrue(tap(Identifier.previousDay))
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        XCTAssertTrue(revealDiaryTopControl(Identifier.calories))

        let baseline = try fixtureState()
        let dateLabel = app.descendants(matching: .any)[Identifier.calendar].label
        let row = try XCTUnwrap(scrollToElement(
            "diary.log.hist-log-001", marker: "diary.list", direction: .upward,
        ))
        XCTAssertTrue(row.isHittable)
        let cell = app.cells.containing(.button, identifier: "diary.log.hist-log-001").firstMatch
        XCTAssertTrue(cell.exists)
        cell.swipeLeft()
        let delete = app.buttons["diary.log.delete.hist-log-001"]
        XCTAssertTrue(delete.waitForExistence(timeout: Timeout.normal) && delete.isHittable,
                      "The row swipe did not reveal its Delete action.")
        XCTAssertFalse(CalCoE2E.waitUntil(timeout: 1) {
            (try? self.fixtureState().logsGetAttempts) != baseline.logsGetAttempts
        }, "The row swipe issued a logs GET.")
        let afterLeft = try fixtureState()
        XCTAssertEqual(afterLeft.logsGetCommits, baseline.logsGetCommits)
        XCTAssertEqual(afterLeft.logsGetInFlight, 0)

        // Close the action without deleting.
        cell.swipeRight()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.buttons["diary.log.delete.hist-log-001"].exists
        }, "The row action did not close.")

        // M2: a rightward drag from the row is not absorbed by swipeActions,
        // so it is the real proof that the page pager excludes row touches.
        let rowFrame = cell.frame
        let startX = rowFrame.minX + 0.15 * rowFrame.width
        // End outside the row so the row Button cannot treat the drag as a tap,
        // but keep the touch starting on the row and inside the app frame.
        let travel = app.frame.maxX - 1 - startX
        let endX = startX + travel
        XCTAssertTrue(app.frame.contains(CGPoint(x: startX, y: rowFrame.midY)))
        XCTAssertTrue(app.frame.contains(CGPoint(x: endX, y: rowFrame.midY)))
        XCTAssertGreaterThanOrEqual(travel, 0.6 * app.frame.width - 0.5,
                                    "The rightward row drag was clamped short.")
        let m2Start = cell.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        let m2End = m2Start.withOffset(CGVector(dx: travel, dy: 0))
        m2Start.press(forDuration: 0.01, thenDragTo: m2End)
        XCTAssertFalse(CalCoE2E.waitUntil(timeout: 1) {
            (try? self.fixtureState().logsGetAttempts) != baseline.logsGetAttempts
        }, "The rightward row drag issued a logs GET.")
        let afterRight = try fixtureState()
        XCTAssertEqual(afterRight.logsGetCommits, baseline.logsGetCommits)
        XCTAssertEqual(afterRight.logsGetInFlight, 0)

        // A synthesized drag on the row Button is delivered as its tap, so the
        // editor can open even though the pager did not claim the touch.
        if app.navigationBars["Edit food"].waitForExistence(timeout: 2) {
            app.navigationBars["Edit food"].buttons["BackButton"].tap()
            XCTAssertTrue(app.descendants(matching: .any)[Identifier.calories]
                .waitForExistence(timeout: Timeout.normal))
        }

        // The date row is off-screen while the list is scrolled to the row;
        // scroll back to it and compare the day for both row gestures.
        let list = try XCTUnwrap(scrollContainer(marker: Identifier.calories))
        for _ in 0 ..< 14 where !app.descendants(matching: .any)[Identifier.calendar].exists {
            list.swipeDown()
        }
        let calendar = app.descendants(matching: .any)[Identifier.calendar]
        XCTAssertTrue(calendar.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(calendar.label, dateLabel, "A row gesture changed the day.")
    }

    func testDiaryDaySwipeFromLogRowAfterRoundTripKeepsDay() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        XCTAssertTrue(tap(Identifier.previousDay))
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))

        // No scrolling: the first history row must already be on screen, so the
        // drag below starts on a row without any scroll offset change.
        let row = app.descendants(matching: .any)["diary.log.hist-log-001"]
        XCTAssertTrue(row.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(row.isHittable, "The history row is not visible without scrolling.")
        let historyLabel = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertFalse(historyLabel.isEmpty, "The history calendar label is empty.")

        enum RoundTrip: String {
            case picker = "date picker"
            case editor = "log editor"
            case tab = "settings tab"
        }

        // Comment out entries to isolate a trip while diagnosing.
        let trips: [RoundTrip] = [.picker, .editor, .tab]
        for trip in trips {
            try XCTContext.runActivity(named: "Round trip: \(trip.rawValue)") { _ in
                switch trip {
                case .picker:
                    XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
                    XCTAssertTrue(tap(Identifier.calendar), "The calendar did not open the sheet.")
                    XCTAssertTrue(app.descendants(matching: .any)[Identifier.calendarSheet]
                        .waitForExistence(timeout: Timeout.normal))
                    XCTAssertTrue(tap(Identifier.calendarCancel))
                    XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
                        !self.app.descendants(matching: .any)[Identifier.calendarSheet].exists
                    }, "Cancel did not dismiss the calendar sheet.")
                case .editor:
                    XCTAssertTrue(row.isHittable, "The history row is not hittable before the editor trip.")
                    row.tap()
                    XCTAssertTrue(app.navigationBars["Edit food"]
                        .waitForExistence(timeout: Timeout.normal),
                        "The row editor did not open.")
                    app.navigationBars["Edit food"].buttons["BackButton"].tap()
                    XCTAssertTrue(app.descendants(matching: .any)[Identifier.calories]
                        .waitForExistence(timeout: Timeout.normal))
                case .tab:
                    XCTAssertTrue(tap("app.tab.settings"))
                    XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsRoot]
                        .waitForExistence(timeout: Timeout.normal))
                    XCTAssertTrue(tap(Identifier.diaryTab))
                    XCTAssertTrue(app.descendants(matching: .any)[Identifier.calories]
                        .waitForExistence(timeout: Timeout.normal))
                }

                // The trip can leave the list at another offset; bring the row
                // back before querying its cell.
                XCTAssertNotNil(scrollToElement(
                    "diary.log.hist-log-001", marker: "diary.list", direction: .upward,
                ), "The history row could not be revealed after the \(trip.rawValue) trip.")
                // Baseline after the trip and after any read it started settles:
                // the trip itself cannot confuse the counters.
                XCTAssertTrue(waitForFixtureState(timeout: Timeout.long) {
                    $0.logsGetInFlight == 0
                }, "The \(trip.rawValue) trip left a logs GET in flight.")
                let baseline = try fixtureState()
                let cell = app.cells.containing(.button, identifier: "diary.log.hist-log-001").firstMatch
                XCTAssertTrue(cell.exists,
                              "The history row cell is missing after the \(trip.rawValue) trip.")
                let rowFrame = cell.frame
                let startX = rowFrame.minX + 0.15 * rowFrame.width
                let travel = app.frame.maxX - 1 - startX
                let start = cell.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
                let end = start.withOffset(CGVector(dx: travel, dy: 0))
                start.press(forDuration: 0.01, thenDragTo: end)

                XCTAssertFalse(CalCoE2E.waitUntil(timeout: 1) {
                    (try? self.fixtureState().logsGetAttempts) != baseline.logsGetAttempts
                }, "A row drag after the \(trip.rawValue) trip issued a logs GET.")

                // A synthesized drag on the row Button can be delivered as its tap.
                if app.navigationBars["Edit food"].waitForExistence(timeout: 2) {
                    app.navigationBars["Edit food"].buttons["BackButton"].tap()
                    XCTAssertTrue(app.descendants(matching: .any)[Identifier.calories]
                        .waitForExistence(timeout: Timeout.normal))
                }
                let labelAfter = app.descendants(matching: .any)[Identifier.calendar].label
                XCTAssertEqual(labelAfter, historyLabel,
                               "A row drag after the \(trip.rawValue) trip changed the day.")
            }
        }
    }

    func testDiaryDaySwipeStartingOnButtonsPagesWithoutActivatingThem() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))

        let picker = app.descendants(matching: .any)[Identifier.calendarSheet]
        let search = app.descendants(matching: .any)["search.loggingContext"]
        let review = app.descendants(matching: .any)[Identifier.latestReview]

        // Prove each detector can see its screen when a tap actually opens it.
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        XCTAssertTrue(tap(Identifier.calendar), "The date title did not open the calendar.")
        XCTAssertTrue(picker.waitForExistence(timeout: Timeout.normal),
                      "The calendar-sheet detector never saw the sheet.")
        XCTAssertTrue(tap(Identifier.calendarCancel))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { !picker.exists },
                      "The calendar sheet did not dismiss.")

        let addFood = try XCTUnwrap(scrollToElement(
            Identifier.addFoodBreakfast, marker: Identifier.calories, direction: .upward,
        ))
        addFood.tap()
        XCTAssertTrue(search.waitForExistence(timeout: Timeout.long),
                      "The Search detector never saw the Add food screen.")
        try returnFromFanoutSearch()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { !search.exists },
                      "The Search screen did not dismiss.")

        let latest = app.descendants(matching: .any)[Identifier.latestBreakfast]
        let latestAvailable = latest.exists && latest.isHittable
        if latestAvailable {
            latest.tap()
            XCTAssertTrue(review.waitForExistence(timeout: Timeout.long),
                          "The latest-review detector never saw the sheet.")
            XCTAssertTrue(tap(Identifier.latestCancel))
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { !review.exists },
                          "The latest-review sheet did not dismiss.")
        }
        XCTAssertTrue(revealDiaryTopControl(Identifier.calories))

        func assertNoScreen(_ name: String) {
            // Observe the whole window: a screen that appears shortly after the
            // drag must not slip through a single check.
            var presented: String?
            let deadline = Date().addingTimeInterval(1)
            repeat {
                if picker.exists {
                    presented = "calendar sheet"
                }
                if search.exists {
                    presented = "food search"
                }
                if review.exists {
                    presented = "latest-review sheet"
                }
                if presented != nil {
                    break
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            } while Date() < deadline
            XCTAssertNil(presented, "\(name): \(presented ?? "") was presented.")
        }

        func dismissScreens() {
            if picker.exists {
                _ = tap(Identifier.calendarCancel)
            }
            if search.exists {
                let back = app.navigationBars.buttons.matching(
                    NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", "Back", "Diary"),
                ).firstMatch
                if back.exists, back.isHittable {
                    back.tap()
                }
            }
            if review.exists {
                _ = tap(Identifier.latestCancel)
            }
            _ = CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !picker.exists && !search.exists && !review.exists
            }
        }

        func runCase(
            _ name: String,
            from origin: XCUIElement,
            fast: Bool = false,
            direction: PageDirection = .previous,
        ) throws {
            try XCTContext.runActivity(named: name) { _ in
                XCTAssertTrue(waitForFixtureState(timeout: Timeout.long) {
                    $0.logsGetInFlight == 0
                }, "\(name): a previous read was still in flight.")
                let baseline = try fixtureState()
                let before = app.descendants(matching: .any)[Identifier.calendar].label
                XCTAssertFalse(before.isEmpty, "\(name): the starting calendar label is empty.")
                XCTAssertTrue(origin.exists, "\(name): the drag origin does not exist.")
                let originFrame = origin.frame
                XCTAssertTrue(app.frame.intersects(originFrame),
                              "\(name): the drag origin is off screen: \(originFrame).")
                let startFraction: CGFloat = direction == .previous ? 0.15 : 0.85
                let startX = originFrame.minX + startFraction * originFrame.width
                // Keep the whole drag on screen for narrow origins (the date title).
                let edge = direction == .previous
                    ? app.frame.maxX - 1 - startX
                    : startX - app.frame.minX - 1
                let distance = min(0.6 * app.frame.width, edge)
                // A fast release can commit on the velocity branch, whose
                // minimum is 8% of the width; a slow drag must reach the
                // distance threshold.
                let minimumDistance: CGFloat = fast ? 0.08 * app.frame.width : 131.25
                XCTAssertGreaterThanOrEqual(distance, minimumDistance,
                                            "\(name): the clamped drag is below commit distance.")
                XCTAssertTrue(app.frame.contains(CGPoint(x: startX, y: originFrame.midY)),
                              "\(name): the drag start is outside the app frame.")

                if fast, direction == .next {
                    // The Previous button sits at the left edge, so a nextward
                    // drag has almost no runway; a fast fling still commits on
                    // velocity. Activating the button would go BACK a day, so
                    // landing on Today proves the pager won.
                    origin.swipeLeft(velocity: .fast)
                } else if fast {
                    let start = origin.coordinate(withNormalizedOffset: CGVector(dx: startFraction, dy: 0.5))
                    let end = start.withOffset(CGVector(dx: distance, dy: 0))
                    start.press(forDuration: 0.05, thenDragTo: end)
                } else {
                    XCTAssertTrue(dragDiaryPage(
                        from: origin, direction: direction, distance: distance,
                    ), "\(name): the drag could not be synthesised.")
                }

                assertNoScreen(name)
                dismissScreens()
                // Wait for the authoritative read before trusting the label.
                XCTAssertTrue(waitForFixtureState(timeout: Timeout.long) {
                    $0.logsGetAttempts == (baseline.logsGetAttempts ?? -1) + 1
                        && $0.logsGetCommits == (baseline.logsGetCommits ?? -1) + 1
                        && $0.logsGetInFlight == 0
                }, "\(name): expected exactly one logs GET; before=\(before) "
                    + "now=\(app.descendants(matching: .any)[Identifier.calendar].label).")
                let calendar = app.descendants(matching: .any)[Identifier.calendar]
                XCTAssertTrue(calendar.waitForExistence(timeout: Timeout.normal),
                              "\(name): the diary did not return.")
                let after = calendar.label
                XCTAssertNotEqual(after, before, "\(name): the day did not change.")
                if direction == .next {
                    XCTAssertTrue(isTodaySelected(),
                                  "\(name): the nextward drag did not page forward to Today.")
                }

                // Return to the starting day so the next case begins clean.
                for _ in 0 ..< 3 where !isTodaySelected() {
                    _ = tap(Identifier.nextDay)
                    _ = CalCoE2E.waitUntil(timeout: Timeout.normal) {
                        self.isTodaySelected()
                    }
                }
                XCTAssertTrue(isTodaySelected(), "\(name): the diary did not return to Today.")
                XCTAssertTrue(waitForFixtureState(timeout: Timeout.long) {
                    $0.logsGetInFlight == 0
                })
            }
        }

        try runCase("Add food origin", from: addFood)

        let calendar = app.descendants(matching: .any)[Identifier.calendar]
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        try runCase("Date title origin", from: calendar)

        if latestAvailable {
            XCTAssertTrue(revealDiaryTopControl(Identifier.calories))
            try runCase("Log latest origin", from: latest)
        }

        XCTAssertTrue(revealDiaryTopControl(Identifier.calories))
        try runCase("Add food fast release", from: addFood, fast: true)

        // On the historic day, the Previous button is itself a drag origin.
        XCTAssertTrue(tap(Identifier.previousDay))
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        let previous = app.descendants(matching: .any)[Identifier.previousDay]
        // Toward NEXT: activating the Previous button would go back a day, so a
        // page change proves the drag won rather than the button.
        try runCase("Previous button origin", from: previous)
    }

    func testDiaryDaySwipeShortDragAndForwardAtTodayAreInert() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))

        let baseline = try fixtureState()
        let todayLabel = app.descendants(matching: .any)[Identifier.calendar].label
        let summary = app.descendants(matching: .any)[Identifier.calories]

        // Short drag, slow and held (BRIEF C5): 60 < commitDistance at both widths.
        XCTAssertTrue(dragDiaryPage(
            from: summary, direction: .previous, distance: 60, hold: 1.0,
        ))
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, todayLabel)
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.descendants(matching: .any)["diary.preview.prev"].exists
                && !self.app.descendants(matching: .any)["diary.preview.next"].exists
        }, "A sub-threshold drag left a preview behind.")

        // Forward drag on Today: the inert direction.
        let summaryFrame = summary.frame
        let forwardStart = CGPoint(
            x: summaryFrame.minX + 0.85 * summaryFrame.width, y: summaryFrame.midY,
        )
        let forwardTravel = 0.6 * app.frame.width
        let forwardEnd = CGPoint(x: forwardStart.x - forwardTravel, y: forwardStart.y)
        XCTAssertTrue(app.frame.contains(forwardStart))
        XCTAssertTrue(app.frame.contains(forwardEnd))
        XCTAssertTrue(dragDiaryPage(
            from: summary, direction: .next, distance: forwardTravel, hold: 1.0,
        ))
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, todayLabel)
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.descendants(matching: .any)["diary.preview.next"].exists
        }, "The Today-forward drag left a next preview behind.")

        XCTAssertFalse(CalCoE2E.waitUntil(timeout: 1) {
            (try? self.fixtureState().logsGetAttempts) != baseline.logsGetAttempts
        }, "A sub-threshold or Today-forward drag issued a logs GET.")
        let after = try fixtureState()
        XCTAssertEqual(after.logsGetCommits, baseline.logsGetCommits)
        XCTAssertEqual(after.logsGetInFlight, 0)
    }

    func testDiaryDaySwipeDuringChangingDateFetchesOncePerCommit() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        try requireLogsGetHoldCapability()

        let baseline = try fixtureState()
        let historyDate = historicalDayDate(fromFixtureToday: baseline.today)
        let dayD = Self.isoDay(historyDate)
        let dayDMinus1Date = try XCTUnwrap(
            Calendar.current.date(byAdding: .day, value: -1, to: historyDate),
        )
        let dayDMinus1 = Self.isoDay(dayDMinus1Date)
        let header = app.descendants(matching: .any)["diary.dateNavigation"]
        XCTAssertTrue(header.waitForExistence(timeout: Timeout.normal))

        let armedD = try mockRequest(
            method: "POST", path: "/__qa/logs-get/arm",
            json: ["log_date": dayD, "changed_row": false],
        )
        XCTAssertEqual(armedD.status, 200)
        ownedLogsGetHold = true
        defer {
            if ownedLogsGetHold {
                try? mockRequest(method: "POST", path: "/__qa/logs-get/release")
                ownedLogsGetHold = false
            }
        }

        XCTAssertTrue(dragDiaryPage(
            from: header, direction: .previous, distance: 0.6 * app.frame.width,
        ))
        XCTAssertTrue(waitForFixtureState {
            $0.logsGetInFlight == 1
                && $0.logsGetAttempts == (baseline.logsGetAttempts ?? -1) + 1
        }, "The first date change was not parked.")
        let labelD = app.descendants(matching: .any)[Identifier.calendar].label

        // The arm is one-shot and was consumed by D's GET, so re-arm for D-1.
        let armedDMinus1 = try mockRequest(
            method: "POST", path: "/__qa/logs-get/arm",
            json: ["log_date": dayDMinus1, "changed_row": false],
        )
        XCTAssertEqual(armedDMinus1.status, 200)

        XCTAssertTrue(dragDiaryPage(
            from: header, direction: .previous, distance: 0.6 * app.frame.width,
        ))
        XCTAssertTrue(waitForFixtureState {
            $0.logsGetInFlight == 2
                && $0.logsGetAttempts == (baseline.logsGetAttempts ?? -1) + 2
        }, "A second drag during changingDate was blocked.")
        let labelDMinus1 = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertNotEqual(labelDMinus1, labelD, "The second drag did not change the day.")

        XCTAssertEqual(try mockRequest(
            method: "POST", path: "/__qa/logs-get/release",
        ).status, 200)
        ownedLogsGetHold = false

        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        XCTAssertTrue(waitForFixtureState(timeout: Timeout.long) {
            $0.logsGetInFlight == 0
                && $0.logsGetCommits == (baseline.logsGetCommits ?? -1) + 2
        }, "The two parked reads did not both commit.")

        // No wedge: a third drag must still read and commit.
        XCTAssertTrue(dragDiaryPage(
            from: header, direction: .previous, distance: 0.6 * app.frame.width,
        ))
        XCTAssertTrue(waitForFixtureState(timeout: Timeout.long) {
            $0.logsGetAttempts == (baseline.logsGetAttempts ?? -1) + 3
                && $0.logsGetCommits == (baseline.logsGetCommits ?? -1) + 3
                && $0.logsGetInFlight == 0
        }, "The pager wedged after two parked reads.")
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
    }

    func testDiaryDaySwipeFromScrolledListStartsIncomingAtTop() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        let baseline = try fixtureState()

        let list = try XCTUnwrap(scrollContainer(marker: Identifier.calories))
        // Scroll until the date header is gone; stop at the first such frame so
        // the meal heroes near the top stay on screen.
        for _ in 0 ..< 8 {
            if !app.descendants(matching: .any)["diary.dateNavigation"].isHittable {
                break
            }
            list.swipeUp()
        }
        let heroIDs = ["diary.section.lunch", "diary.section.dinner", "diary.section.breakfast"]
        let start = try XCTUnwrap(
            heroIDs.map { app.descendants(matching: .any)[$0] }
                .first { $0.exists && $0.frame.intersection(app.frame).height > 20 },
            "No meal hero was on screen after scrolling.",
        )
        XCTAssertTrue(dragDiaryPage(
            from: start, direction: .previous, distance: 0.6 * app.frame.width,
        ))

        // Do not use waitForSummary here: it scrolls to the top and would mask
        // an incoming page that inherited the outgoing scroll offset.
        XCTAssertTrue(waitForFixtureState {
            $0.logsGetCommits == (baseline.logsGetCommits ?? -1) + 1
                && $0.logsGetInFlight == 0
        }, "The drag from the scrolled list did not change the day.")

        let nav = app.descendants(matching: .any)["diary.dateNavigation"]
        XCTAssertTrue(nav.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(nav.isHittable, "The incoming page did not start at the top.")
        let breakfast = app.descendants(matching: .any)["diary.section.breakfast"]
        XCTAssertTrue(breakfast.waitForExistence(timeout: Timeout.normal))
        XCTAssertGreaterThan(breakfast.frame.intersection(app.frame).height, 0,
                             "The first section is not visible at the top of the incoming page.")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            guard let summary = self.readCalorieSummary() else { return false }
            return summary.logged == 800 && summary.remaining == 1200 && summary.goal == 2000
        }, "The incoming day's summary is not 800/1200/2000.")
    }

    func testDiaryContextMenuMoveToLunchWritesOncePut() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        try requireRowActionCapabilities()
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        let initial = try fixtureState()
        XCTAssertTrue(try XCTUnwrap(initial.logPutAttempts) == 0)
        XCTAssertEqual(initial.logPostAttempts, 0)
        XCTAssertEqual(initial.logDeleteAttempts, 0)
        XCTAssertTrue(swipeDiaryHeader(toNextDay: false))
        XCTAssertTrue(try waitForSummaryAndCommit(
            logged: 800, remaining: 1200, goal: 2000,
            baselineCommits: XCTUnwrap(initial.logsGetCommits),
        ))
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logsGetAttempts, (initial.logsGetAttempts ?? -1) + 1)
        XCTAssertEqual(baseline.logsGetCommits, (initial.logsGetCommits ?? -1) + 1)
        XCTAssertEqual(baseline.logPutAttempts, 0)
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        let dateLabel = app.descendants(matching: .any)[Identifier.calendar].label

        try moveRowViaContextMenu("hist-log-001", to: "lunch")
        let highlightedRow = app.buttons["diary.log.hist-log-001"]
        var observedHighlight = false
        for _ in 0 ..< 40 {
            if (highlightedRow.value as? String) == "Just logged" {
                observedHighlight = true
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(
            observedHighlight,
            "The moved row did not show its move highlight: value=\(String(describing: highlightedRow.value))",
        )
        XCTAssertEqual(app.buttons.matching(identifier: "diary.log.hist-log-001").count, 1)
        XCTAssertEqual(justLoggedDiaryRows().count, 1)
        let visibleFrame = highlightedRow.frame.intersection(app.frame)
        XCTAssertTrue(visibleFrame.width > 0 && visibleFrame.height > 0,
                      "The highlighted moved row was not visible.")
        let lunchSection = try XCTUnwrap(scrollToElement(
            "diary.section.lunch", marker: "diary.list", direction: .upward,
        ))
        let dinnerSection = try XCTUnwrap(scrollToElement(
            "diary.section.dinner", marker: "diary.list", direction: .upward,
        ))
        XCTAssertTrue(app.staticTexts["Lunch"].firstMatch.exists,
                      "The Lunch hero title is missing after the move.")
        XCTAssertTrue(app.staticTexts["diary.section.macros.lunch"].exists,
                      "The Lunch macro line is missing after the move.")
        let movedRowElement = try XCTUnwrap(app.buttons["diary.log.hist-log-001"].exists
            ? app.buttons["diary.log.hist-log-001"] : nil)
        XCTAssertTrue(lunchSection.exists && dinnerSection.exists)
        XCTAssertGreaterThan(movedRowElement.frame.minY, lunchSection.frame.maxY)
        XCTAssertLessThan(movedRowElement.frame.maxY, dinnerSection.frame.minY)

        XCTAssertTrue(waitForFixtureState {
            $0.logPutAttempts == 1 && $0.logCount == 8 && $0.logPostAttempts == 0
                && $0.logDeleteAttempts == 0
        })
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, dateLabel)
        let moved = try fixtureState()
        let historyDate = Self.isoDay(historicalDayDate(fromFixtureToday: baseline.today))
        let expectedIDs = Set((1 ... 8).map { String(format: "hist-log-%03d", $0) })
        let movedRow = try XCTUnwrap(fixtureLog(moved, id: "hist-log-001"))
        XCTAssertEqual(movedRow.date, historyDate)
        XCTAssertEqual(movedRow.mealSlot, "lunch")
        XCTAssertEqual(movedRow.amount, "100")
        XCTAssertEqual(movedRow.unit, "g")
        XCTAssertEqual(Set(moved.logs.map(\.id)), expectedIDs)
        XCTAssertEqual(
            moved.logs.filter { $0.id != movedRow.id }.sorted { $0.id < $1.id },
            baseline.logs.filter { $0.id != movedRow.id }.sorted { $0.id < $1.id },
        )
        XCTAssertEqual(moved.logPostAttempts, baseline.logPostAttempts)
        XCTAssertEqual(moved.logDeleteAttempts, baseline.logDeleteAttempts)
        try assertRowActionFixture(baseline, putAttempts: 1, posts: 0, deletes: 0, reads: 1)
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: 3) { self.justLoggedDiaryRows().isEmpty })
        let afterHighlight = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterHighlight.logPutAttempts), 1, "The move re-sent its PUT.")
    }

    func testDiaryContextMenuCopyToTodayWritesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        try requireRowActionCapabilities()
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000))
        let initial = try fixtureState()
        XCTAssertEqual(initial.logPostAttempts, 0)
        XCTAssertEqual(initial.batchInFlight, 0)
        XCTAssertTrue(swipeDiaryHeader(toNextDay: false))
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logsGetAttempts, (initial.logsGetAttempts ?? -1) + 1)
        XCTAssertEqual(baseline.logsGetCommits, (initial.logsGetCommits ?? -1) + 1)
        XCTAssertEqual(baseline.logPutAttempts, 0)
        XCTAssertEqual(baseline.logDeleteAttempts, 0)
        XCTAssertEqual(baseline.batchInFlight, 0)
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        let dateLabel = app.descendants(matching: .any)[Identifier.calendar].label

        try copyRowViaContextMenu("hist-log-001")
        XCTAssertTrue(waitForFixtureState {
            $0.logPostAttempts == 1 && $0.logDeleteAttempts == 0
                && $0.logPutAttempts == 0 && $0.logCount == 9
                && $0.logsGetAttempts == baseline.logsGetAttempts
                && $0.logsGetCommits == baseline.logsGetCommits
                && $0.logsGetInFlight == 0
                && $0.batchInFlight == 0
        })
        let copied = try fixtureState()
        let baselineIDs = Set(baseline.logs.map(\.id))
        let created = try XCTUnwrap(copied.logs.first { !baselineIDs.contains($0.id) })
        XCTAssertEqual(created.date, baseline.today)
        XCTAssertEqual(created.mealSlot, "breakfast")
        XCTAssertEqual(created.amount, "100")
        XCTAssertEqual(created.unit, "g")
        XCTAssertEqual(
            copied.logs.filter { baselineIDs.contains($0.id) }.map(\.id).sorted(),
            baseline.logs.map(\.id).sorted(),
        )
        XCTAssertEqual(
            copied.logs.filter { baselineIDs.contains($0.id) }.sorted { $0.id < $1.id },
            baseline.logs.sorted { $0.id < $1.id },
        )
        XCTAssertEqual(copied.batchInFlight, 0)
        XCTAssertFalse(try XCTUnwrap(copied.failLogPutOnce))
        XCTAssertFalse(try XCTUnwrap(copied.logPutFailOnceArmed))
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, dateLabel)

        XCTAssertTrue(tap(Identifier.nextDay))
        XCTAssertTrue(waitForSummary(logged: 100, remaining: 1900, goal: 2000))
        XCTAssertTrue(waitForFixtureState {
            $0.logsGetAttempts == (baseline.logsGetAttempts ?? -1) + 1
                && $0.logsGetCommits == (baseline.logsGetCommits ?? -1) + 1
                && $0.logsGetInFlight == 0
        })
        let todayState = try fixtureState()
        XCTAssertEqual(todayState.logCount, 9)
        XCTAssertEqual(todayState.batchInFlight, 0)
        XCTAssertTrue(todayState.logs.contains { $0.id == created.id })
        XCTAssertEqual(todayState.logPostAttempts, 1)
        XCTAssertEqual(todayState.logDeleteAttempts, 0)
        XCTAssertEqual(todayState.logPutAttempts, 0)
        XCTAssertEqual(
            Set(todayState.logs.map(\.id)),
            Set(baseline.logs.map(\.id)).union([created.id]),
        )
    }

    private func hittableCount(_ identifier: String) -> Int {
        app.descendants(matching: .any).matching(identifier: identifier)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count
    }

    private func isSignedInDiaryVisible() -> Bool {
        let calories = app.descendants(matching: .any)[Identifier.calories]
        let calendar = app.descendants(matching: .any)[Identifier.calendar]
        return calories.exists
            && calories.frame.width > 0
            && calories.frame.height > 0
            && calendar.exists
            && calendar.isHittable
    }

    private func isDiaryScreenReturned() -> Bool {
        let search = searchField()
        let context = app.descendants(matching: .any)["search.loggingContext"]
        let diaryList = app.collectionViews["diary.list"]
        return (!search.exists || !search.isHittable)
            && (!context.exists || !context.isHittable)
            && diaryList.exists
    }

    private func assertDiarySearchDismissed(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.isDiaryScreenReturned()
                && !self.searchField().exists
                && !self.app.segmentedControls["scopeBar"].exists
                && !self.app.keyboards.firstMatch.exists
        }, "Add food search or keyboard remained after returning to Diary.", file: file, line: line)
    }

    private func waitForJustLoggedDiaryRow(
        afterDismissing sheet: XCUIElement,
        timeout: TimeInterval,
    ) -> (identifier: String, value: String)? {
        var capturedRow: (identifier: String, value: String)?
        let found = CalCoE2E.waitUntil(timeout: timeout) {
            guard !sheet.exists, self.isDiaryScreenReturned() else { return false }
            let matches = self.justLoggedDiaryRows()
            guard matches.count == 1, let match = matches.first else { return false }
            let value = match.value as? String ?? ""
            guard value == "Just logged" else { return false }
            let identifier = match.identifier
            guard identifier.hasPrefix("diary.log.") else { return false }

            // The matching query is transient: it stops matching when the
            // two-second highlight clears. Capture its stable row identity and
            // check viewport geometry without asking XCTest to retry that
            // expiring predicate while resolving `isHittable`.
            let row = self.app.descendants(matching: .any)[identifier]
            guard row.exists else { return false }
            let visibleFrame = row.frame.intersection(self.app.frame)
            guard visibleFrame.width > 0, visibleFrame.height > 0 else { return false }
            capturedRow = (identifier, value)
            return true
        }
        return found ? capturedRow : nil
    }

    private func logQaAppleFromDiary() throws -> (
        baseline: FixtureState,
        created: FixtureState,
        newLog: FixtureLog,
        highlightedRow: XCUIElement,
    ) {
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log POST.")
        _ = try XCTUnwrap(baseline.logDeleteAttempts, "The log_delete_attempts diagnostic is absent.")

        guard let addFood = scrollToElement(
            Identifier.addFoodBreakfast,
            marker: Identifier.calories,
            direction: .upward,
        ) else {
            throw HarnessError(description: "The Diary Breakfast Add food control is not reachable.")
        }
        addFood.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["search.loggingContext"]
                .waitForExistence(timeout: Timeout.long),
            "Add food did not open Search.",
        )
        let field = try focusSearchField()
        field.typeText("apple")
        try submitNativeSearch()
        let result = app.buttons["search.result.qa-apple"]
        XCTAssertTrue(result.waitForExistence(timeout: Timeout.long), "The qa-apple result is missing.")
        result.tap()

        let sheet = app.descendants(matching: .any)["foodLog.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long),
                      "Food selection did not open the portion sheet.")
        let amountField = app.textFields["foodDetail.amount.field"]
        XCTAssertTrue(amountField.waitForExistence(timeout: Timeout.long),
                      "The portion sheet did not load.")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts,
                       "Opening the portion sheet wrote before Log.")
        let submit = try revealFanoutControl("foodLog.submit", marker: "foodDetail.amount.field")
        XCTAssertTrue(submit.isEnabled && submit.isHittable)
        submit.tap()

        let highlight = try XCTUnwrap(
            waitForJustLoggedDiaryRow(afterDismissing: sheet, timeout: 1.8),
            "The dismissed Add food sheet did not return a visible, highlighted Diary row.",
        )
        XCTAssertEqual(highlight.value, "Just logged")
        let highlightedRow = app.descendants(matching: .any)[highlight.identifier]
        XCTAssertTrue(highlightedRow.exists)
        let highlightedFrame = highlightedRow.frame.intersection(app.frame)
        XCTAssertGreaterThan(highlightedFrame.width, 0)
        XCTAssertGreaterThan(highlightedFrame.height, 0)

        let expectedLogsGetAttempts = try XCTUnwrap(baseline.logsGetAttempts) + 1
        let expectedLogsGetCommits = try XCTUnwrap(baseline.logsGetCommits) + 1
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            guard let state = try? self.fixtureState(),
                  let logsGetAttempts = state.logsGetAttempts,
                  let logsGetCommits = state.logsGetCommits,
                  let logsGetInFlight = state.logsGetInFlight
            else {
                return false
            }
            return state.logPostAttempts == baseline.logPostAttempts + 1
                && logsGetAttempts == expectedLogsGetAttempts
                && logsGetCommits == expectedLogsGetCommits
                && logsGetInFlight == 0
        }, "The explicit Log did not settle exactly one POST and one authoritative logs GET.")
        let created = try fixtureState()
        let baselineIDs = Set(baseline.logs.map(\.id))
        let newLogs = created.logs.filter { !baselineIDs.contains($0.id) }
        XCTAssertEqual(newLogs.count, 1, "Expected exactly one new fixture row by ID difference.")
        let newLog = try XCTUnwrap(newLogs.first)
        XCTAssertTrue(newLog.id.contains("new-log-"))
        XCTAssertEqual(newLog.date, baseline.today)
        XCTAssertEqual(newLog.mealSlot, "breakfast")
        XCTAssertEqual(newLog.amount, "100")
        XCTAssertEqual(newLog.unit, "g")
        XCTAssertEqual(highlightedRow.identifier, "diary.log.\(newLog.id)")
        return (baseline, created, newLog, highlightedRow)
    }

    private func justLoggedDiaryRows() -> [XCUIElement] {
        app.buttons.matching(NSPredicate(format: "value == %@", "Just logged"))
            .allElementsBoundByIndex.filter(\.exists)
    }

    private func isTodaySelected() -> Bool {
        let label = app.descendants(matching: .any)[Identifier.calendar].label
        return label.localizedCaseInsensitiveContains("today")
    }

    private func readCalorieSummary() -> CalorieSummary? {
        guard let summary = try? app.descendants(matching: .any)[Identifier.calories].snapshot()
        else { return nil }
        func descendants(_ node: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
            node.children.flatMap { [$0] + descendants($0) }
        }
        let nodes = descendants(summary)
        guard let remainingNode = nodes.first(where: { $0.identifier == Identifier.remaining }) else { return nil }
        let frame = remainingNode.frame
        let remainingFrame = frame.width > 0 && frame.height > 0 ? frame.insetBy(dx: -1, dy: -1) : nil

        // Logged is the only standalone integer leaf outside the remaining
        // subtree. The goal caption ("of 2,000 kcal") is not a pure integer.
        var loggedCandidates: [Int] = []
        var goalCandidates: [Int] = []
        // One immutable AX snapshot keeps the three numbers consistent and
        // avoids dozens of remote property reads per summary check.
        let texts = nodes.filter { $0.elementType == .staticText }
        for text in texts {
            let raw = text.label.isEmpty ? (text.value as? String ?? "") : text.label
            let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.identifier == Identifier.remaining {
                continue
            }
            if let frame = remainingFrame, frame.contains(text.frame) {
                continue
            }
            if label.localizedCaseInsensitiveContains("kcal"),
               label.localizedCaseInsensitiveContains("of ")
            {
                goalCandidates.append(contentsOf: Self.formattedIntegers(in: label))
                continue
            }
            if let value = Self.parseFormattedInteger(label) {
                loggedCandidates.append(value)
            }
        }
        guard loggedCandidates.count == 1, goalCandidates.count == 1 else { return nil }
        let remainingLabel = remainingNode.label.isEmpty
            ? (remainingNode.value as? String ?? "")
            : remainingNode.label
        guard let remaining = Self.formattedIntegers(in: remainingLabel).first else { return nil }
        return CalorieSummary(
            logged: loggedCandidates[0],
            remaining: remaining,
            goal: goalCandidates[0],
        )
    }

    private func readMacroLabel(_ identifier: String) -> String? {
        let node = app.descendants(matching: .any)[identifier]
        guard node.exists else { return nil }
        let label = node.label.isEmpty ? (node.value as? String ?? "") : node.label
        return label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : label
    }

    private func readMacroNumbers(_ identifier: String) -> (current: Int, target: Int)? {
        guard let label = readMacroLabel(identifier) else { return nil }
        let values = Self.formattedIntegers(in: label)
        guard values.count == 2 else { return nil }
        return (values[0], values[1])
    }

    /// Extracts every grouped-integer run from an AX label, independent of word
    /// boundaries (SwiftUI may combine children without an intervening space).
    private static func formattedIntegers(in text: String) -> [Int] {
        let separators: Set<Character> = [",", ".", " ", "\u{00A0}", "\u{202F}", "'"]
        var result: [Int] = []
        var current = ""
        for character in text {
            if ("0" ... "9").contains(character) || separators.contains(character) {
                current.append(character)
            } else {
                if let value = parseFormattedInteger(current) {
                    result.append(value)
                }
                current = ""
            }
        }
        if let value = parseFormattedInteger(current) {
            result.append(value)
        }
        return result
    }

    private static func parseFormattedInteger(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let separators: Set<Character> = [",", ".", " ", "\u{00A0}", "\u{202F}", "'"]
        guard trimmed.allSatisfy({ ("0" ... "9").contains($0) || separators.contains($0) }) else {
            return nil
        }
        let digits = trimmed.filter { ("0" ... "9").contains($0) }
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    private func waitForSummary(logged: Int, remaining: Int, goal: Int) -> Bool {
        // A scrolled-down lazy List detaches the summary cell, so a bare
        // existence check can never succeed there. Once the loaded List is
        // mounted, reveal the top before re-checking. During the placeholder
        // there is no summary or diary.list yet; keep waiting for the load.
        let found = CalCoE2E.waitUntil(timeout: Timeout.long) {
            if self.app.descendants(matching: .any)[Identifier.calories].exists {
                return true
            }
            guard self.app.collectionViews["diary.list"].exists else { return false }
            return self.revealDiaryTopControl(Identifier.calories)
                && self.app.descendants(matching: .any)[Identifier.calories].exists
        }
        guard found else { return false }
        // Another overlay can cover the List's default hit point while every
        // summary label remains visible. A collection view's hit point is not readiness.
        guard revealDiaryTopControl(Identifier.calories) else { return false }
        return CalCoE2E.waitUntil(timeout: Timeout.long) {
            guard let summary = self.readCalorieSummary() else { return false }
            return summary.logged == logged
                && summary.remaining == remaining
                && summary.goal == goal
        }
    }

    /// Waits for the exact summary and for the date change's authoritative read
    /// to commit. Cached content can show the numbers before the read settles.
    private func waitForSummaryAndCommit(
        logged: Int,
        remaining: Int,
        goal: Int,
        baselineCommits: Int,
        timeout: TimeInterval = Timeout.long,
    ) -> Bool {
        guard waitForSummary(logged: logged, remaining: remaining, goal: goal) else {
            return false
        }
        return waitForFixtureState(timeout: timeout) {
            $0.logsGetCommits == baselineCommits + 1 && $0.logsGetInFlight == 0
        }
    }

    private func selectMenuOption(_ label: String) -> Bool {
        let option = app.buttons.matching(
            NSPredicate(format: "label ==[c] %@", label),
        ).firstMatch
        guard option.waitForExistence(timeout: Timeout.short), option.isHittable else {
            return false
        }
        option.tap()
        return true
    }

    @discardableResult
    private func openDiaryMenuItem(_ identifier: String, label: String) -> Bool {
        guard tap(Identifier.menu) else { return false }
        let byIdentifier = app.buttons.matching(identifier: identifier)
        let byLabel = app.buttons.matching(NSPredicate(format: "label ==[c] %@", label))
        let matches: XCUIElementQuery
        if waitForHittableButton(byIdentifier) {
            matches = byIdentifier
        } else if waitForHittableButton(byLabel) {
            matches = byLabel
        } else {
            XCTFail("The \(label) menu item did not appear.\n\(app.debugDescription)")
            return false
        }
        let actionable = matches.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(actionable.count, 1, "Expected exactly one actionable \(label) menu item.")
        guard actionable.count == 1 else { return false }
        actionable[0].tap()
        return true
    }

    private func waitForHittableButton(_ matches: XCUIElementQuery) -> Bool {
        CalCoE2E.waitUntil(timeout: Timeout.short) {
            matches.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
        }
    }

    private enum CreationMenu {
        typealias Action = (identifier: String, label: String)

        static let searchTrigger = "search.add"
        static let searchTriggerLabel = "Add custom food log"
        static let searchHeader = "Create custom food log"
        static let searchActions: [Action] = [
            (identifier: "search.adHoc.enterManually", label: "Manually"),
            (identifier: "search.adHoc.createWithAI", label: "Using AI"),
        ]

        static let libraryTrigger = "library.add"
        static let libraryTriggerLabel = "Add"
        static let libraryHeader = "Create custom food"
        static let libraryActions: [Action] = [
            (identifier: "library.add.custom", label: "Manually"),
            (identifier: "library.createWithAI", label: "Using AI"),
        ]

        static let triggerLabels: [String: String] = [
            searchTrigger: searchTriggerLabel,
            libraryTrigger: libraryTriggerLabel,
        ]
    }

    private func assertCreationMenuTriggerLabel(
        _ trigger: String,
        expectedLabel: String,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws {
        let query = app.buttons.matching(identifier: trigger)
        _ = CalCoE2E.waitUntil(timeout: Timeout.long) {
            query.allElementsBoundByIndex.filter {
                $0.exists && $0.isHittable && $0.isEnabled
                    && $0.descendants(matching: .button).matching(identifier: trigger).count == 0
            }.count == 1
        }
        let leaves = query.allElementsBoundByIndex.filter {
            $0.exists && $0.isHittable && $0.isEnabled
                && $0.descendants(matching: .button).matching(identifier: trigger).count == 0
        }
        guard leaves.count == 1, let triggerElement = leaves.first else {
            XCTFail(
                "Expected one actionable \(trigger) menu trigger, found \(leaves.count).\n"
                    + app.debugDescription,
                file: file,
                line: line,
            )
            throw HarnessError(description: "Creation menu trigger \(trigger) missing.")
        }
        XCTAssertEqual(
            triggerElement.label,
            expectedLabel,
            "The \(trigger) menu trigger label changed.\n\(app.debugDescription)",
            file: file,
            line: line,
        )
    }

    private func openCreationMenu(
        trigger: String,
        header: String,
        actions: [CreationMenu.Action],
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws -> [String: XCUIElement] {
        guard let triggerLabel = CreationMenu.triggerLabels[trigger] else {
            XCTFail(
                "No expected label is defined for creation trigger \(trigger).\n\(app.debugDescription)",
                file: file,
                line: line,
            )
            throw HarnessError(description: "Unknown creation menu trigger \(trigger).")
        }
        try assertCreationMenuTriggerLabel(trigger, expectedLabel: triggerLabel, file: file, line: line)
        try tapFanoutButton(trigger)
        let headerElement = app.descendants(matching: .any).matching(
            NSPredicate(format: "label ==[c] %@", header),
        ).firstMatch
        guard headerElement.waitForExistence(timeout: Timeout.normal) else {
            XCTFail(
                "The \(trigger) menu header \(header) did not appear.\n\(app.debugDescription)",
                file: file,
                line: line,
            )
            throw HarnessError(description: "Creation menu header \(header) missing after \(trigger).")
        }
        var elements: [String: XCUIElement] = [:]
        for action in actions {
            let query = app.buttons.matching(identifier: action.identifier)
            _ = CalCoE2E.waitUntil(timeout: Timeout.normal) {
                query.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count == 1
            }
            let matches = query.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
            guard matches.count == 1, let element = matches.first else {
                XCTFail(
                    "Expected one actionable \(action.identifier) in the \(trigger) menu, "
                        + "found \(matches.count).\n\(app.debugDescription)",
                    file: file,
                    line: line,
                )
                throw HarnessError(description: "Creation menu action \(action.identifier) missing.")
            }
            XCTAssertEqual(
                element.label,
                action.label,
                "The \(action.identifier) menu label changed.\n\(app.debugDescription)",
                file: file,
                line: line,
            )
            elements[action.identifier] = element
        }
        return elements
    }

    private func tapCreationMenuAction(
        trigger: String,
        header: String,
        actions: [CreationMenu.Action],
        identifier: String,
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws {
        let elements = try openCreationMenu(
            trigger: trigger,
            header: header,
            actions: actions,
            file: file,
            line: line,
        )
        guard let action = elements[identifier] else {
            XCTFail(
                "The \(trigger) menu did not expose \(identifier).\n\(app.debugDescription)",
                file: file,
                line: line,
            )
            throw HarnessError(description: "Creation menu action \(identifier) missing.")
        }
        action.tap()
    }

    private func openSearchAdHocActionWithRaisedKeyboard(
        _ identifier: String,
        settledControls: [XCUIElement],
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws {
        let field = try focusSearchField()
        field.typeText("oats")
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: Timeout.normal),
            "The Search field did not raise the keyboard before \(identifier).\n\(app.debugDescription)",
            file: file,
            line: line,
        )
        try tapCreationMenuAction(
            trigger: CreationMenu.searchTrigger,
            header: CreationMenu.searchHeader,
            actions: CreationMenu.searchActions,
            identifier: identifier,
            file: file,
            line: line,
        )
        guard CalCoE2E.waitUntil(timeout: Timeout.long, condition: {
            settledControls.allSatisfy { $0.exists && $0.isHittable }
        }) else {
            XCTFail(
                "The \(identifier) sheet did not settle.\n\(app.debugDescription)",
                file: file,
                line: line,
            )
            throw HarnessError(description: "The \(identifier) sheet did not settle.")
        }
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            !self.app.keyboards.firstMatch.exists
        }) else {
            XCTFail(
                "The Search keyboard remained after \(identifier).\n\(app.debugDescription)",
                file: file,
                line: line,
            )
            throw HarnessError(description: "The Search keyboard remained after \(identifier).")
        }
        XCTAssertTrue(
            settledControls.allSatisfy { $0.exists && $0.isHittable },
            "The \(identifier) sheet lost its settled controls.\n\(app.debugDescription)",
            file: file,
            line: line,
        )
        XCTAssertFalse(
            app.keyboards.firstMatch.exists,
            "The Search keyboard returned after \(identifier).\n\(app.debugDescription)",
            file: file,
            line: line,
        )
    }

    private func dismissSearchCreationMenu(
        actions: [CreationMenu.Action],
        file: StaticString = #filePath,
        line: UInt = #line,
    ) throws {
        let context = app.descendants(matching: .any)["search.loggingContext"].firstMatch
        let outside = if context.exists, !context.frame.isEmpty {
            context.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5))
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.35))
        }
        outside.tap()
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            !actions.contains { action in
                self.app.buttons.matching(identifier: action.identifier)
                    .allElementsBoundByIndex
                    .contains { $0.exists && $0.isHittable }
            }
        }) else {
            XCTFail(
                "The Search creation menu did not dismiss after tapping outside.\n"
                    + app.debugDescription,
                file: file,
                line: line,
            )
            throw HarnessError(description: "Search creation menu did not dismiss after tapping outside.")
        }
    }

    @discardableResult
    private func setMacroMode(_ word: String) -> Bool {
        let toggle = app.descendants(matching: .any)[Identifier.macroMode]
        guard toggle.waitForExistence(timeout: Timeout.normal) else {
            XCTFail("The macro mode toggle is missing.")
            return false
        }
        for _ in 0 ..< 2 {
            if macroModeLabel(of: toggle).localizedCaseInsensitiveContains(word) {
                return true
            }
            guard toggle.isHittable else { return false }
            toggle.tap()
            _ = CalCoE2E.waitUntil(timeout: Timeout.short) {
                self.macroModeLabel(of: toggle).localizedCaseInsensitiveContains(word)
            }
        }
        let reached = macroModeLabel(of: toggle).localizedCaseInsensitiveContains(word)
        XCTAssertTrue(reached, "The macro mode toggle did not reach \(word).")
        return reached
    }

    private func macroModeLabel(of toggle: XCUIElement) -> String {
        toggle.label.isEmpty ? (toggle.value as? String ?? "") : toggle.label
    }

    private func openLatestBreakfastReview() throws {
        guard let latest = scrollToElement(
            Identifier.latestBreakfast,
            marker: Identifier.calories,
            direction: .upward,
        ) else {
            throw HarnessError(description: "The Breakfast Log latest control is not reachable.")
        }
        latest.tap()
        guard app.descendants(matching: .any)[Identifier.latestReview]
            .waitForExistence(timeout: Timeout.long)
        else {
            throw HarnessError(description: "Log latest did not open its review step.")
        }
    }

    private func assertHistoricalReviewItems() {
        for identifier in Identifier.historicalItemIDs {
            XCTAssertTrue(
                app.descendants(matching: .any)[identifier].exists,
                "The review is missing source item \(identifier).",
            )
        }
    }

    private func submitLatest() -> Bool {
        let button = app.buttons[Identifier.latestSubmit]
        guard button.waitForExistence(timeout: Timeout.normal),
              button.isHittable, button.isEnabled
        else {
            return false
        }
        button.tap()
        return true
    }

    private func waitForSubmitBusy() -> Bool {
        CalCoE2E.waitUntil(timeout: Timeout.normal) {
            let submit = self.app.buttons[Identifier.latestSubmit]
            let cancel = self.app.buttons[Identifier.latestCancel]
            return submit.exists && cancel.exists && !submit.isEnabled && !cancel.isEnabled
        }
    }

    private func waitForSubmitEnabled() -> Bool {
        CalCoE2E.waitUntil(timeout: Timeout.normal) {
            let submit = self.app.buttons[Identifier.latestSubmit]
            let cancel = self.app.buttons[Identifier.latestCancel]
            return submit.exists && cancel.exists && submit.isEnabled && cancel.isEnabled
        }
    }

    private func readSheetError() -> String? {
        let matches = app.staticTexts.matching(identifier: Identifier.sheetLatestError)
        XCTAssertEqual(
            matches.count, 1,
            "Expected exactly one review-error static text, not an inherited ID.",
        )
        guard matches.count == 1 else { return nil }
        let node = matches.element
        guard node.exists, node.frame.width > 0, node.frame.height > 0 else { return nil }
        let label = node.label.isEmpty ? (node.value as? String ?? "") : node.label
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func waitForFixtureState(
        timeout: TimeInterval = Timeout.normal,
        condition: @escaping (FixtureState) -> Bool,
    ) -> Bool {
        CalCoE2E.waitUntil(timeout: timeout) {
            guard let state = try? self.fixtureState() else { return false }
            return condition(state)
        }
    }

    private func assertExactMacroTotals(protein: Int, carbs: Int, fat: Int) {
        let expectations: [(String, Int, Int)] = [
            (Identifier.protein, protein, 150),
            (Identifier.carbs, carbs, 250),
            (Identifier.fat, fat, 70),
        ]
        for (identifier, current, target) in expectations {
            XCTAssertTrue(
                CalCoE2E.waitUntil(timeout: Timeout.normal) {
                    guard let macro = self.readMacroNumbers(identifier) else { return false }
                    return macro.current == current && macro.target == target
                },
                "\(identifier) did not settle at \(current)/\(target) g.",
            )
        }
    }

    private func assertCreatedBatchLogs(_ state: FixtureState, day: String) {
        let expectedIDs = ["batch-log-9", "batch-log-10"]
        for identifier in expectedIDs {
            XCTAssertTrue(
                state.logs.contains { $0.id == identifier },
                "\(identifier) was not created by the batch.",
            )
        }
        let created = state.logs.filter { expectedIDs.contains($0.id) }
        XCTAssertEqual(created.count, 2, "Expected exactly two created batch logs.")
        for log in created {
            XCTAssertEqual(log.date, day, "\(log.id) was not written to Today.")
            XCTAssertEqual(log.mealSlot, "breakfast", "\(log.id) used the wrong meal slot.")
            XCTAssertEqual(log.amount, "100", "\(log.id) lost the captured quantity.")
            XCTAssertEqual(log.unit, "g", "\(log.id) lost the captured unit.")
        }
    }

    private func diaryScrollHost() -> XCUIElement? {
        let loaded = app.collectionViews["diary.list"]
        if loaded.exists {
            return loaded
        }
        let loading = app.collectionViews["diary.loading"]
        return loading.exists ? loading : nil
    }

    private func scrollContainer(marker: String) -> XCUIElement? {
        let loaded = app.collectionViews["diary.list"]
        let loading = app.collectionViews["diary.loading"]
        // Diary helpers all use the summary as their marker; the lazy List owns
        // it even when the summary cell is detached. Editor/sheet `diary.*`
        // identifiers must keep their own scroll host.
        if marker == Identifier.calories {
            if loaded.exists {
                return loaded
            }
            if loading.exists {
                return loading
            }
        }
        let candidates = app.scrollViews.allElementsBoundByIndex
            + app.collectionViews.allElementsBoundByIndex
            + app.tables.allElementsBoundByIndex
        if let scoped = candidates.first(where: {
            $0.exists && ($0.identifier == marker || $0.descendants(matching: .any)[marker].exists)
        }) {
            return scoped
        }
        // Never fall back to a Diary scroll host for a non-Diary marker.
        return candidates.first {
            $0.exists && $0.identifier != "diary.list" && $0.identifier != "diary.loading"
        }
    }

    private func searchField() -> XCUIElement {
        app.searchFields.firstMatch
    }

    @discardableResult
    private func focusSearchField() throws -> XCUIElement {
        let field = searchField()
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            field.exists && field.isHittable
        }) else {
            throw HarnessError(description: "Native Search field is not reachable.\n\(app.debugDescription)")
        }
        field.tap()
        return field
    }

    private func selectSearchScope(_ title: String) throws {
        let button = app.segmentedControls["scopeBar"].buttons[title]
        if !button.exists || !button.isHittable {
            _ = try focusSearchField()
        }
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            button.exists && button.isHittable && button.isEnabled
        }) else {
            throw HarnessError(description: "Native Search scope \(title) is not reachable.\n\(app.debugDescription)")
        }
        if !button.isSelected {
            button.tap()
        }
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            button.exists && button.isSelected
        }) else {
            throw HarnessError(description: "Native Search scope \(title) was not selected.\n\(app.debugDescription)")
        }
    }

    private func submitNativeSearch() throws {
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            let search = keyboard.buttons.matching(
                NSPredicate(format: "label ==[c] %@", "Search"),
            ).firstMatch
            guard CalCoE2E.waitUntil(timeout: Timeout.short, condition: {
                search.exists && search.isHittable && search.isEnabled
            }) else {
                throw HarnessError(description: "Keyboard Search key is not actionable.\n\(app.debugDescription)")
            }
            search.tap()
        } else {
            searchField().typeText("\n")
        }
    }

    private func dismissSearchKeyboardIfNeeded(contentMarker: String) throws {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return }

        let hide = keyboard.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "hide keyboard"),
        ).firstMatch
        if hide.exists, hide.isHittable {
            hide.tap()
        } else if let scroll = scrollContainer(marker: contentMarker) {
            let visibleScrollFrame = scroll.frame.intersection(app.frame)
            let visibleKeyboardFrame = keyboard.frame.intersection(app.frame)
            let bottom = min(visibleScrollFrame.maxY, visibleKeyboardFrame.minY)
            if !visibleScrollFrame.isEmpty, bottom - visibleScrollFrame.minY > 50 {
                let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
                let horizontalPosition = visibleScrollFrame.midX - app.frame.minX
                let start = origin.withOffset(CGVector(
                    dx: horizontalPosition,
                    dy: visibleScrollFrame.minY + 20 - app.frame.minY,
                ))
                let end = origin.withOffset(CGVector(
                    dx: horizontalPosition,
                    dy: bottom + 45 - app.frame.minY,
                ))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
        }

        guard CalCoE2E.waitUntil(timeout: Timeout.short, condition: { !keyboard.exists }) else {
            throw HarnessError(description: "Native Search keyboard did not dismiss.\n\(app.debugDescription)")
        }
    }

    private func scrollToElement(
        _ identifier: String,
        marker: String,
        direction: ScrollDirection,
        maxSwipes: Int = 14,
    ) -> XCUIElement? {
        let element = app.descendants(matching: .any)[identifier]
        if element.exists, element.isHittable {
            return element
        }
        guard let container = scrollContainer(marker: marker) else {
            return element.exists ? element : nil
        }
        for _ in 0 ..< maxSwipes {
            switch direction {
            case .upward: container.swipeUp()
            case .down: container.swipeDown()
            }
            if element.exists, element.isHittable {
                return element
            }
        }
        return element.exists ? element : nil
    }

    private func collectHistoricalLogIDs(maxSwipes: Int = 18) -> Set<String> {
        let wanted = Set(Identifier.historicalLogIDs)
        var found: Set<String> = []
        guard let container = scrollContainer(marker: Identifier.calories) else { return found }
        for _ in 0 ..< maxSwipes {
            for identifier in wanted where !found.contains(identifier) {
                if app.descendants(matching: .any)[identifier].exists {
                    found.insert(identifier)
                }
            }
            if found == wanted {
                break
            }
            container.swipeUp()
        }
        return found
    }

    private func replaceGoalField(_ identifier: String, with value: String) -> Bool {
        guard let field = try? revealFanoutControl(identifier, marker: Identifier.settingsGoals),
              field.isHittable else { return false }
        return replaceFieldText(field, with: value)
    }

    private func goalFieldValue(_ identifier: String) -> String? {
        let field = app.textFields.matching(
            NSPredicate(format: "identifier ==[c] %@", identifier),
        ).firstMatch
        guard field.exists else { return nil }
        let value = (field.value as? String ?? field.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func revealDiaryTopControl(_ identifier: String) -> Bool {
        /// Asking a noninteractive SwiftUI summary Group for a hit point can
        /// spend XCTest's entire internal timeout resolving its List ancestor.
        /// Geometry is the visibility contract for this marker, not hittability.
        func isRevealed() -> Bool {
            if identifier == Identifier.calories {
                return isDiarySummaryFrameInViewport()
            }
            let control = app.descendants(matching: .any)[identifier]
            return control.exists && control.isHittable
        }
        let menu = app.buttons["diary.menu"]
        guard menu.exists, menu.isHittable else { return false }
        if isRevealed() {
            return true
        }
        guard CalCoE2E.waitUntil(timeout: 2, condition: {
            guard let list = self.diaryScrollHost() else { return false }
            let window = self.app.windows.firstMatch
            return self.app.buttons["diary.menu"].isHittable
                && window.exists && list.frame.intersects(window.frame)
        }) else { return false }
        for _ in 0 ..< 14 {
            guard app.buttons["diary.menu"].isHittable,
                  let list = diaryScrollHost()
            else { return false }
            list.swipeDown()
            if isRevealed() {
                return true
            }
        }
        return false
    }

    private func swipeDiaryHeader(toNextDay: Bool) -> Bool {
        guard revealDiaryTopControl(Identifier.calendar) else { return false }
        let header = app.descendants(matching: .any)["diary.dateNavigation"]
        XCTAssertTrue(
            header.waitForExistence(timeout: Timeout.normal),
            "The Diary date row is missing after revealing the header.",
        )
        XCTAssertTrue(header.isHittable, "The Diary date row is not hittable for a day swipe.")
        guard header.isHittable else { return false }
        if toNextDay {
            header.swipeLeft()
        } else {
            header.swipeRight()
        }
        return true
    }

    private enum PageDirection {
        case previous
        case next
    }

    /// Slow drag with a hold before release. The hold kills the release velocity,
    /// so the velocity branch cannot decide the outcome (BRIEF C5).
    @discardableResult
    private func dragDiaryPage(
        from element: XCUIElement,
        direction: PageDirection,
        distance: CGFloat,
        hold: TimeInterval = 1.0,
    ) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        guard frame.width > 0, frame.height > 0 else {
            XCTFail("Cannot synthesise a drag from \(element) with an empty frame.")
            return false
        }
        guard element.isHittable || app.frame.intersects(frame) else {
            XCTFail("The drag origin \(element) is neither hittable nor on screen: \(frame).")
            return false
        }
        // M1: start at the edge the finger travels away from, so a `.next`
        // drag crosses the page instead of leaving the screen immediately.
        let startFraction: CGFloat = direction == .previous ? 0.15 : 0.85
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: startFraction, dy: 0.5))
        let travel = direction == .previous ? distance : -distance
        let end = start.withOffset(CGVector(dx: travel, dy: 0))
        let startPoint = start.screenPoint
        let endPoint = CGPoint(x: startPoint.x + travel, y: startPoint.y)
        XCTAssertTrue(
            app.frame.contains(startPoint),
            "The drag start \(startPoint) leaves the app frame \(app.frame).",
        )
        XCTAssertTrue(
            app.frame.contains(endPoint),
            "The drag end \(endPoint) leaves the app frame \(app.frame).",
        )
        start.press(forDuration: 0.05, thenDragTo: end,
                    withVelocity: .slow, thenHoldForDuration: hold)
        return true
    }

    private func openGoalsFromDiary() {
        XCTAssertTrue(openDiaryMenuItem(Identifier.editGoals, label: "Edit goals"))
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsGoals]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(app.textFields[Identifier.settingsCalories].waitForExistence(timeout: Timeout.long))
    }

    private func openSlotsFromDiary() {
        XCTAssertTrue(openDiaryMenuItem(Identifier.manageSlots, label: "Manage meal slots"))
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsSlots]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.settingsRow(Identifier.settingsBreakfast) != nil
        })
    }

    private func backToSettingsRoot() throws {
        // On iPad the root list stays beside a single open setting, which has no Back.
        let root = app.descendants(matching: .any)[Identifier.settingsRoot].firstMatch
        if root.exists, root.isHittable {
            return
        }
        try tapSemanticBack(labels: ["Settings", "Back"])
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsRoot]
            .waitForExistence(timeout: Timeout.normal))
    }

    private func waitForSettingsSaveReturn() {
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsRoot]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsSaved]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertFalse(app.descendants(matching: .any)[Identifier.settingsGoals].exists)
        XCTAssertFalse(app.descendants(matching: .any)[Identifier.settingsSlots].exists)
    }

    private func settingsForm() -> XCUIElement? {
        let markers = [Identifier.settingsGoals, Identifier.settingsSlots]
        guard let marker = markers.first(where: {
            app.descendants(matching: .any)[$0].exists
        }) else { return nil }
        let candidates = app.collectionViews.allElementsBoundByIndex
            + app.tables.allElementsBoundByIndex
            + app.scrollViews.allElementsBoundByIndex
        return candidates.first { container in
            container.identifier == marker || container.descendants(matching: .any)[marker].exists
        }
    }

    private func settingsRow(_ identifier: String) -> XCUIElement? {
        guard let form = settingsForm() else { return nil }
        let predicate = NSPredicate(format: "identifier ==[c] %@", identifier)
        let matches = form.descendants(matching: .any)
            .matching(predicate)
            .allElementsBoundByIndex
            .filter(\.exists)
        guard !matches.isEmpty else { return nil }
        if let valued = matches.first(where: { slotToggleValue($0) != nil && $0.isHittable }) {
            return valued
        }
        return matches.first(where: { $0.isHittable }) ?? matches.first
    }

    private func slotToggleValue(_ element: XCUIElement) -> Bool? {
        let value = (element.value as? String ?? "").lowercased()
        if value == "1" || value == "true" || value == "on" {
            return true
        }
        if value == "0" || value == "false" || value == "off" {
            return false
        }
        return nil
    }

    private func canonicalTabElements(_ identifier: String) -> [XCUIElement] {
        let identified = app.descendants(matching: .any).matching(identifier: identifier)
            .allElementsBoundByIndex.filter {
                $0.exists && $0.frame.width > 0 && $0.frame.height > 0
                    && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        let matches: [XCUIElement]
        if identified.isEmpty, let label = tabLabel(for: identifier) {
            let labelPredicate = NSPredicate(format: "label == %@", label)
            matches = app.tabBars.buttons.matching(labelPredicate).allElementsBoundByIndex
                .filter {
                    $0.exists && $0.frame.width > 0 && $0.frame.height > 0
                        && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
        } else {
            matches = identified
        }
        var groups: [String: [XCUIElement]] = [:]
        for element in matches {
            let key = libraryDeleteFrameKey(element.frame) + "|" + element.label
            groups[key, default: []].append(element)
        }
        return groups.values.map { aliases in
            aliases.first(where: { $0.elementType == .button }) ?? aliases[0]
        }
    }

    private func settingsBarTop() -> CGFloat {
        var frames: [CGRect] = []
        let tabBar = app.tabBars.firstMatch
        if tabBar.exists {
            frames.append(tabBar.frame)
        }
        for identifier in ["app.tab.settings", Identifier.diaryTab,
                           "app.tab.library", "app.tab.search"]
        {
            frames.append(contentsOf: canonicalTabElements(identifier).map(\.frame))
        }
        let valid = frames.filter {
            $0.height > 0 && $0.height <= app.frame.height * 0.4
                && $0.minY > app.frame.midY
        }
        return valid.map(\.minY).min() ?? (app.frame.maxY - max(60, app.frame.height * 0.08))
    }

    private func settingsRowIsReachable(_ row: XCUIElement) -> Bool {
        guard row.exists, row.isHittable else { return false }
        let frame = row.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        return frame.minY >= app.frame.minY && frame.maxY <= settingsBarTop() - 8
    }

    @discardableResult
    private func scrollSettingsTo(_ identifier: String) -> XCUIElement? {
        if let row = settingsRow(identifier), settingsRowIsReachable(row) {
            return row
        }
        guard let form = settingsForm() else { return settingsRow(identifier) }
        for _ in 0 ..< 12 {
            form.swipeUp()
            if let row = settingsRow(identifier), settingsRowIsReachable(row) {
                return row
            }
        }
        for _ in 0 ..< 12 {
            form.swipeDown()
            if let row = settingsRow(identifier), settingsRowIsReachable(row) {
                return row
            }
        }
        return settingsRow(identifier)
    }

    private struct SettingsSwitch {
        let row: XCUIElement
        let control: XCUIElement
    }

    private func uniqueSettingsSwitch(_ identifier: String) -> SettingsSwitch? {
        _ = scrollSettingsTo(identifier)
        guard let form = settingsForm() else { return nil }
        let candidates = form.switches.matching(identifier: identifier)
            .allElementsBoundByIndex.filter(\.exists)
        let leaves = candidates.filter {
            $0.descendants(matching: .switch).matching(identifier: identifier).count == 0
        }
        let pool = leaves.isEmpty ? candidates : leaves
        guard pool.count == 1, let row = pool.first else { return nil }
        // SwiftUI gives the labelled wrapper the identifier, while its native
        // switch child may have none. Resolve by role inside that unique row,
        // not by label, frame, or an assumed trailing-edge tap point.
        let controls = ([row] + row.descendants(matching: .switch).allElementsBoundByIndex).filter {
            $0.exists && $0.descendants(matching: .switch).count == 0
        }
        guard controls.count == 1, let control = controls.first else { return nil }
        return SettingsSwitch(row: row, control: control)
    }

    /// SwiftUI can publish duplicate accessibility wrappers for the same
    /// Library row on some layouts; prefer leaf buttons so a single saved food
    /// is not counted twice.
    private func libraryFoodRows() -> [XCUIElement] {
        let predicate = NSPredicate(
            format: "identifier BEGINSWITH %@ AND NOT identifier ENDSWITH %@",
            "library.row.", ".delete",
        )
        let candidates = app.buttons.matching(predicate)
            .allElementsBoundByIndex.filter { element in
                element.exists && element.frame.width > 0 && element.frame.height > 0
            }
        let leaves = candidates.filter { element in
            element.descendants(matching: .button).matching(predicate).count == 0
        }
        return leaves.isEmpty ? candidates : leaves
    }

    private func slotToggleIsOn(_ identifier: String) -> Bool? {
        guard let toggle = uniqueSettingsSwitch(identifier) else { return nil }
        return slotToggleValue(toggle.control)
    }

    private func setSlotToggle(_ identifier: String, on desired: Bool) {
        guard let target = uniqueSettingsSwitch(identifier) else {
            XCTFail("The unique native switch \(identifier) is not reachable.")
            return
        }
        let toggle = target.control
        guard toggle.isEnabled else {
            XCTFail("The settings switch \(identifier) is disabled.")
            return
        }
        XCTAssertFalse(target.row.label.isEmpty, "The switch row \(identifier) lost its accessible meal-slot label.")
        guard toggle.isHittable else {
            XCTFail("The unique native switch \(identifier) is not hittable.")
            return
        }
        guard let current = slotToggleValue(toggle) else {
            XCTFail("The settings switch \(identifier) has no readable boolean value.")
            return
        }
        if current != desired {
            toggle.tap()
            XCTAssertTrue(
                CalCoE2E.waitUntil(timeout: Timeout.short) {
                    self.slotToggleValue(toggle) == desired
                },
                "The settings switch \(identifier) did not change from \(current) to \(desired): "
                    + "frame=\(toggle.frame), value=\(String(describing: toggle.value)).\n\(app.debugDescription)",
            )
        }
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.slotToggleIsOn(identifier) == desired
            },
            "The settings row \(identifier) did not reach \(desired).",
        )
    }

    /// SwiftUI gives a labelled form Toggle's wrapper the identifier while the
    /// native switch is a child, so tapping the wrapper is unreliable. Resolve
    /// the unique leaf switch, scroll it into view, then tap it and wait for the
    /// published value to change.
    @discardableResult
    private func setFormSwitch(
        _ identifier: String,
        on desired: Bool,
        marker: String,
    ) -> XCUIElement? {
        let row = scrollToElement(identifier, marker: marker, direction: .upward)
        XCTAssertNotNil(
            row,
            "The form switch \(identifier) is not reachable.\n\(app.debugDescription)",
        )
        let candidates = app.switches.matching(identifier: identifier)
            .allElementsBoundByIndex.filter(\.exists)
        let leaves = candidates.filter {
            $0.descendants(matching: .switch).matching(identifier: identifier).count == 0
        }
        let pool = leaves.isEmpty ? candidates : leaves
        let controls = pool.flatMap { candidate in
            ([candidate] + candidate.descendants(matching: .switch).allElementsBoundByIndex).filter {
                $0.exists && $0.descendants(matching: .switch).count == 0
            }
        }
        guard controls.count == 1, let control = controls.first else {
            XCTFail(
                "The unique native switch \(identifier) is not reachable: "
                    + "candidates=\(candidates.count), leaves=\(pool.count), "
                    + "controls=\(controls.count).\n\(app.debugDescription)",
            )
            return nil
        }
        guard control.isEnabled else {
            XCTFail("The form switch \(identifier) is disabled.")
            return nil
        }
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) { control.isHittable },
            "The form switch \(identifier) is not hittable.\n\(app.debugDescription)",
        )
        guard let current = slotToggleValue(control) else {
            XCTFail("The form switch \(identifier) has no readable boolean value.")
            return nil
        }
        if current != desired {
            control.tap()
            XCTAssertTrue(
                CalCoE2E.waitUntil(timeout: Timeout.short) {
                    self.slotToggleValue(control) == desired
                },
                "The form switch \(identifier) did not change from \(current) to \(desired): "
                    + "frame=\(control.frame), value=\(String(describing: control.value)).\n"
                    + app.debugDescription,
            )
        }
        return control
    }

    private func assertMacroModePercent() -> Bool {
        _ = waitForDiarySummaryVisible()
        let toggle = app.descendants(matching: .any)[Identifier.macroMode]
        guard toggle.exists, toggle.label.localizedCaseInsensitiveContains("Percent") else {
            return false
        }
        for identifier in [Identifier.protein, Identifier.carbs, Identifier.fat] {
            guard let label = readMacroLabel(identifier), label.contains("%") else { return false }
        }
        return true
    }

    private func assertDisabledEmptySectionsAbsentOnToday() -> Bool {
        guard revealDiaryTopControl(Identifier.calendar) else { return false }
        guard let container = scrollContainer(marker: Identifier.calories) else { return false }
        let disabled = [
            Identifier.addFoodBreakfast, Identifier.addFoodLunch,
            Identifier.latestBreakfast, Identifier.latestLunch,
        ]
        let enabled = Set([
            Identifier.addFoodDinner, Identifier.addFoodSnack, Identifier.addFoodLateNightSnack,
        ])
        var found: Set<String> = []
        for _ in 0 ..< 14 {
            for identifier in disabled where app.descendants(matching: .any)[identifier].exists {
                return false
            }
            for identifier in enabled {
                let control = app.descendants(matching: .any)[identifier]
                if control.exists, control.isHittable {
                    found.insert(identifier)
                }
            }
            if found == enabled {
                return true
            }
            container.swipeUp()
        }
        return false
    }

    private static func requireMockFixture() throws {
        let port = try Fixture.port()
        let baseURL = "http://127.0.0.1:\(port)"
        guard let url = URL(string: baseURL + "/__qa/health") else {
            throw HarnessError(description: "Invalid mandatory fixture URL: \(baseURL)")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let box = ResponseBox()
        let finished = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            box.data = data ?? Data()
            box.status = (response as? HTTPURLResponse)?.statusCode ?? -1
            box.error = error
            finished.signal()
        }.resume()
        guard finished.wait(timeout: .now() + 10) == .success else {
            throw HarnessError(description:
                "MANDATORY fixture unreachable: NativeCompletionQAMockServer.py did not "
                    + "answer at \(baseURL) within 10 seconds.")
        }
        if let error = box.error {
            throw HarnessError(description:
                "MANDATORY fixture unreachable: NativeCompletionQAMockServer.py is not "
                    + "running at \(baseURL): \(error)")
        }
        guard box.status == 200,
              let object = try? JSONSerialization.jsonObject(with: box.data) as? [String: Any],
              object["fixture"] as? String == Fixture.fixtureMarker
        else {
            throw HarnessError(description:
                "MANDATORY fixture mismatch: a service at \(baseURL) is not the "
                    + "NativeCompletionQAMockServer fixture.")
        }
    }

    private func requireBatchWriteCapabilities() throws {
        let response = try mockRequest(method: "GET", path: "/__qa/health")
        guard response.status == 200,
              let health = try? JSONDecoder().decode(FixtureHealth.self, from: response.data),
              health.fixture == Fixture.fixtureMarker,
              health.capabilities["fail_batch_once"] == true,
              health.capabilities["log_post_hold"] == true,
              !health.injectedTransientMessage.isEmpty
        else {
            throw HarnessError(description:
                "MANDATORY fixture capability missing: fail_batch_once and "
                    + "log_post_hold write capabilities were not advertised.")
        }
    }

    private func requireLogsGetHoldCapability() throws {
        let response = try mockRequest(method: "GET", path: "/__qa/health")
        guard response.status == 200,
              let health = try? JSONDecoder().decode(FixtureHealth.self, from: response.data),
              health.fixture == Fixture.fixtureMarker,
              health.capabilities["logs_get_hold"] == true
        else {
            throw HarnessError(description:
                "MANDATORY fixture capability missing: logs_get_hold for native pull refresh.")
        }
    }

    private func injectedTransientMessage() throws -> String {
        let response = try mockRequest(method: "GET", path: "/__qa/health")
        let health = try JSONDecoder().decode(FixtureHealth.self, from: response.data)
        guard !health.injectedTransientMessage.isEmpty else {
            throw HarnessError(description: "The fixture did not publish its transient message.")
        }
        return health.injectedTransientMessage
    }

    private func resetFixture(
        failBatchOnce: Bool = false,
        holdBatchPost: Bool = false,
        assistantEnabled: Bool = false,
        assistantSupportsImages: Bool = false,
        trackNutritionReads: Bool = false,
        failLogDeleteOnce: Bool = false,
        failLogPutOnce: Bool = false,
    ) throws {
        var body: [String: Any] = [
            "today": Self.isoDay(Date()),
            "log_post": "success",
            "seed_logs": true,
            "assistant_enabled": assistantEnabled,
            "assistant_supports_images": assistantSupportsImages,
        ]
        if failBatchOnce {
            body["fail_batch_once"] = true
        }
        if holdBatchPost {
            body["log_post_hold"] = true
        }
        if trackNutritionReads {
            body["track_nutrition_reads"] = true
        }
        if failLogDeleteOnce {
            body["fail_log_delete_once"] = true
        }
        if failLogPutOnce {
            body["fail_log_put_once"] = true
        }
        ownedBatchHold = holdBatchPost
        let response = try mockRequest(method: "POST", path: "/__qa/reset", json: body)
        guard response.status == 200 else {
            throw HarnessError(description: "The native QA fixture rejected its reset.")
        }
        try authenticateFixture()
    }

    private func resetFixtureLatestSlots401Once() throws {
        var body: [String: Any] = [
            "today": Self.isoDay(Date()),
            "log_post": "success",
            "seed_logs": true,
            "assistant_enabled": false,
            "latest_slots_401_once": true,
        ]
        let response = try mockRequest(method: "POST", path: "/__qa/reset", json: body)
        guard response.status == 200 else {
            throw HarnessError(description: "The native QA fixture rejected its 401 reset.")
        }
        try authenticateFixture()
    }

    private func authenticateFixture() throws {
        let response = try mockRequest(
            method: "POST",
            path: "/api/auth/login",
            json: ["username": Fixture.username, "password": Fixture.password],
        )
        guard response.status == 200,
              let setCookie = response.setCookie,
              let url = URL(string: Fixture.baseURL),
              let cookie = HTTPCookie.cookies(
                  withResponseHeaderFields: ["Set-Cookie": setCookie],
                  for: url,
              ).first(where: { $0.name == "calco_session" }),
              !cookie.value.isEmpty
        else {
            throw HarnessError(description:
                "Fixture login did not return a fresh calco_session cookie "
                    + "(HTTP \(response.status)).")
        }
        fixtureSessionCookie = cookie.value
    }

    private func parseFixtureState(_ data: Data) throws -> FixtureState {
        guard let object = try JSONSerialization.jsonObject(with: data)
            as? [String: Any]
        else {
            throw HarnessError(description: "The fixture returned malformed state.")
        }
        // Pull-refresh read and log-DELETE attempt diagnostics change on
        // legitimate requests. Remove only these additive counters from the
        // canonical domain snapshot; all domain fields stay compared exactly.
        var canonicalObject = object
        for key in ["logs_get_attempts", "logs_get_in_flight",
                    "logs_get_hold_armed", "logs_get_commits", "log_delete_attempts",
                    "log_put_attempts", "fail_log_put_once", "log_put_fail_once_armed",
                    "custom_food_delete_attempts", "meal_delete_attempts"]
        {
            canonicalObject.removeValue(forKey: key)
        }
        guard let canonicalData = try? JSONSerialization.data(
            withJSONObject: canonicalObject,
            options: [.sortedKeys],
        ),
            let canonical = String(data: canonicalData, encoding: .utf8)
        else {
            throw HarnessError(description: "The fixture returned malformed state.")
        }
        let payload = try? JSONDecoder().decode(FixtureStatePayload.self, from: data)
        return FixtureState(
            canonical: canonical,
            today: payload?.today ?? "",
            logCount: object["log_count"] as? Int ?? -1,
            logPostAttempts: object["log_post_attempts"] as? Int ?? -1,
            batchCommits: payload?.logBatchPostCommits ?? -1,
            batchInFlight: payload?.logBatchPostInFlight ?? -1,
            failBatchOnce: payload?.failBatchOnce ?? false,
            batchFailOnceArmed: payload?.batchFailOnceArmed ?? false,
            holdEnabled: payload?.logPostHold ?? false,
            epoch: payload?.fixtureEpoch ?? -1,
            logs: payload?.logs ?? [],
            typedGoalCalories: payload?.typedGoalCalories,
            nutritionDetailsRequestedDates: payload?.nutritionDetailsRequestedDates,
            mealCount: payload?.mealCount,
            mealCreateCount: payload?.mealCreateCount,
            mealUpdateCount: payload?.mealUpdateCount,
            mealDeleteCount: payload?.mealDeleteCount,
            mealDeleteAttempts: payload?.mealDeleteAttempts,
            customFoodDeleteAttempts: payload?.customFoodDeleteAttempts,
            logsGetAttempts: payload?.logsGetAttempts,
            logsGetInFlight: payload?.logsGetInFlight,
            logsGetHoldArmed: payload?.logsGetHoldArmed,
            logsGetCommits: payload?.logsGetCommits,
            logDeleteAttempts: payload?.logDeleteAttempts,
            failLogDeleteOnce: payload?.failLogDeleteOnce,
            logDeleteFailOnceArmed: payload?.logDeleteFailOnceArmed,
            logPutAttempts: payload?.logPutAttempts,
            failLogPutOnce: payload?.failLogPutOnce,
            logPutFailOnceArmed: payload?.logPutFailOnceArmed,
        )
    }

    private final class FixtureDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Data?
        func store(_ value: Data?) {
            lock.lock(); stored = value; lock.unlock()
        }

        func read() -> Data? {
            lock.lock(); defer { lock.unlock() }; return stored
        }
    }

    private func fixtureStateBackground() -> FixtureState? {
        guard let url = URL(string: Fixture.baseURL + "/__qa/state") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        let done = DispatchSemaphore(value: 0)
        let box = FixtureDataBox()
        URLSession.shared.dataTask(with: request) { data, _, _ in
            box.store(data)
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + 2) == .success, let data = box.read() else { return nil }
        return try? parseFixtureState(data)
    }

    private func fixtureState() throws -> FixtureState {
        let response = try mockRequest(method: "GET", path: "/__qa/state")
        XCTAssertEqual(response.status, 200, "The fixture state endpoint is unavailable.")
        return try parseFixtureState(response.data)
    }

    private func mockRequest(
        method: String,
        path: String,
        json: [String: Any]? = nil,
    ) throws -> MockResponse {
        guard let url = URL(string: Fixture.baseURL + path) else {
            throw HarnessError(description: "Invalid QA fixture URL: \(Fixture.baseURL + path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let box = ResponseBox()
        let expectation = expectation(description: "QA fixture \(method) \(path)")
        URLSession.shared.dataTask(with: request) { data, response, error in
            box.data = data ?? Data()
            let httpResponse = response as? HTTPURLResponse
            box.status = httpResponse?.statusCode ?? -1
            box.setCookie = httpResponse?.value(forHTTPHeaderField: "Set-Cookie")
            box.error = error
            expectation.fulfill()
        }.resume()
        wait(for: [expectation], timeout: 15)
        if let error = box.error {
            throw error
        }
        return MockResponse(status: box.status, data: box.data, setCookie: box.setCookie)
    }

    private struct FanoutBaseline {
        let state: FixtureState
        let day: String
        let calendarLabel: String
        let logsGetCommits: Int
    }

    private struct FanoutLibraryCounters: Decodable, Equatable {
        let foods: Int
        let creates: Int
        let updates: Int
        let deletes: Int

        enum CodingKeys: String, CodingKey {
            case foods = "custom_food_count"
            case creates = "custom_food_create_count"
            case updates = "custom_food_update_count"
            case deletes = "custom_food_delete_count"
        }
    }

    func testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce() throws {
        let baseline = try prepareHistoricalFanout()
        try openHistoricalFanoutSearch()
        let field = try focusSearchField()
        field.typeText("Native QA Meal")
        try submitNativeSearch()
        let mealRow = app.buttons["search.result.meal.qa-meal-1"]
        XCTAssertTrue(mealRow.waitForExistence(timeout: Timeout.long),
                      "The Native QA Meal result is missing.\n\(app.debugDescription)")
        mealRow.tap()
        try tapFanoutButton("meals.detail.openLog")
        let sheet = app.descendants(matching: .any)["meals.log.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long),
                      "Meals log sheet did not open.\n\(app.debugDescription)")
        XCTAssertEqual(app.textFields["foodDetail.amount.field"].value as? String, "100",
                       "Meals must retain the fixture's default 100 quantity.")
        try selectFanoutGramUnit()
        assertFanoutBreakfastSelection("Meals")

        // The fixture meal preview and its persisted readback now agree at the
        // default 100 g quantity. Keep asserting the authoritative saved row
        // separately after submission.
        let nutrients = [
            ("ENERGY_KCAL", "Calories", "100.00", "kcal"),
            ("PROTEIN_G", "Protein", "1.00", "g"),
            ("CARBS_G", "Carbohydrates", "20.00", "g"),
            ("FAT_G", "Fat", "0.50", "g"),
        ]
        func previewVisible() -> Bool {
            nutrients.allSatisfy { nutrient in
                ["name", "amount", "unit"].allSatisfy { column in
                    let leaves = sheet.staticTexts.matching(
                        identifier: "meals.log.nutrients.\(nutrient.0).\(column)",
                    )
                    return leaves.count == 1 && leaves.element(boundBy: 0).isHittable
                }
            }
        }
        let container = try XCTUnwrap(scrollContainer(marker: "foodDetail.amount.field"))
        for _ in 0 ..< 6 where !previewVisible() {
            container.swipeUp()
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { previewVisible() },
                      "The four exact meal preview nutrients are missing.")
        assertNutritionTable(scope: "meals.log.nutrients", expected: nutrients)
        captureVisual("meals-log-editor-preview")
        XCTAssertEqual(try fixtureState().canonical, baseline.state.canonical,
                       "Opening the Meals preview must not write.")
        try tapFanoutButton("meals.detail.log")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !sheet.exists },
                      "The meal log task did not dismiss after submission.")
        let recipeBacks = app.navigationBars.buttons.matching(
            NSPredicate(format: "label == %@", "My Meals"),
        ).allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(recipeBacks.count, 1,
                       "Expected one recipe Back action labelled My Meals.\n\(app.debugDescription)")
        try XCTUnwrap(recipeBacks.count == 1 ? recipeBacks.first : nil).tap()
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.normal),
            "Recipe Back did not reach the Meals list root.\n\(app.debugDescription)")
        captureVisual("meals-list")
        try tapFanoutButton("meals.close")
        try returnFromFanoutSearch()
        try assertHistoricalFanout(baseline, addedCalories: 100)
    }

    func testNativeDiaryLibraryMetadataSaveDoesNotRefreshOrMutateDiary() throws {
        let baseline = try prepareHistoricalFanout()
        let counters = try fanoutLibraryCounters()
        try tapFanoutButton("app.tab.library")
        selectLibrarySegment(0)
        XCTAssertTrue(app.descendants(matching: .any)["library.empty"]
            .waitForExistence(timeout: Timeout.long), "The reset Library should be empty.")
        captureVisual("library-empty")
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.add.custom",
        )
        let name = app.textFields["library.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long),
                      "Manual Library editor did not open.\n\(app.debugDescription)")
        name.tap()
        name.typeText("Historical metadata food")
        XCTAssertEqual(name.value as? String, "Historical metadata food",
                       "The manual editor did not retain the food name.")
        try dismissFanoutLibraryKeyboard()
        captureVisual("library-editor")
        for (code, value) in [("ENERGY_KCAL", "175"), ("PROTEIN_G", "10"),
                              ("CARBS_G", "20"), ("FAT_G", "5")]
        {
            let field = try revealFanoutControl("library.nutrient.\(code).field",
                                                marker: "library.editor.name")
            XCTAssertTrue(replaceFieldText(field, with: value),
                          "The nutrient \(code) field did not accept \(value).")
            XCTAssertEqual(field.value as? String, value, "Manual Library nutrient \(code) was not retained.")
            try dismissFanoutLibraryKeyboard()
        }
        XCTAssertEqual(try fixtureState().canonical, baseline.state.canonical,
                       "Editing metadata must not persist anything before Save.")
        XCTAssertEqual(try fanoutLibraryCounters(), counters, "The unsaved editor wrote custom-food metadata.")
        try dismissFanoutLibraryKeyboard()
        try tapFoodEditorToolbarSave()
        try returnToLibraryListAfterSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            let rows = self.libraryFoodRows()
            return rows.count == 1
                && rows.first?.exists == true
                && (rows.first?.label.contains("Historical metadata food") ?? false)
        }, "Exactly one named saved metadata row did not return to Library.\n\(app.debugDescription)")
        captureVisual("library-list-saved")
        let saved = try fanoutLibraryCounters()
        XCTAssertEqual(saved.foods, counters.foods + 1, "Manual Save must retain exactly one custom food.")
        XCTAssertEqual(saved.creates, counters.creates + 1, "Manual Save must issue exactly one create.")
        XCTAssertEqual(saved.updates, counters.updates, "Manual create must not update an existing food.")
        XCTAssertEqual(saved.deletes, counters.deletes, "Manual create must not delete any food.")
        try tapFanoutButton(Identifier.diaryTab)
        try assertHistoricalMetadataUnchanged(baseline)
        XCTAssertEqual(try fanoutLibraryCounters(), saved,
                       "Returning to Diary and inspecting Settings must not rewrite metadata.")
    }

    private func prepareHistoricalFanout() throws -> FanoutBaseline {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tap(Identifier.previousDay))
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        XCTAssertTrue(setMacroMode("Percent"))
        XCTAssertTrue(assertMacroModePercent())
        openSlotsFromDiary()
        for identifier in [Identifier.settingsBreakfast, Identifier.settingsLunch,
                           Identifier.settingsDinner, Identifier.settingsSnack]
        {
            setSlotToggle(identifier, on: true)
        }
        setSlotToggle(Identifier.settingsLateNightSnack, on: false)
        try tapFanoutButton(Identifier.settingsSlotsSave)
        waitForSettingsSaveReturn()
        try tapFanoutButton(Identifier.diaryTab)
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.descendants(matching: .any)[Identifier.settingsRoot].exists
        })
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000))
        let state = try fixtureState()
        let logsGetCommits = try XCTUnwrap(state.logsGetCommits, "Missing pre-mutation logs GET count.")
        XCTAssertEqual(state.logCount, 8)
        XCTAssertEqual(state.logs.count, 8)
        XCTAssertEqual(state.logPostAttempts, 0)
        XCTAssertEqual(state.typedGoalCalories, 2000)
        let day = Self.isoDay(historicalDayDate(fromFixtureToday: state.today))
        XCTAssertTrue(state.logs.allSatisfy { $0.date == day })
        let calendarLabel = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertFalse(calendarLabel.isEmpty)
        XCTAssertFalse(isTodaySelected())
        return FanoutBaseline(state: state, day: day, calendarLabel: calendarLabel, logsGetCommits: logsGetCommits)
    }

    private func openHistoricalFanoutSearch() throws {
        let add = try revealFanoutControl(Identifier.addFoodBreakfast, marker: Identifier.calories)
        add.tap()
        XCTAssertTrue(app.descendants(matching: .any)["search.loggingContext"]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.descendants(matching: .any)["search.loggingContext"].label.contains("Breakfast"))
    }

    private func returnFromFanoutSearch() throws {
        XCTAssertTrue(searchField().waitForExistence(timeout: Timeout.normal))
        try dismissSearchKeyboardIfNeeded(contentMarker: "search.loggingContext")
        let backs = app.navigationBars.buttons.matching(
            NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", "Back", "Diary"),
        ).allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(backs.count, 1, "Expected one semantic Search Back action.")
        try XCTUnwrap(backs.count == 1 ? backs.first : nil).tap()
    }

    private func assertHistoricalFanout(_ baseline: FanoutBaseline, addedCalories: Int) throws {
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.app.collectionViews["diary.list"].isHittable
                || self.isSignedInDiaryVisible()
        }, "The Diary did not return after the external mutation.")
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        XCTAssertTrue(waitForSummaryAndCommit(
            logged: 800 + addedCalories,
            remaining: 1200 - addedCalories,
            goal: 2000,
            baselineCommits: baseline.logsGetCommits,
        ))
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, baseline.calendarLabel)
        XCTAssertTrue(assertMacroModePercent(), "The mutation reset Percent macro mode.")
        let after = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(after.logsGetCommits), baseline.logsGetCommits + 1,
                       "External mutation must refresh Diary exactly once.")
        XCTAssertEqual(try XCTUnwrap(after.logsGetInFlight), 0,
                       "A logs GET is still parked after the external mutation.")

        XCTAssertEqual(after.logPostAttempts, baseline.state.logPostAttempts + 1,
                       "One external log submission must issue exactly one POST.")
        XCTAssertEqual(after.logCount, baseline.state.logCount + 1,
                       "One external log submission must persist exactly one row.")
        XCTAssertEqual(after.typedGoalCalories, baseline.state.typedGoalCalories,
                       "External logging changed the persisted goal.")
        XCTAssertEqual(after.batchCommits, baseline.state.batchCommits, "Expected an individual log write.")
        let originalIDs = Set(baseline.state.logs.map(\.id))
        let created = after.logs.filter { !originalIDs.contains($0.id) }
        XCTAssertEqual(created.count, 1)
        let log = try XCTUnwrap(created.count == 1 ? created.first : nil)
        XCTAssertEqual(log.date, baseline.day, "The POST lost the captured historical date.")
        XCTAssertEqual(log.mealSlot, "breakfast", "The POST lost exact captured slot breakfast.")
        XCTAssertEqual(log.amount, "100", "The POST lost exact quantity 100.")
        XCTAssertEqual(log.unit, "g", "The POST did not persist exact Gram code g.")
        for old in baseline.state.logs {
            let retained = try XCTUnwrap(after.logs.first { $0.id == old.id })
            XCTAssertEqual(retained.date, old.date)
            XCTAssertEqual(retained.mealSlot, old.mealSlot)
            XCTAssertEqual(retained.amount, old.amount)
            XCTAssertEqual(retained.unit, old.unit)
        }
        XCTAssertEqual(collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs))
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        let row = try revealFanoutControl("diary.log.\(log.id)", marker: Identifier.calories)
        XCTAssertTrue(row.exists && row.isHittable, "The authoritative new row is missing.")
        try assertFanoutSettingsPreserved(baseline, addedCalories: addedCalories,
                                          expectedLogsGetCommits: baseline.logsGetCommits + 1, state: after)
    }

    private func assertHistoricalMetadataUnchanged(_ baseline: FanoutBaseline) throws {
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.app.collectionViews["diary.list"].isHittable
                || self.isSignedInDiaryVisible()
        }, "Metadata Save did not return to the QA Diary.")
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar), "Historical calendar is unreachable.")
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000),
                      "Metadata Save changed the historical 800/1200/2000 summary.")
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, baseline.calendarLabel,
                       "Metadata Save changed the selected historical date.")
        XCTAssertTrue(assertMacroModePercent(), "Metadata Save reset Percent mode.")
        let metadataAfter = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(metadataAfter.logsGetCommits), baseline.logsGetCommits,
                       "A metadata-only Save must not refresh Diary.")
        XCTAssertEqual(try XCTUnwrap(metadataAfter.logsGetInFlight), 0,
                       "A logs GET is still parked after metadata Save.")
        let after = try fixtureState()
        XCTAssertEqual(after.logPostAttempts, baseline.state.logPostAttempts,
                       "Metadata Save must issue zero log POSTs.")
        XCTAssertEqual(after.logCount, 8, "Metadata Save must not add or remove a log.")
        XCTAssertEqual(after.logs.map(\.id), baseline.state.logs.map(\.id),
                       "Metadata Save changed the original eight log identities or order.")
        for old in baseline.state.logs {
            let retained = try XCTUnwrap(after.logs.first { $0.id == old.id }, "Missing history row \(old.id).")
            XCTAssertEqual(retained.date, old.date, "Metadata Save changed \(old.id)'s date.")
            XCTAssertEqual(retained.mealSlot, old.mealSlot, "Metadata Save changed \(old.id)'s slot.")
            XCTAssertEqual(retained.amount, old.amount, "Metadata Save changed \(old.id)'s amount.")
            XCTAssertEqual(retained.unit, old.unit, "Metadata Save changed \(old.id)'s unit.")
        }
        XCTAssertEqual(after.batchCommits, baseline.state.batchCommits, "Metadata Save committed a log batch.")
        XCTAssertEqual(after.typedGoalCalories, baseline.state.typedGoalCalories, "Metadata Save changed the goal.")
        XCTAssertEqual(collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs),
                       "Metadata Save did not retain all eight rendered historical rows.")
        try assertFanoutSettingsPreserved(baseline, addedCalories: 0,
                                          expectedLogsGetCommits: baseline.logsGetCommits, state: after)
    }

    private func assertFanoutSettingsPreserved(
        _ baseline: FanoutBaseline, addedCalories: Int, expectedLogsGetCommits: Int, state: FixtureState,
    ) throws {
        openGoalsFromDiary()
        for (identifier, expected) in [
            (Identifier.settingsCalories, "2000"), (Identifier.settingsProtein, "150"),
            (Identifier.settingsCarbs, "250"), (Identifier.settingsFat, "70"),
        ] {
            let field = try XCTUnwrap(scrollSettingsTo(identifier),
                                      "Cannot reveal goal \(identifier).\n\(app.debugDescription)")
            XCTAssertTrue(field.exists && field.isHittable,
                          "Goal \(identifier) is not reachable.\n\(app.debugDescription)")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
                self.goalFieldValue(identifier) == expected
            }, "Goal \(identifier) must remain exactly \(expected); "
                + "actual=\(String(describing: goalFieldValue(identifier))).\n" + app.debugDescription)
            XCTAssertEqual(goalFieldValue(identifier), expected,
                           "Goal \(identifier) changed.\n\(app.debugDescription)")
        }
        try backToSettingsRoot()
        XCTAssertTrue(tapTab("Diary"))
        openSlotsFromDiary()
        for identifier in [Identifier.settingsBreakfast, Identifier.settingsLunch,
                           Identifier.settingsDinner, Identifier.settingsSnack]
        {
            XCTAssertEqual(slotToggleIsOn(identifier), true)
        }
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsLateNightSnack), false)
        try backToSettingsRoot()
        try tapFanoutButton(Identifier.diaryTab)
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.descendants(matching: .any)[Identifier.settingsRoot].exists
        })
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        XCTAssertTrue(waitForSummary(logged: 800 + addedCalories,
                                     remaining: 1200 - addedCalories, goal: 2000))
        let settingsState = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(settingsState.logsGetCommits), expectedLogsGetCommits,
                       "Inspecting persisted Settings changed the expected Diary fetch count.")
        XCTAssertEqual(try XCTUnwrap(settingsState.logsGetInFlight), 0,
                       "A logs GET is still parked after inspecting Settings.")
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, baseline.calendarLabel)
        XCTAssertTrue(assertMacroModePercent())
        XCTAssertEqual(try fixtureState().canonical, state.canonical,
                       "Inspecting persisted Settings must not cause another mutation.")
    }

    private func fanoutLibraryCounters() throws -> FanoutLibraryCounters {
        let response = try mockRequest(method: "GET", path: "/__qa/state")
        XCTAssertEqual(response.status, 200)
        return try JSONDecoder().decode(FanoutLibraryCounters.self, from: response.data)
    }

    private func selectFanoutGramUnit(unitIdentifier: String = "foodDetail.unit.picker") throws {
        let identifier = unitIdentifier
        try tapFanoutButton(identifier)
        let option = app.buttons.matching(NSPredicate(format: "label == %@", "Gram"))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            option.allElementsBoundByIndex.contains { $0.exists && $0.isHittable && $0.isEnabled }
        }, "Expected exact fixture unit option Gram (code g). Picker: "
            + fanoutPickerDescription(identifier) + "\n" + app.debugDescription)
        XCTAssertTrue(selectMenuOption("Gram"),
                      "Could not select exact Gram option.\n\(app.debugDescription)")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
            let picker = self.app.buttons[identifier]
            guard picker.exists else { return false }
            let text = picker.label + " " + (picker.value as? String ?? "")
            return text.range(of: "(?:^|\\W)Gram(?:$|\\W)", options: .regularExpression) != nil
        }, "Unit selection did not settle at Gram (code g): " + fanoutPickerDescription(identifier))
    }

    private func fanoutPickerDescription(_ identifier: String) -> String {
        let picker = app.buttons[identifier]
        guard picker.exists else { return "\(identifier): missing" }
        return "\(identifier): label=\(picker.label), value=\(String(describing: picker.value)), "
            + "hittable=\(picker.isHittable), enabled=\(picker.isEnabled)"
    }

    private func assertFanoutBreakfastSelection(
        _ family: String,
        mealSlotIdentifier: String = "foodDetail.mealSlot.picker",
    ) {
        let identifier = mealSlotIdentifier
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            let picker = self.app.buttons[identifier]
            guard picker.exists else { return false }
            return [picker.label, picker.value as? String ?? ""].contains { text in
                text.range(of: "(?:^|\\W)Breakfast(?:$|\\W)", options: .regularExpression) != nil
            }
        }, "\(family) must retain exact Breakfast selection: " + fanoutPickerDescription(identifier)
            + "\n" + app.debugDescription)
    }

    private func tapFanoutButton(_ identifier: String) throws {
        if let label = tabLabel(for: identifier) {
            XCTAssertTrue(tapTab(label), "Expected one reachable \(label) tab.")
            return
        }
        let query = app.buttons.matching(identifier: identifier)
        func leaves() -> [XCUIElement] {
            query.allElementsBoundByIndex.filter {
                $0.exists && $0.isHittable && $0.isEnabled
                    && $0.descendants(matching: .button).matching(identifier: identifier).count == 0
            }
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { leaves().count == 1 },
                      "Expected one actionable leaf button: \(identifier); "
                          + "matches=\(query.count), actionableLeaves=\(leaves().count).\n"
                          + app.debugDescription)
        let buttons = leaves()
        try XCTUnwrap(buttons.count == 1 ? buttons.first : nil).tap()
    }

    private func revealFanoutControl(_ identifier: String, marker: String) throws -> XCUIElement {
        let element = app.descendants(matching: .any)[identifier]
        if element.exists, element.isHittable {
            return element
        }
        let container = try XCTUnwrap(scrollContainer(marker: marker))
        for _ in 0 ..< 14 {
            container.swipeUp()
            if element.exists, element.isHittable {
                return element
            }
        }
        for _ in 0 ..< 14 {
            container.swipeDown()
            if element.exists, element.isHittable {
                return element
            }
        }
        throw HarnessError(description: "Control \(identifier) is not reachable.\n\(app.debugDescription)")
    }

    private func dismissFanoutLibraryKeyboard() throws {
        if app.keyboards.firstMatch.exists {
            let ids = ["library.editor.keyboard.done", "library.adHoc.keyboard.done"]
            var doneID: String?
            if CalCoE2E.waitUntil(timeout: Timeout.short, condition: {
                doneID = ids.first {
                    self.app.buttons[$0].isHittable && self.app.buttons[$0].isEnabled
                }
                return doneID != nil
            }), let doneID {
                try tapFanoutButton(doneID)
                XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                    !self.app.keyboards.firstMatch.exists
                }, "The manual Library editor keyboard did not dismiss.\n\(app.debugDescription)")
            } else {
                // An undocked (floating) iPad keyboard has no accessory bar;
                // its own system Done pill sits at the screen's bottom-right
                // corner outside the app's button hierarchy, so tap it by
                // normalized coordinate when symbol queries miss it.
                let floatingDone = app.buttons["Done"].firstMatch
                if floatingDone.waitForExistence(timeout: Timeout.short), floatingDone.isHittable {
                    floatingDone.tap()
                } else {
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0.935, dy: 0.965)).tap()
                }
                // The floating keyboard's element lingers while its Done pill
                // shows; dismissal means the keypad keys are gone.
                XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                    !self.app.keyboards.firstMatch.buttons["5"].firstMatch.isHittable
                }, "The manual Library editor keyboard did not dismiss.\n\(app.debugDescription)")
            }
        } else {
            // iPadOS with hardware/external input has no software keyboard and
            // no Done accessory; callers still prove exact field values.
            XCTAssertFalse(app.keyboards.firstMatch.exists,
                           "An unexpected on-screen keyboard is present.\n\(app.debugDescription)")
        }
    }

    private static func isoDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private struct LatestSlotsDiagnosticPayload: Decodable {
        let today: String
        let logs: [FixtureLog]
        let logCount: Int
        let logPostAttempts: Int
        let logBatchPostCommits: Int
        let logBatchPostInFlight: Int
        let goalCalories: Int
        let latestSlotsReadAttempts: Int
        let latestSlots401Armed: Bool
        let latestSlots401Consumed: Int

        enum CodingKeys: String, CodingKey {
            case today, logs
            case logCount = "log_count"
            case logPostAttempts = "log_post_attempts"
            case logBatchPostCommits = "log_batch_post_commits"
            case logBatchPostInFlight = "log_batch_post_in_flight"
            case goalCalories = "goal_calories"
            case latestSlotsReadAttempts = "latest_slots_read_attempts"
            case latestSlots401Armed = "latest_slots_401_armed"
            case latestSlots401Consumed = "latest_slots_401_consumed"
        }
    }

    private struct LatestSlotsDiagnostics {
        let canonicalWithoutDiagnostics: String
        let today: String
        let goalCalories: Int
        let logCount: Int
        let logPostAttempts: Int
        let logBatchPostCommits: Int
        let logBatchPostInFlight: Int
        let logs: [FixtureLog]
        let latestSlotsReadAttempts: Int
        let latestSlots401Armed: Bool
        let latestSlots401Consumed: Int
    }

    private func requireLatestSlotsRead401Capability() throws {
        let response = try mockRequest(method: "GET", path: "/__qa/health")
        guard response.status == 200,
              let health = try? JSONDecoder().decode(FixtureHealth.self, from: response.data),
              health.fixture == Fixture.fixtureMarker,
              health.capabilities["latest_slots_read_401"] == true,
              !health.injectedTransientMessage.isEmpty
        else {
            let message = "The QA fixture does not advertise the required "
                + "latest_slots_read_401 diagnostic capability."
            XCTFail(message)
            throw HarnessError(description: message)
        }
    }

    private func latestSlotsDiagnostics() throws -> LatestSlotsDiagnostics {
        let response = try mockRequest(method: "GET", path: "/__qa/state")
        guard response.status == 200 else {
            throw HarnessError(description: "The fixture state endpoint was unavailable for diagnostics.")
        }
        let payload: LatestSlotsDiagnosticPayload
        do {
            payload = try JSONDecoder().decode(
                LatestSlotsDiagnosticPayload.self, from: response.data,
            )
        } catch {
            throw HarnessError(description: "The opt-in latest-slot diagnostics are absent: \(error)")
        }
        guard let object = try JSONSerialization.jsonObject(with: response.data)
            as? [String: Any]
        else {
            throw HarnessError(description: "The fixture returned malformed state for diagnostics.")
        }
        var domain = object
        domain.removeValue(forKey: "latest_slots_read_attempts")
        domain.removeValue(forKey: "latest_slots_401_armed")
        domain.removeValue(forKey: "latest_slots_401_consumed")
        for key in ["logs_get_attempts", "logs_get_in_flight",
                    "logs_get_hold_armed", "logs_get_commits", "log_delete_attempts",
                    "log_put_attempts", "fail_log_put_once", "log_put_fail_once_armed",
                    "custom_food_delete_attempts", "meal_delete_attempts"]
        {
            domain.removeValue(forKey: key)
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: domain, options: [.sortedKeys],
        ),
            let canonical = String(data: data, encoding: .utf8)
        else {
            throw HarnessError(description: "The fixture domain state could not be canonicalized.")
        }
        return LatestSlotsDiagnostics(
            canonicalWithoutDiagnostics: canonical,
            today: payload.today,
            goalCalories: payload.goalCalories,
            logCount: payload.logCount,
            logPostAttempts: payload.logPostAttempts,
            logBatchPostCommits: payload.logBatchPostCommits,
            logBatchPostInFlight: payload.logBatchPostInFlight,
            logs: payload.logs,
            latestSlotsReadAttempts: payload.latestSlotsReadAttempts,
            latestSlots401Armed: payload.latestSlots401Armed,
            latestSlots401Consumed: payload.latestSlots401Consumed,
        )
    }

    private func waitForLatestSlotsDiagnostics(
        timeout: TimeInterval = Timeout.long,
        condition: @escaping (LatestSlotsDiagnostics) -> Bool,
    ) -> Bool {
        CalCoE2E.waitUntil(timeout: timeout) {
            guard let state = try? self.latestSlotsDiagnostics() else { return false }
            return condition(state)
        }
    }

    private static func dateFromISODay(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)
    }

    private func assertDefaultGramModeAndTargets() throws {
        let toggle = app.descendants(matching: .any)[Identifier.macroMode]
        guard toggle.waitForExistence(timeout: Timeout.normal) else {
            throw HarnessError(description: "The macro mode toggle is missing.")
        }
        XCTAssertTrue(
            toggle.label.localizedCaseInsensitiveContains("Grams"),
            "The default macro mode must be Grams.",
        )
        for (identifier, target) in [
            (Identifier.protein, 150),
            (Identifier.carbs, 250),
            (Identifier.fat, 70),
        ] {
            guard let label = readMacroLabel(identifier) else {
                throw HarnessError(description: "\(identifier) was not readable.")
            }
            XCTAssertFalse(label.contains("%"), "\(identifier) must not show percent in default mode.")
            XCTAssertTrue(label.contains(" g"), "\(identifier) must show grams in default mode.")
            XCTAssertTrue(
                CalCoE2E.waitUntil(timeout: Timeout.normal) {
                    guard let macro = self.readMacroNumbers(identifier) else { return false }
                    return macro.current == 0 && macro.target == target
                },
                "\(identifier) did not retain the default 0/\(target) g target.",
            )
        }
    }

    private func assertDefaultGoalAndSlots() throws {
        openGoalsFromDiary()
        for (identifier, expected) in [
            (Identifier.settingsCalories, "2000"),
            (Identifier.settingsProtein, "150"),
            (Identifier.settingsCarbs, "250"),
            (Identifier.settingsFat, "70"),
        ] {
            XCTAssertNotNil(
                scrollSettingsTo(identifier),
                "The settings goal field \(identifier) was not bounded-revealed.",
            )
            XCTAssertEqual(goalFieldValue(identifier), expected,
                           "\(identifier) did not retain its exact default value.")
        }
        try backToSettingsRoot()
        XCTAssertTrue(tapTab("Diary"))
        openSlotsFromDiary()
        for identifier in [
            Identifier.settingsBreakfast, Identifier.settingsLunch,
            Identifier.settingsDinner, Identifier.settingsSnack,
            Identifier.settingsLateNightSnack,
        ] {
            XCTAssertEqual(slotToggleIsOn(identifier), true,
                           "\(identifier) must be enabled by default.")
        }
        try backToSettingsRoot()
        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsRoot].exists
            },
            "Settings root remained visible on Diary.",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.isSignedInDiaryVisible()
            },
            "The native Diary did not return after Settings.",
        )
    }

    func testNativeDiaryLatestBreakfastRead401ThenRealRelogin() throws {
        try requireLatestSlotsRead401Capability()
        try resetFixtureLatestSlots401Once()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")

        let baseline = try latestSlotsDiagnostics()
        XCTAssertEqual(baseline.latestSlotsReadAttempts, 0,
                       "No latest read may occur during launch bootstrap.")
        XCTAssertEqual(baseline.latestSlots401Consumed, 0,
                       "The 401 must not be consumed before the user tap.")
        XCTAssertTrue(baseline.latestSlots401Armed,
                      "The opt-in 401 fault was not armed by the reset.")

        guard let todayDate = Self.dateFromISODay(baseline.today),
              let historicalDate = Calendar(identifier: .gregorian)
              .date(byAdding: .day, value: -1, to: todayDate)
        else {
            throw HarnessError(description: "The fixture today is not an ISO local date.")
        }
        let historicalDay = Self.isoDay(historicalDate)
        XCTAssertEqual(baseline.today, Self.isoDay(Date()), "The fixture today drifted.")
        XCTAssertEqual(baseline.goalCalories, 2000, "The fixture goal must stay 2000.")
        XCTAssertEqual(baseline.logCount, 8, "Unexpected historical log baseline.")
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertEqual(baseline.logBatchPostCommits, 0, "The fixture already committed a batch.")
        XCTAssertEqual(baseline.logBatchPostInFlight, 0, "The fixture already has a parked POST.")

        let expectedLogs: [(String, String, String, String, String)] = [
            ("hist-log-001", historicalDay, "breakfast", "100", "g"),
            ("hist-log-002", historicalDay, "breakfast", "100", "g"),
            ("hist-log-003", historicalDay, "lunch", "100", "g"),
            ("hist-log-004", historicalDay, "lunch", "100", "g"),
            ("hist-log-005", historicalDay, "dinner", "100", "g"),
            ("hist-log-006", historicalDay, "dinner", "100", "g"),
            ("hist-log-007", historicalDay, "snack", "100", "g"),
            ("hist-log-008", historicalDay, "late_night_snack", "100", "g"),
        ]
        XCTAssertEqual(baseline.logs.count, expectedLogs.count,
                       "The exact historical log rows were not seeded.")
        for (index, expected) in expectedLogs.enumerated() {
            let log = baseline.logs[index]
            XCTAssertEqual(log.id, expected.0, "Log \(index) has the wrong ID.")
            XCTAssertEqual(log.date, expected.1, "Log \(index) has the wrong date.")
            XCTAssertEqual(log.mealSlot, expected.2, "Log \(index) has the wrong meal slot.")
            XCTAssertEqual(log.amount, expected.3, "Log \(index) has the wrong amount.")
            XCTAssertEqual(log.unit, expected.4, "Log \(index) has the wrong unit.")
        }

        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "The native screen marker is missing; the QA host is not active.",
        )
        XCTAssertTrue(isTodaySelected(), "Today was not the selected date at baseline.")
        let baselineSummary = try XCTUnwrap(readCalorieSummary(),
                                            "The calorie summary was not readable.")
        XCTAssertEqual(baselineSummary.logged, 0, "Today must start with 0 kcal logged.")
        XCTAssertEqual(baselineSummary.remaining, 2000, "Today must show 2000 kcal remaining.")
        XCTAssertEqual(baselineSummary.goal, 2000, "Today must show a 2000 kcal goal.")
        try assertDefaultGramModeAndTargets()
        try assertDefaultGoalAndSlots()

        guard let latest = scrollToElement(
            Identifier.latestBreakfast,
            marker: Identifier.calories,
            direction: .upward,
        ) else {
            XCTFail("The Breakfast Log latest control is not reachable.")
            return
        }
        latest.tap()

        XCTAssertTrue(
            waitForLatestSlotsDiagnostics {
                $0.latestSlots401Consumed == 1 && $0.latestSlotsReadAttempts == 1
            },
            "The latest read 401 was not consumed exactly once.",
        )
        let after401 = try latestSlotsDiagnostics()
        XCTAssertEqual(after401.latestSlots401Consumed, 1,
                       "The 401 must be consumed exactly once.")
        XCTAssertFalse(after401.latestSlots401Armed, "The 401 arm must be cleared.")
        XCTAssertEqual(after401.latestSlotsReadAttempts, 1,
                       "Latest read must not retry or prefetch.")
        XCTAssertEqual(after401.canonicalWithoutDiagnostics,
                       baseline.canonicalWithoutDiagnostics,
                       "The 401 fault mutated fixture domain state.")
        XCTAssertEqual(after401.logCount, 8, "The 401 fault changed the log count.")
        XCTAssertEqual(after401.logPostAttempts, 0, "The 401 fault wrote a log.")
        XCTAssertEqual(after401.logBatchPostCommits, 0, "The 401 fault committed a batch.")
        XCTAssertEqual(after401.goalCalories, 2000, "The 401 fault changed the goal.")

        XCTAssertTrue(CalCoE2E.waitForLogin(in: app, timeout: Timeout.long),
                      "The 401 did not return the app to the durable root login.")
        XCTAssertTrue(app.textFields["auth.login.username"].exists,
                      "The durable login username field is missing.")
        XCTAssertFalse(isSignedInDiaryVisible(),
                       "The native diary survived the expired session.")

        try signInFixture()
        CalCoE2E.dismissSavePasswordPromptWhenPresent(in: app, timeout: Timeout.short)
        XCTAssertTrue(CalCoE2E.waitForLoadedDiary(in: app, timeout: Timeout.long),
                      "Same-account relogin did not reach the diary.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.isSignedInDiaryVisible()
            },
            "The native diary marker is absent after relogin.",
        )
        CalCoE2E.dismissSavePasswordPrompt(in: app)
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.buttons["Not Now"].exists
            },
            "The Save Password sheet still covers the Diary after relogin.",
        )

        let afterRelogin = try latestSlotsDiagnostics()
        XCTAssertEqual(afterRelogin.latestSlotsReadAttempts, 1,
                       "Relogin bootstrap prefetched another latest read.")
        XCTAssertEqual(afterRelogin.latestSlots401Consumed, 1,
                       "Relogin consumed another 401.")
        XCTAssertFalse(afterRelogin.latestSlots401Armed,
                       "The consumed 401 was re-armed by relogin.")

        XCTAssertTrue(isTodaySelected(), "Today was not selected after relogin.")
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2000, goal: 2000),
            "Today did not restore to 0 / 2000 / 2000 after relogin.",
        )
        try assertDefaultGramModeAndTargets()
        try assertDefaultGoalAndSlots()

        let finalState = try latestSlotsDiagnostics()
        XCTAssertEqual(finalState.latestSlotsReadAttempts, 1,
                       "Inspecting Settings after relogin prefetched a latest read.")
        XCTAssertEqual(finalState.latestSlots401Consumed, 1,
                       "Inspecting Settings after relogin consumed another 401.")
        XCTAssertEqual(finalState.canonicalWithoutDiagnostics,
                       baseline.canonicalWithoutDiagnostics,
                       "Relogin mutated fixture domain state.")
        XCTAssertEqual(finalState.logCount, 8, "Historical logs must be retained.")
        XCTAssertEqual(finalState.logPostAttempts, 0, "No log POST may occur.")
        XCTAssertEqual(finalState.logBatchPostCommits, 0, "No batch commit may occur.")
        XCTAssertEqual(finalState.goalCalories, 2000, "The goal must stay 2000.")
        for (index, expected) in expectedLogs.enumerated() {
            let log = finalState.logs[index]
            XCTAssertEqual(log.id, expected.0, "Log \(index) identity changed.")
            XCTAssertEqual(log.date, expected.1, "Log \(index) date changed.")
            XCTAssertEqual(log.mealSlot, expected.2, "Log \(index) slot changed.")
            XCTAssertEqual(log.amount, expected.3, "Log \(index) amount changed.")
            XCTAssertEqual(log.unit, expected.4, "Log \(index) unit changed.")
        }
    }

    func testLibraryManualAndAssistantCreationRequireExplicitConfirm() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.createWithAI",
        )
        XCTAssertTrue(app.descendants(matching: .any)["assistant.status.disabled"]
            .waitForExistence(timeout: Timeout.long),
            "The disabled assistant gate did not render.")
        XCTAssertFalse(app.buttons["assistant.send"].exists,
                       "A disabled assistant exposed a draft-send control.")

        app = nil
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let beforeManual = try mockCounts()
        XCTAssertTrue(tapTab("Library"))
        selectLibrarySegment(0)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.add.custom",
        )
        let manualName = app.textFields["library.editor.name"]
        XCTAssertTrue(manualName.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(libraryCreationEditorExit().exists)
        manualName.tap()
        manualName.typeText("Discarded manual food")
        libraryCreationEditorExit().tap()
        try settleFoodEditorDiscard(confirm: false)
        XCTAssertEqual(manualName.value as? String, "Discarded manual food")
        libraryCreationEditorExit().tap()
        try settleFoodEditorDiscard(confirm: true)
        XCTAssertTrue(app.buttons["library.add"].waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(try mockCounts().foodCreates, beforeManual.foodCreates)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.add.custom",
        )
        XCTAssertTrue(manualName.waitForExistence(timeout: Timeout.normal))
        manualName.tap()
        manualName.typeText("Manual QA Food")
        XCTAssertEqual(beforeManual.foodCreates, try mockCounts().foodCreates,
                       "Typing a manual food wrote before Save.")
        try dismissFanoutLibraryKeyboard()
        for (code, value) in [("ENERGY_KCAL", "100"), ("PROTEIN_G", "4"),
                              ("CARBS_G", "10"), ("FAT_G", "2")]
        {
            let field = try revealFanoutControl("library.nutrient.\(code).field",
                                                marker: "library.editor.name")
            XCTAssertTrue(replaceFieldText(field, with: value),
                          "The required \(code) amount was not replaced.")
            XCTAssertEqual(field.value as? String, value,
                           "The required \(code) amount was not retained.")
            try dismissFanoutLibraryKeyboard()
        }
        try dismissFanoutLibraryKeyboard()
        try tapFoodEditorToolbarSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.mockCounts())?.foodCreates ?? -1 >= beforeManual.foodCreates + 1
        }, "Manual Save did not issue a food POST. "
            + "counts=\(String(describing: try? mockCounts())) "
            + "app=\(app.debugDescription)")
        // Keep the exact one-POST proof and report the actual counter if it
        // overshot (e.g. duplicated submission) rather than hiding it in a
        // timed-out equality poll.
        XCTAssertEqual(try mockCounts().foodCreates, beforeManual.foodCreates + 1,
                       "Manual Save did not issue exactly one food POST.")
        XCTAssertEqual(try mockCounts().logAttempts, beforeManual.logAttempts,
                       "A food save must not write a log.")

        app = nil
        try resetFixture(assistantEnabled: true)
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        XCTAssertTrue(tapTab("Library"))
        selectLibrarySegment(0)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.createWithAI",
        )
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"]
            .waitForExistence(timeout: Timeout.normal))
        sendAssistantPrompt("Draft a 100 g oat food with four macros for review.")
        sendAssistantPrompt("Keep the same food and macros for review.")
        sendAssistantPrompt("Keep that draft ready for review.")
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"].isHittable)
        XCTAssertTrue(app.buttons["assistant.send"].isHittable)
        XCTAssertTrue(app.staticTexts["Native QA AI Oats"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["assistant.draft.warnings"].exists)
        captureVisual("assistant-draft-review")
        let beforeAccept = try mockCounts()
        XCTAssertEqual(beforeAccept.draftRequests, baseline.draftRequests + 3)
        app.buttons["assistant.draft.accept"].tap()
        let name = app.textFields["library.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(name.value as? String, "Native QA AI Oats")
        XCTAssertTrue(app.navigationBars["Review custom food"].exists)
        XCTAssertEqual(try mockCounts().foodCreates, beforeAccept.foodCreates,
                       "Accepting the draft must not write a food.")
        XCTAssertEqual(try mockCounts().logAttempts, beforeAccept.logAttempts,
                       "Accepting the draft must not write a log.")
        XCTAssertTrue(replaceFieldText(name, with: "Discarded AI edit"))
        try tapFanoutButton("library.editor.back")
        try settleFoodEditorDiscard(confirm: false)
        XCTAssertEqual(name.value as? String, "Discarded AI edit")
        try tapFanoutButton("library.editor.back")
        try settleFoodEditorDiscard(confirm: true)
        let accept = app.buttons["assistant.draft.accept"]
        XCTAssertTrue(accept.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(try mockCounts().foodCreates, beforeAccept.foodCreates)
        XCTAssertEqual(try mockCounts().logAttempts, beforeAccept.logAttempts)
        accept.tap()
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(name.value as? String, "Native QA AI Oats")
        XCTAssertTrue(app.navigationBars["Review custom food"].exists)
        XCTAssertEqual(try mockCounts().foodCreates, beforeAccept.foodCreates)
        try tapFoodEditorToolbarSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.mockCounts())?.foodCreates == beforeAccept.foodCreates + 1
        }, "Explicit review did not issue exactly one food POST.")
        XCTAssertEqual(try mockCounts().foodCreates, beforeAccept.foodCreates + 1)
        XCTAssertEqual(try mockCounts().logAttempts, beforeAccept.logAttempts,
                       "A custom-food save must not write a log.")
        XCTAssertTrue(app.buttons["library.detail.edit"].waitForExistence(timeout: Timeout.long),
                      "Saving the accepted draft did not open the food detail.\n\(app.debugDescription)")
    }

    func testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(try waitForSummaryAndCommit(
            logged: 800, remaining: 1200, goal: 2000,
            baselineCommits: XCTUnwrap(baseline.logsGetCommits),
        ), "The historical day did not settle at 800 / 1200 / 2000.")
        XCTAssertTrue(
            waitForDiarySummaryVisible(),
            "The historical diary summary was not visible before Food detail.",
        )
        let historicalDay = Self.isoDay(historicalDayDate(fromFixtureToday: baseline.today))
        let preWriteState = try fixtureState()

        guard let addFood = scrollToElement(
            Identifier.addFoodBreakfast, marker: Identifier.calories, direction: .upward,
        ) else {
            XCTFail("The historical Breakfast Add food control is not reachable.")
            return
        }
        addFood.tap()
        XCTAssertTrue(app.descendants(matching: .any)["search.loggingContext"]
            .waitForExistence(timeout: Timeout.long), "Add food did not open Search.")
        let searchField = try focusSearchField()
        searchField.typeText("apple")
        try submitNativeSearch()
        let result = app.buttons["search.result.qa-apple"]
        XCTAssertTrue(result.waitForExistence(timeout: Timeout.long),
                      "The positive qa-apple result is missing.")
        result.tap()
        let sheet = app.descendants(matching: .any)["foodLog.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long),
                      "Food selection did not open the portion sheet.\n\(app.debugDescription)")
        let amountField = app.textFields["foodDetail.amount.field"]
        XCTAssertTrue(amountField.waitForExistence(timeout: Timeout.long),
                      "The portion sheet did not load.\n\(app.debugDescription)")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts,
                       "Opening or editing the portion sheet wrote before Log.")

        XCTAssertTrue(replaceFieldText(amountField, with: "150"),
                      "The 150 g amount was not retained.")
        try tapFanoutButton("logForm.keyboard.done")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
            !self.app.keyboards.firstMatch.exists
        }, "The amount keyboard did not dismiss before checking the portion controls.")
        try selectFanoutGramUnit(unitIdentifier: "foodDetail.unit.picker")
        assertFanoutBreakfastSelection(
            "FoodLog",
            mealSlotIdentifier: "foodDetail.mealSlot.picker",
        )
        let slotPicker = app.buttons["foodDetail.mealSlot.picker"]
        XCTAssertNotNil(scrollToElement(
            "foodDetail.mealSlot.picker",
            marker: "foodDetail.amount.field",
            direction: .down,
        ), "The meal-slot picker could not be scrolled into view.")
        XCTAssertTrue(slotPicker.waitForExistence(timeout: Timeout.normal) && slotPicker.isHittable,
                      "The meal-slot picker is not hittable before Log.")
        let energy = app.staticTexts["foodDetail.liveNutrition.energy"]
        XCTAssertNotNil(scrollToElement(
            "foodDetail.liveNutrition.energy",
            marker: "foodDetail.amount.field",
            direction: .upward,
        ), "The live portion energy preview could not be scrolled into view.")
        XCTAssertTrue(energy.waitForExistence(timeout: Timeout.long) && energy.isHittable,
                      "The live portion energy preview is missing or not visible.")
        XCTAssertTrue(energy.label.contains("150"),
                      "The live preview did not scale to the 150 g portion: \(energy.label)")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts,
                       "Amount/unit edits wrote before Log.")

        let details = app.buttons["foodLog.details"]
        XCTAssertNotNil(scrollToElement(
            "foodLog.details",
            marker: "foodDetail.amount.field",
            direction: .upward,
        ), "The read-only Nutrition details row could not be scrolled into view.")
        XCTAssertTrue(details.waitForExistence(timeout: Timeout.normal) && details.isHittable,
                      "The read-only Nutrition details row is missing.")
        let submitButton = app.buttons["foodLog.submit"]
        let form = try XCTUnwrap(scrollContainer(marker: "foodDetail.amount.field"))
        for _ in 0 ..< 6 where details.frame.intersects(submitButton.frame) {
            form.swipeUp()
        }
        XCTAssertTrue(
            !details.frame.intersects(submitButton.frame),
            "The Nutrition details link overlaps the pinned Log action.\n\(app.debugDescription)",
        )
        details.tap()
        XCTAssertTrue(app.staticTexts["foodDetail.header"].firstMatch
            .waitForExistence(timeout: Timeout.long),
            "The read-only food header is missing.")
        XCTAssertTrue(app.descendants(matching: .any)["foodDetail.nutritionPreview"]
            .waitForExistence(timeout: Timeout.long),
            "The read-only nutrient table is missing.")
        let detailBack = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(detailBack.waitForExistence(timeout: Timeout.normal) && detailBack.isHittable,
                      "The details page has no Back action.")
        detailBack.tap()
        XCTAssertTrue(amountField.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(amountField.value as? String, "150",
                       "Returning from Nutrition details lost the edited portion.")

        // The amount keyboard was dismissed before navigating to Nutrition
        // details; returning must not restore focus or cover the portion form.
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
            !self.app.keyboards.firstMatch.exists
        }, "Returning from Nutrition details unexpectedly restored the keyboard.")
        XCTAssertFalse(app.keyboards.firstMatch.exists,
                       "An on-screen keyboard is still covering the Log form.")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
            let field = self.app.textFields["foodDetail.amount.field"]
            guard field.exists else { return false }
            let visible = field.frame.intersection(self.app.frame)
            return visible.width > 0 && visible.height > 0
        }, "The portion amount field is not in the visible viewport before capture.")
        captureVisual("food-log-portion-form")
        let submit = try revealFanoutControl("foodLog.submit", marker: "foodDetail.amount.field")
        XCTAssertTrue(submit.isHittable && submit.isEnabled,
                      "foodLog.submit is not an actionable Log control.")
        captureVisual("food-log-confirm")
        submit.tap()
        let highlight = try XCTUnwrap(
            waitForJustLoggedDiaryRow(afterDismissing: sheet, timeout: 1.8),
            "The dismissed portion sheet did not return a visible, highlighted row to Diary.",
        )
        XCTAssertEqual(highlight.value, "Just logged")
        let highlightedRow = app.descendants(matching: .any)[highlight.identifier]
        XCTAssertTrue(highlightedRow.exists)
        let highlightedFrame = highlightedRow.frame.intersection(app.frame)
        XCTAssertGreaterThan(
            highlightedFrame.width,
            0,
            "The new Diary row was not scrolled into the visible viewport.",
        )
        XCTAssertGreaterThan(highlightedFrame.height, 0)
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.fixtureState())?.logPostAttempts == baseline.logPostAttempts + 1
        }, "The explicit Log did not issue exactly one POST.")
        let created = try fixtureState()
        XCTAssertEqual(created.logCount, baseline.logCount + 1,
                       "Log did not persist exactly one row.")
        let baselineIDs = Set(baseline.logs.map(\.id))
        let newLogs = created.logs.filter { !baselineIDs.contains($0.id) }
        XCTAssertEqual(newLogs.count, 1,
                       "Expected exactly one new row by ID difference, not by list order.")
        guard let log = newLogs.first else {
            XCTFail("The explicitly logged row was not written.")
            return
        }
        XCTAssertEqual(highlightedRow.identifier, "diary.log.\(log.id)")
        XCTAssertTrue(log.id.contains("new-log-"),
                      "The new row does not carry the POST-created ID prefix.")
        XCTAssertEqual(log.date, historicalDay, "The POST lost the captured historical date.")
        XCTAssertEqual(log.mealSlot, "breakfast", "The POST lost the captured Breakfast slot.")
        XCTAssertEqual(log.amount, "150", "The POST lost the edited 150 g amount.")
        XCTAssertEqual(log.unit, "g", "The POST lost the selected Gram unit.")

        XCTAssertFalse(sheet.exists, "The portion sheet remained presented after logging.")
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The returned historical calendar is unreachable.")
        XCTAssertTrue(isSignedInDiaryVisible(),
                      "The returned Diary calendar is not genuinely visible.")
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.calendar].isHittable,
                      "The returned calendar is not genuinely hittable.")
        XCTAssertFalse(isTodaySelected(), "Log changed the selected day to Today.")
        XCTAssertTrue(waitForSummary(logged: 950, remaining: 1050, goal: 2000),
                      "The Diary did not reconcile the 150 kcal log.")
        let postWriteState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(postWriteState.logsGetAttempts), try XCTUnwrap(preWriteState.logsGetAttempts) + 1,
            "The explicit Log refresh must trigger exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postWriteState.logsGetCommits), try XCTUnwrap(preWriteState.logsGetCommits) + 1,
            "The explicit Log refresh must complete exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postWriteState.logsGetInFlight), 0,
            "A logs GET is still parked after the explicit Log.",
        )
        captureDiarySummaryVisual("diary-after-food-detail-log")
    }

    func testDiaryAddFoodLogHighlightsRowAndRefreshesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let result = try logQaAppleFromDiary()
        let baseline = result.baseline
        let created = result.created

        XCTAssertEqual(created.logCount, baseline.logCount + 1)
        XCTAssertEqual(created.logPostAttempts, baseline.logPostAttempts + 1)
        XCTAssertEqual(
            try XCTUnwrap(created.logsGetAttempts),
            try XCTUnwrap(baseline.logsGetAttempts) + 1,
            "The visible log mutation must trigger one authoritative Diary read.",
        )
        XCTAssertEqual(
            try XCTUnwrap(created.logsGetCommits),
            try XCTUnwrap(baseline.logsGetCommits) + 1,
            "The visible log mutation must complete one authoritative Diary read.",
        )
        XCTAssertEqual(try XCTUnwrap(created.logDeleteAttempts), try XCTUnwrap(baseline.logDeleteAttempts))
        XCTAssertEqual(result.newLog.date, baseline.today)
        XCTAssertEqual(result.newLog.mealSlot, "breakfast")
        XCTAssertEqual(result.newLog.amount, "100")
        XCTAssertEqual(result.newLog.unit, "g")
        XCTAssertEqual(result.highlightedRow.identifier, "diary.log.\(result.newLog.id)")
        XCTAssertTrue(result.highlightedRow.exists, "The newly logged row is not visible.")
        assertDiarySearchDismissed()
    }

    func testDiaryAddFoodBackAndBarcodeLogDismissSearch() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try fixtureState()
        let context = app.descendants(matching: .any)["search.loggingContext"]
        func openAddFood() throws {
            try XCTUnwrap(scrollToElement(
                Identifier.addFoodBreakfast,
                marker: Identifier.calories,
                direction: .upward,
            )).tap()
            XCTAssertTrue(context.waitForExistence(timeout: Timeout.long))
        }

        try openAddFood()
        _ = try focusSearchField()
        try tapSemanticBack()
        assertDiarySearchDismissed()

        try openAddFood()
        try openScanner()
        assertBarcodePairEqualWidth()
        captureVisual("add-food-barcode-pair")
        try submitBarcode("0123456789012", captureKeyboardVisual: true)
        let sheet = app.descendants(matching: .any)["foodLog.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long))
        let note = app.descendants(matching: .any)["foodLog.lookupNote"]
        XCTAssertTrue(note.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(note.label, "Imported from Open Food Facts")
        try tapFanoutButton("foodLog.cancel")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !sheet.exists })
        XCTAssertTrue(context.exists)
        XCTAssertFalse(barcodeField().exists,
                       "Cancelling the log sheet must not re-present the scanner.")
        XCTAssertNotEqual(searchField().value as? String, "0123456789012",
                          "The scanner must not write the barcode into the search field.")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts)

        try openScanner()
        try submitBarcode("0123456789012")
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long))
        try revealFanoutControl("foodLog.submit", marker: "foodDetail.amount.field").tap()
        assertDiarySearchDismissed()
        let logged = try fixtureState()
        XCTAssertEqual(logged.logPostAttempts, baseline.logPostAttempts + 1)
        XCTAssertEqual(logged.logCount, baseline.logCount + 1)
    }

    /// The Library segment switch keeps Meals at its root without hub navigation.
    func testLibraryMealsSegmentHasNoBackAndKeepsState() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(1)
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.long), "The Meals list did not load.")
        XCTAssertEqual(hittableCount("meals.library.back"), 0)
        XCTAssertEqual(hittableCount("meals.close"), 0)
        XCTAssertTrue(tap("meals.list.row.qa-meal-1"), "The fixture meal detail did not open.")
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.normal), "The fixture meal detail is not visible.")
        XCTAssertTrue(tapTab("Diary"), "The Diary tab is not reachable from meal detail.")
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable after Diary.")
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.normal), "Switching tabs lost the fixture meal detail.")
        let detailBack = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(detailBack.waitForExistence(timeout: Timeout.normal), "The meal detail has no Back control.")
        detailBack.tap()
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.normal), "The Meals root did not return after popping detail.")
        XCTAssertEqual(hittableCount("meals.library.back"), 0)
        XCTAssertEqual(hittableCount("meals.close"), 0)
        selectLibrarySegment(0)
        XCTAssertTrue(app.descendants(matching: .any)["library.list"]
            .waitForExistence(timeout: Timeout.normal), "The Foods root did not load.")
        selectLibrarySegment(1)
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.normal), "The Meals root did not return after switching segments.")
        XCTAssertEqual(hittableCount("meals.library.back"), 0)
        XCTAssertEqual(hittableCount("meals.close"), 0)
    }

    /// Library list swipes delete only after confirmation and never replay the
    /// DELETE; Meals search is name-only with a no-match state, and meal swipe
    /// Edit/Delete stay at the root.
    func testLibrarySwipeDeleteAndMealSearch() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baselineCounts = try mockCounts()
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)
        XCTAssertTrue(app.descendants(matching: .any)["library.empty"]
            .waitForExistence(timeout: Timeout.long),
            "The reset Library should be empty.")
        let foodID = try createLibraryFoodForSwipeJourney(named: "Swipe QA Food")

        let beforeDeleteCounts = try mockCounts()
        let beforeAttempts = try XCTUnwrap(beforeDeleteCounts.customFoodDeleteAttempts,
                                           "Missing custom-food delete attempt diagnostics.")
        let beforeMealAttempts = try XCTUnwrap(beforeDeleteCounts.mealDeleteAttempts,
                                               "Missing meal delete attempt diagnostics.")
        let beforeLibrary = try fanoutLibraryCounters()
        let beforeState = try fixtureState()
        XCTAssertEqual(beforeLibrary.foods, 1)
        XCTAssertEqual(beforeLibrary.creates, 1)
        func assertMetadataOnlyBoundary() throws {
            let current = try fixtureState()
            XCTAssertEqual(current.logs, beforeState.logs)
            XCTAssertEqual(current.logPostAttempts, beforeState.logPostAttempts)
            XCTAssertEqual(try XCTUnwrap(current.logPutAttempts), try XCTUnwrap(beforeState.logPutAttempts))
            XCTAssertEqual(try XCTUnwrap(current.logDeleteAttempts), try XCTUnwrap(beforeState.logDeleteAttempts))
            XCTAssertEqual(try XCTUnwrap(current.logsGetAttempts), try XCTUnwrap(beforeState.logsGetAttempts))
            XCTAssertEqual(try XCTUnwrap(current.logsGetCommits), try XCTUnwrap(beforeState.logsGetCommits))
            let baseline = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(beforeState.canonical.utf8),
            ) as? [String: Any])
            let actual = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(current.canonical.utf8),
            ) as? [String: Any])
            for key in ["goal", "preferences"] {
                XCTAssertEqual(try XCTUnwrap(actual[key] as? NSDictionary),
                               try XCTUnwrap(baseline[key] as? NSDictionary))
            }
        }

        let foodRow = app.buttons["library.row.\(foodID)"]
        XCTAssertTrue(foodRow.waitForExistence(timeout: Timeout.normal))
        foodRow.swipeLeft()
        let swipeDelete = app.buttons["library.row.\(foodID).delete"]
        XCTAssertTrue(swipeDelete.waitForExistence(timeout: Timeout.normal),
                      "The Food swipe Delete action did not appear.\n\(app.debugDescription)")
        swipeDelete.tap()
        XCTAssertTrue(waitForLibraryListDeleteAction("library.list.delete.confirm.action"),
                      "The Food list delete confirmation did not appear.\n\(app.debugDescription)")
        try dismissLibraryListDeleteConfirmation()
        XCTAssertTrue(foodRow.waitForExistence(timeout: Timeout.normal),
                      "Cancelling the Food delete removed its row.")
        XCTAssertEqual(try XCTUnwrap(try mockCounts().customFoodDeleteAttempts), beforeAttempts,
                       "Cancelling issued a DELETE.")
        XCTAssertEqual(try fanoutLibraryCounters(), beforeLibrary,
                       "Cancelling changed library counters.")
        XCTAssertEqual(try fixtureState().canonical, beforeState.canonical,
                       "Cancelling changed the fixture domain.")
        try assertMetadataOnlyBoundary()

        foodRow.swipeLeft()
        XCTAssertTrue(app.buttons["library.row.\(foodID).delete"]
            .waitForExistence(timeout: Timeout.normal))
        app.buttons["library.row.\(foodID).delete"].tap()
        XCTAssertTrue(waitForLibraryListDeleteAction("library.list.delete.confirm.action"))
        let confirm = try XCTUnwrap(libraryListDeleteAction("library.list.delete.confirm.action"))
        confirm.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.buttons["library.row.\(foodID)"].exists
        }, "The confirmed Food delete did not remove the row.\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["library.empty"]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertFalse(app.descendants(matching: .any)["library.detail"].exists,
                       "The Food swipe delete opened the detail.")
        XCTAssertTrue(app.descendants(matching: .any)["library.list"].exists)
        XCTAssertEqual(try XCTUnwrap(try mockCounts().customFoodDeleteAttempts), beforeAttempts + 1,
                       "The confirmed Food delete did not issue exactly one DELETE.")
        let afterFoodDelete = try fanoutLibraryCounters()
        XCTAssertEqual(afterFoodDelete.deletes, beforeLibrary.deletes + 1)
        XCTAssertEqual(afterFoodDelete.foods, beforeLibrary.foods - 1)
        XCTAssertEqual(try XCTUnwrap(try mockCounts().customFoodDeleteAttempts), beforeAttempts + 1,
                       "A late duplicate Food DELETE changed the attempt count.")
        try assertMetadataOnlyBoundary()

        selectLibrarySegment(1)
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.long), "The Meals list did not load.")
        let mealRow = app.buttons["meals.list.row.qa-meal-1"]
        XCTAssertTrue(mealRow.waitForExistence(timeout: Timeout.normal),
                      "The fixture meal row is missing.")
        try setMealsListSearch(" nAtIvE ")
        XCTAssertTrue(mealRow.waitForExistence(timeout: Timeout.normal),
                      "Case/whitespace-normalized search hid the fixture meal.")
        try setMealsListSearch("no matching fixture")
        XCTAssertTrue(app.descendants(matching: .any)["meals.list.search.empty"]
            .waitForExistence(timeout: Timeout.normal),
            "The Meals no-match search state did not appear.\n\(app.debugDescription)")
        XCTAssertFalse(mealRow.exists, "A no-match query still showed the fixture meal.")
        try setMealsListSearch("")
        XCTAssertTrue(mealRow.waitForExistence(timeout: Timeout.normal),
                      "Clearing the Meals search did not restore the list.")
        endMealsListSearch()
        XCTAssertEqual(try XCTUnwrap(try mockCounts().mealDeleteAttempts), beforeMealAttempts,
                       "Meals search changed the delete attempt count.")
        try assertMetadataOnlyBoundary()

        let beforeEdit = try fixtureState()
        mealRow.swipeLeft()
        let edit = app.buttons["meals.list.row.qa-meal-1.edit"]
        if !edit.waitForExistence(timeout: Timeout.short) {
            // On iPad the first touch after search ends the search focus.
            mealRow.swipeLeft()
        }
        XCTAssertTrue(edit.waitForExistence(timeout: Timeout.normal),
                      "The Meal swipe Edit action did not appear.\n\(app.debugDescription)")
        edit.tap()
        let editorName = app.textFields["meals.editor.name"]
        XCTAssertTrue(editorName.waitForExistence(timeout: Timeout.long),
                      "Meal swipe Edit did not push the editor.\n\(app.debugDescription)")
        XCTAssertEqual(editorName.value as? String, "Native QA Meal")
        try tapSemanticBack(labels: ["Meals", "My Meals", "Back"])
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.normal),
            "Clean Back from the Meal editor did not return to the list.")
        XCTAssertEqual(try fixtureState().canonical, beforeEdit.canonical,
                       "Opening and backing out of Meal edit wrote data.")
        try assertMetadataOnlyBoundary()

        let beforeMealDelete = try mockCounts()
        let mealAttempts = try XCTUnwrap(beforeMealDelete.mealDeleteAttempts)
        mealRow.swipeLeft()
        let mealDelete = app.buttons["meals.list.row.qa-meal-1.delete"]
        XCTAssertTrue(mealDelete.waitForExistence(timeout: Timeout.normal),
                      "The Meal swipe Delete action did not appear.\n\(app.debugDescription)")
        mealDelete.tap()
        XCTAssertTrue(waitForLibraryListDeleteAction("meals.list.delete.confirm.cancel"),
                      "The Meal list delete confirmation did not appear.\n\(app.debugDescription)")
        let mealCancel = try XCTUnwrap(libraryListDeleteAction("meals.list.delete.confirm.cancel"))
        mealCancel.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.libraryListDeleteAction("meals.list.delete.confirm.cancel") == nil
        })
        XCTAssertEqual(try XCTUnwrap(try mockCounts().mealDeleteAttempts), mealAttempts,
                       "Cancelling the Meal delete issued a DELETE.")
        XCTAssertEqual(try fixtureState().canonical, beforeEdit.canonical,
                       "Cancelling the Meal delete changed the fixture domain.")
        try assertMetadataOnlyBoundary()

        mealRow.swipeLeft()
        XCTAssertTrue(app.buttons["meals.list.row.qa-meal-1.delete"]
            .waitForExistence(timeout: Timeout.normal))
        app.buttons["meals.list.row.qa-meal-1.delete"].tap()
        XCTAssertTrue(waitForLibraryListDeleteAction("meals.list.delete.confirm.action"))
        let mealConfirm = try XCTUnwrap(libraryListDeleteAction("meals.list.delete.confirm.action"))
        mealConfirm.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.buttons["meals.list.row.qa-meal-1"].exists
        }, "The confirmed Meal delete did not remove the row.\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["meals.list.empty"]
            .waitForExistence(timeout: Timeout.normal),
            "The empty Meals state did not replace the deleted row.")
        XCTAssertEqual(try XCTUnwrap(try mockCounts().mealDeleteAttempts), mealAttempts + 1,
                       "The confirmed Meal delete did not issue exactly one DELETE.")
        XCTAssertEqual(try fixtureState().mealCount, 0)
        XCTAssertEqual(try XCTUnwrap(try fixtureState().mealDeleteCount),
                       try XCTUnwrap(beforeEdit.mealDeleteCount) + 1)
        let mealsAdd = app.buttons["meals.list.add"]
        XCTAssertTrue(mealsAdd.waitForExistence(timeout: Timeout.normal)
            && mealsAdd.isHittable && mealsAdd.isEnabled,
            "The Meals root Add control is not reachable after delete.")
        XCTAssertEqual(hittableCount("meals.close"), 0)
        XCTAssertEqual(hittableCount("meals.library.back"), 0)
        XCTAssertEqual(try XCTUnwrap(try mockCounts().mealDeleteAttempts), mealAttempts + 1,
                       "A late duplicate Meal DELETE changed the attempt count.")
        try assertMetadataOnlyBoundary()

        let finalCounts = try mockCounts()
        let finalState = try fixtureState()
        XCTAssertEqual(finalCounts.logAttempts, baselineCounts.logAttempts,
                       "Library deletion wrote a log.")
        XCTAssertEqual(finalCounts.logCount, baselineCounts.logCount,
                       "Library deletion changed the log set.")
        XCTAssertEqual(finalState.logs, beforeState.logs)
        XCTAssertEqual(finalState.typedGoalCalories, beforeState.typedGoalCalories)
        XCTAssertEqual(try XCTUnwrap(finalCounts.customFoodDeleteAttempts), beforeAttempts + 1)
        XCTAssertEqual(try XCTUnwrap(finalCounts.mealDeleteAttempts), mealAttempts + 1)
    }

    private struct SavedFixtureMeal: Decodable {
        struct Quantity: Decodable, Equatable {
            let amount: String
            let unit: String
        }

        struct Component: Decodable {
            struct Item: Decodable {
                let type: String
                let id: String
            }

            let item: Item
            let quantity: Quantity
        }

        let id: String
        let name: String
        let totalQuantity: Quantity
        let components: [Component]

        enum CodingKeys: String, CodingKey {
            case id, name, components
            case totalQuantity = "total_quantity"
        }
    }

    private func savedFixtureMeals() throws -> [SavedFixtureMeal] {
        struct Payload: Decodable {
            let meals: [SavedFixtureMeal]
        }
        let response = try mockRequest(method: "GET", path: "/__qa/state")
        XCTAssertEqual(response.status, 200)
        return try JSONDecoder().decode(Payload.self, from: response.data).meals
    }

    private func assertSavedRecipe(_ meal: SavedFixtureMeal, name: String) throws {
        XCTAssertEqual(meal.name, name)
        XCTAssertEqual(meal.totalQuantity, .init(amount: "1", unit: "g"))
        XCTAssertEqual(meal.components.count, 1)
        let component = try XCTUnwrap(meal.components.first)
        XCTAssertEqual(component.item.type, "product")
        XCTAssertEqual(component.item.id, "qa-apple")
        XCTAssertEqual(component.quantity, .init(amount: "100", unit: "g"))
    }

    private func dismissMealsKeyboard() throws {
        XCTAssertTrue(app.keyboards.firstMatch.exists,
                      "The Meals field did not present its software keyboard.")
        try tapFanoutButton("meals.editor.keyboard.done")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
            !self.app.keyboards.firstMatch.exists
                && !self.app.buttons["meals.editor.keyboard.done"].exists
        }, "The unique Meals Done control did not dismiss the keyboard and clear focus.")
        XCTAssertFalse(app.keyboards.firstMatch.exists,
                       "An on-screen keyboard is still covering the recipe editor.")
    }

    func testMealsRecipeCreateIngredientEditDeleteMetadataOnly() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let before = try fixtureState()
        let originalMealIDs = try Set(savedFixtureMeals().map(\.id))
        XCTAssertEqual(before.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(before.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(1)
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.long), "The Meals list did not load.")
        try tapFanoutButton("meals.list.add")
        XCTAssertTrue(app.textFields["meals.editor.name"]
            .waitForExistence(timeout: Timeout.long), "The recipe editor did not open.")

        let name = app.textFields["meals.editor.name"]
        name.tap()
        name.typeText("Native QA Recipe")
        XCTAssertEqual(name.value as? String, "Native QA Recipe",
                       "The recipe name was not retained.")
        try dismissMealsKeyboard()
        XCTAssertEqual(name.value as? String, "Native QA Recipe",
                       "Done changed the recipe name.")
        let total = try revealFanoutControl(
            "meals.editor.total.amount", marker: "meals.editor.name",
        )
        XCTAssertTrue(total.isHittable,
                      "The recipe total amount field is not hittable after keyboard dismissal.")
        XCTAssertTrue(replaceFieldText(total, with: "1"),
                      "The recipe total amount was not replaced.")
        XCTAssertEqual(total.value as? String, "1", "The recipe total was not retained.")
        try dismissMealsKeyboard()
        XCTAssertEqual(total.value as? String, "1", "Done changed the recipe total.")
        // Create mode already seeds one component row; tapping Add Component
        // would create two genuine "Search food" choosers, not AX aliases.
        // Use the pre-seeded row and require it to be strictly unique.

        let chooserPredicate = NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
            "meals.editor.component.", ".choose",
        )
        func uniqueChooserCount() -> Int {
            app.buttons.matching(chooserPredicate)
                .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            uniqueChooserCount() == 1
        }, "Expected exactly one reachable ingredient chooser, got \(uniqueChooserCount()).\n\(app.debugDescription)")
        let chooseButtons = app.buttons.matching(chooserPredicate)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(chooseButtons.count, 1,
                       "Expected exactly one reachable ingredient chooser.\n\(app.debugDescription)")
        let choose = try XCTUnwrap(chooseButtons.count == 1 ? chooseButtons.first : nil)
        let componentPrefix = String(choose.identifier.dropLast(".choose".count))
        choose.tap()
        XCTAssertTrue(app.descendants(matching: .any)["meals.editor.ingredientPicker"]
            .waitForExistence(timeout: Timeout.normal), "The ingredient picker did not open.")
        let pickerField = try revealFanoutControl(
            componentPrefix + ".search", marker: "meals.editor.ingredientPicker",
        )
        captureVisual("meals-ingredient-picker")
        pickerField.tap()
        pickerField.typeText("apple")
        let ingredientResult = try revealFanoutControl(
            componentPrefix + ".result.qa-apple", marker: "meals.editor.ingredientPicker",
        )
        ingredientResult.tap()

        let quantity = try revealFanoutControl(
            componentPrefix + ".quantity", marker: "meals.editor.name",
        )
        XCTAssertTrue(clearFieldText(quantity),
                      "The ingredient quantity could not be cleared.")
        XCTAssertEqual(quantity.value as? String ?? "", quantity.placeholderValue ?? "",
                       "The ingredient quantity was not cleared before replacement.")
        quantity.typeText("100")
        XCTAssertEqual(quantity.value as? String, "100", "The ingredient quantity was not retained.")
        XCTAssertFalse(app.descendants(matching: .any)["meals.editor.ingredientPicker"].exists,
                       "Selecting the ingredient did not close the picker.")
        try dismissMealsKeyboard()
        XCTAssertEqual(quantity.value as? String, "100", "Done changed the ingredient quantity.")
        captureVisual("meals-recipe-editor")
        let mealSave = app.buttons["meals.editor.save"]
        XCTAssertTrue(mealSave.waitForExistence(timeout: Timeout.normal),
                      "The meal editor Save control is missing.")
        XCTAssertEqual(mealSave.label, "Save",
                       "meals.editor.save must drop the noun.")
        try tapFanoutButton("meals.editor.save")
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.long), "Saving did not open the recipe detail.")
        let afterCreate = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterCreate.mealCreateCount), (before.mealCreateCount ?? 0) + 1,
                       "Create did not issue exactly one meal POST.")
        XCTAssertEqual(try XCTUnwrap(afterCreate.mealCount), (before.mealCount ?? 0) + 1,
                       "Create did not persist exactly one meal.")
        let createdMeals = try savedFixtureMeals().filter { !originalMealIDs.contains($0.id) }
        XCTAssertEqual(createdMeals.count, 1)
        let createdMeal = try XCTUnwrap(createdMeals.first)
        try assertSavedRecipe(createdMeal, name: "Native QA Recipe")
        captureVisual("meals-recipe-detail")

        let mealEdit = app.buttons["meals.detail.edit"]
        XCTAssertTrue(mealEdit.waitForExistence(timeout: Timeout.normal),
                      "The meal detail Edit control is missing.")
        XCTAssertEqual(mealEdit.label, "Edit",
                       "meals.detail.edit must drop the noun.")
        try tapFanoutButton("meals.detail.edit")
        XCTAssertTrue(app.textFields["meals.editor.name"]
            .waitForExistence(timeout: Timeout.long), "The edit editor did not open.")
        let editName = app.textFields["meals.editor.name"]
        XCTAssertEqual(editName.value as? String, "Native QA Recipe",
                       "Reopening the saved recipe lost its name.")
        XCTAssertTrue(clearFieldText(editName),
                      "The recipe name could not be cleared before editing.")
        XCTAssertEqual(editName.value as? String ?? "", editName.placeholderValue ?? "",
                       "The recipe name was not cleared before editing.")
        editName.typeText("Native QA Recipe Edited")
        XCTAssertEqual(editName.value as? String, "Native QA Recipe Edited",
                       "The edited recipe name was not retained.")
        try dismissMealsKeyboard()
        XCTAssertEqual(editName.value as? String, "Native QA Recipe Edited",
                       "Done changed the edited recipe name.")
        try tapFanoutButton("meals.editor.save")
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.long), "Edit save did not return to the detail.")
        let afterEdit = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterEdit.mealUpdateCount), (before.mealUpdateCount ?? 0) + 1,
                       "Edit did not issue exactly one meal PUT.")
        XCTAssertEqual(afterEdit.mealCount, afterCreate.mealCount, "Edit changed the meal count.")
        let editedMeal = try XCTUnwrap(try savedFixtureMeals().first { $0.id == createdMeal.id })
        try assertSavedRecipe(editedMeal, name: "Native QA Recipe Edited")

        let mealDelete = app.buttons["meals.detail.delete"]
        XCTAssertTrue(mealDelete.waitForExistence(timeout: Timeout.normal),
                      "The meal detail Delete row is missing.")
        XCTAssertEqual(mealDelete.label, "Delete",
                       "meals.detail.delete must drop the noun.")
        try tapFanoutButton("meals.detail.delete")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: Timeout.normal),
                      "The destructive delete confirmation did not appear.")
        let confirm = alert.buttons["Delete"]
        XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal) && confirm.isHittable,
                      "The Delete confirmation is not actionable.")
        confirm.tap()
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.long), "Delete did not return to the Meals list.")
        let afterDelete = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterDelete.mealDeleteCount), (before.mealDeleteCount ?? 0) + 1,
                       "Delete did not issue exactly one meal DELETE.")
        XCTAssertEqual(afterDelete.mealCount, before.mealCount,
                       "The recipe CRUD did not restore the meal count.")
        try XCTAssertEqual(Set(savedFixtureMeals().map(\.id)), originalMealIDs,
                           "Delete did not restore the original persisted meal set.")
        XCTAssertEqual(afterDelete.logPostAttempts, before.logPostAttempts,
                       "Recipe metadata wrote a log.")
        XCTAssertEqual(afterDelete.logCount, before.logCount,
                       "Recipe metadata changed the log set.")
        let addControl = app.buttons["meals.list.add"]
        XCTAssertTrue(addControl.waitForExistence(timeout: Timeout.normal)
            && addControl.isHittable && addControl.isEnabled,
            "The Meals root Add control is not reachable after delete.")
        captureVisual("meals-library-root")

        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.normal), "Deleting the meal did not retain the Meals root.")
        selectLibrarySegment(0)
        selectLibrarySegment(1)
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.normal), "Switching back did not retain the Meals root.")

        XCTAssertTrue(tapTab("Diary"), "The Diary tab is not reachable after Meals.")
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000),
                      "Recipe metadata changed the Diary summary.")
    }

    private func isElementVisibleInAppViewport(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        let visible = frame.intersection(app.frame)
        return visible.width > 0 && visible.height > 0
    }

    private func distinctVisibleFrames(_ elements: [XCUIElement]) -> [CGRect] {
        var frames: [CGRect] = []
        for element in elements where isElementVisibleInAppViewport(element) {
            let frame = element.frame
            let duplicate = frames.contains { candidate in
                abs(candidate.origin.x - frame.origin.x) < 1
                    && abs(candidate.origin.y - frame.origin.y) < 1
                    && abs(candidate.width - frame.width) < 1
                    && abs(candidate.height - frame.height) < 1
            }
            guard !duplicate else { continue }
            frames.append(frame)
        }
        return frames
    }

    private func assertVisibleLibraryDetailName(_ expected: String) {
        let matchesLabel: (XCUIElement) -> Bool = { element in
            element.label.trimmingCharacters(in: .whitespacesAndNewlines) == expected
        }
        func hasUniqueVisibleTitle() -> Bool {
            let navCandidates = app.navigationBars.allElementsBoundByIndex.flatMap {
                $0.descendants(matching: .any).allElementsBoundByIndex
            }.filter(matchesLabel)
            if !navCandidates.isEmpty {
                return distinctVisibleFrames(navCandidates).count == 1
            }
            let detailCandidates = app.descendants(matching: .any)["library.detail"]
                .descendants(matching: .any).allElementsBoundByIndex.filter(matchesLabel)
            return distinctVisibleFrames(detailCandidates).count == 1
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            hasUniqueVisibleTitle()
        }, "Expected exactly one visible title \(expected) after the detail GET.")
    }

    private func assertLibraryDetailNutrition() {
        assertNutritionTable(scope: "library.detail.nutrients", expected: [
            ("ENERGY_KCAL", "Calories", "175.00", "kcal"),
            ("PROTEIN_G", "Protein", "10.00", "g"),
            ("CARBS_G", "Carbohydrates", "20.00", "g"),
            ("FAT_G", "Fat", "5.00", "g"),
        ])
    }

    private func assertNutritionTable(
        scope: String,
        expected: [(code: String, name: String, amount: String, unit: String)],
    ) {
        func hasIdentifier(_ identifier: String) -> NSPredicate {
            NSPredicate(format: "identifier == %@", identifier)
        }
        let tables = app.descendants(matching: .any).matching(hasIdentifier(scope))
        let tableCount = tables.count
        guard tableCount == 1 else {
            XCTFail("Expected one nutrient table, got \(tableCount).")
            return
        }
        let table = tables.element(boundBy: 0)
        let presentationFrame = table.frame
        guard !presentationFrame.isEmpty, presentationFrame.intersects(app.frame) else {
            XCTFail("The nutrient table has no visible rendered frame.")
            return
        }
        struct AXText {
            let text: String
            let frame: CGRect
        }
        func leaf(_ code: String, _ column: String) -> AXText? {
            let identifier = "\(scope).\(code).\(column)"
            let matches = table.staticTexts.matching(hasIdentifier(identifier))
            let count = matches.count
            guard count == 1 else {
                XCTFail("Expected one \(identifier) text leaf, got \(count).")
                return nil
            }
            let node = matches.element(boundBy: 0)
            let frame = node.frame
            guard !frame.isEmpty, frame.intersects(app.frame) else {
                XCTFail("The \(identifier) text leaf has no visible rendered frame.")
                return nil
            }
            let text = node.label.isEmpty ? (node.value as? String ?? "") : node.label
            return AXText(text: text.trimmingCharacters(in: .whitespacesAndNewlines), frame: frame)
        }
        func verticallyAligned(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            abs(lhs.midY - rhs.midY) <= max(8, min(lhs.height, rhs.height) * 0.6)
        }
        func verticalOverlap(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY) > 0
        }

        var provenRowFrames: [CGRect] = []
        for expectedRow in expected {
            guard let nameLeaf = leaf(expectedRow.code, "name"),
                  let amountLeaf = leaf(expectedRow.code, "amount"),
                  let unitLeaf = leaf(expectedRow.code, "unit")
            else { continue }
            XCTAssertEqual(nameLeaf.text, expectedRow.name)
            XCTAssertEqual(amountLeaf.text, expectedRow.amount, "\(expectedRow.name) amount mismatch.")
            XCTAssertEqual(unitLeaf.text, expectedRow.unit, "\(expectedRow.name) unit mismatch.")
            XCTAssertTrue(verticallyAligned(nameLeaf.frame, amountLeaf.frame),
                          "\(expectedRow.name) name and amount are not on one rendered row.")
            XCTAssertTrue(verticallyAligned(unitLeaf.frame, nameLeaf.frame)
                && verticallyAligned(unitLeaf.frame, amountLeaf.frame),
                "\(expectedRow.name) unit is not aligned with its name and amount.")
            XCTAssertTrue(verticalOverlap(nameLeaf.frame, amountLeaf.frame)
                && verticalOverlap(amountLeaf.frame, unitLeaf.frame),
                "\(expectedRow.name) name/amount/unit do not share one visible row band.")
            XCTAssertTrue(nameLeaf.frame.minX < amountLeaf.frame.minX
                && amountLeaf.frame.minX < unitLeaf.frame.minX
                && amountLeaf.frame.maxX <= unitLeaf.frame.minX + 1,
                "\(expectedRow.name) columns are not ordered name -> amount -> unit.")
            let rowSpan = CGRect(
                x: min(nameLeaf.frame.minX, amountLeaf.frame.minX, unitLeaf.frame.minX),
                y: min(nameLeaf.frame.minY, amountLeaf.frame.minY, unitLeaf.frame.minY),
                width: max(nameLeaf.frame.maxX, amountLeaf.frame.maxX, unitLeaf.frame.maxX)
                    - min(nameLeaf.frame.minX, amountLeaf.frame.minX, unitLeaf.frame.minX),
                height: max(nameLeaf.frame.maxY, amountLeaf.frame.maxY, unitLeaf.frame.maxY)
                    - min(nameLeaf.frame.minY, amountLeaf.frame.minY, unitLeaf.frame.minY),
            )
            XCTAssertTrue(rowSpan.minX >= presentationFrame.minX - 1
                && rowSpan.maxX <= presentationFrame.maxX + 1,
                "\(expectedRow.name) row span is outside the rendered nutrient section.")
            let nameToAmount = amountLeaf.frame.minX - nameLeaf.frame.maxX
            let amountToUnit = unitLeaf.frame.minX - amountLeaf.frame.maxX
            XCTAssertTrue(nameLeaf.frame.maxX <= amountLeaf.frame.minX + 1,
                          "\(expectedRow.name) name and amount columns overlap.")
            XCTAssertTrue(nameToAmount >= -1 && nameToAmount <= presentationFrame.width
                && amountToUnit >= -1 && amountToUnit <= presentationFrame.width,
                "\(expectedRow.name) columns are not within one rendered nutrient row span.")
            provenRowFrames.append(nameLeaf.frame)
        }
        // Distinct nutrient rows must occupy distinct vertical bands; a global
        // bag of numbers/units or a swapped row cannot satisfy this.
        for rowIndex in 0 ..< provenRowFrames.count {
            for otherIndex in (rowIndex + 1) ..< provenRowFrames.count {
                XCTAssertFalse(verticalOverlap(provenRowFrames[rowIndex], provenRowFrames[otherIndex]),
                               "Two nutrient rows share the same visible row band.")
            }
        }
    }

    private func libraryDeleteFrameKey(_ frame: CGRect) -> String {
        "\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width)),\(Int(frame.height))"
    }

    private func hasLibraryDeleteConfirmAction() -> Bool {
        libraryDeleteAction("library.detail.delete.confirm.action") != nil
    }

    private func libraryDeleteAction(_ identifier: String) -> XCUIElement? {
        // Presentation containers vary between compact alerts and popovers.
        // Ignore ancestor aliases, but reject distinct buttons sharing an ID.
        let buttons = app.buttons.matching(identifier: identifier).allElementsBoundByIndex.filter {
            $0.exists && $0.descendants(matching: .button).matching(identifier: identifier).count == 0
        }
        guard buttons.count == 1, let button = buttons.first else { return nil }
        return button.isEnabled && button.isHittable ? button : nil
    }

    private func libraryDeleteConfirmButton() throws -> XCUIElement {
        let title = app.staticTexts.matching(NSPredicate(format: "label == %@", "Delete food?"))
        XCTAssertEqual(title.count, 1, "Expected one visible delete confirmation title.")
        let titleFrame = title.element(boundBy: 0).frame
        XCTAssertFalse(titleFrame.isEmpty)
        XCTAssertTrue(titleFrame.intersects(app.frame), "The delete confirmation title is offscreen.")
        let confirm = try XCTUnwrap(
            libraryDeleteAction("library.detail.delete.confirm.action"),
            "Expected one identifier-addressable destructive action.\n\(app.debugDescription)",
        )
        XCTAssertEqual(confirm.label, "Delete",
                       "The library delete confirmation action must drop the object noun.")
        return confirm
    }

    private func libraryDeleteCancelButton() -> XCUIElement? {
        libraryDeleteAction("library.detail.delete.confirm.cancel")
    }

    private func dismissLibraryDeleteConfirmation() throws {
        let cancel = try XCTUnwrap(libraryDeleteCancelButton(),
                                   "Expected one identifier-addressable Cancel action.\n\(app.debugDescription)")
        cancel.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.hasLibraryDeleteConfirmAction()
        }, "Cancel did not close the delete confirmation.\n\(app.debugDescription)")
    }

    private func libraryListDeleteAction(_ identifier: String) -> XCUIElement? {
        libraryDeleteAction(identifier)
    }

    private func waitForLibraryListDeleteAction(_ identifier: String) -> Bool {
        CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.libraryListDeleteAction(identifier) != nil
        }
    }

    private func dismissLibraryListDeleteConfirmation() throws {
        let cancel = try XCTUnwrap(libraryListDeleteAction("library.list.delete.confirm.cancel"),
                                   "Expected one identifier-addressable Cancel action.\n\(app.debugDescription)")
        cancel.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.libraryListDeleteAction("library.list.delete.confirm.cancel") == nil
        }, "Cancel did not close the list delete confirmation.\n\(app.debugDescription)")
    }

    /// Creates one manual custom food through the visible Library editor and
    /// returns its row identifier suffix. Used by the swipe-delete journey so
    /// the fixture reset starts from its documented zero-custom-food baseline.
    private func createLibraryFoodForSwipeJourney(named name: String, existingRows: Int = 0) throws -> String {
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.add.custom",
        )
        let nameField = app.textFields["library.editor.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: Timeout.long),
                      "The manual Library editor did not open.\n\(app.debugDescription)")
        nameField.tap()
        nameField.typeText(name)
        XCTAssertEqual(nameField.value as? String, name,
                       "The manual editor did not retain the food name.")
        try dismissFanoutLibraryKeyboard()
        for (code, value) in [("ENERGY_KCAL", "120"), ("PROTEIN_G", "6"),
                              ("CARBS_G", "12"), ("FAT_G", "3")]
        {
            let field = try revealFanoutControl("library.nutrient.\(code).field",
                                                marker: "library.editor.name")
            XCTAssertTrue(replaceFieldText(field, with: value),
                          "The required \(code) amount was not replaced.")
            try dismissFanoutLibraryKeyboard()
        }
        try dismissFanoutLibraryKeyboard()
        try tapFoodEditorToolbarSave()
        try returnToLibraryListAfterSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            let rows = self.libraryFoodRows()
            return rows.count == existingRows + 1
                && rows.filter { $0.label.contains(name) }.count == 1
        }, "Exactly one named saved food row did not return to Library.\n\(app.debugDescription)")
        let named = libraryFoodRows().filter { $0.label.contains(name) }
        let row = try XCTUnwrap(named.count == 1 ? named.first : nil)
        let prefix = "library.row."
        guard row.identifier.hasPrefix(prefix) else {
            throw HarnessError(description: "The saved food row has no scoped identifier: \(row.identifier)")
        }
        return String(row.identifier.dropFirst(prefix.count))
    }

    private func mealsListSearchField() -> XCUIElement {
        app.searchFields.matching(
            NSPredicate(format: "placeholderValue ==[c] %@", "Search meals"),
        ).firstMatch
    }

    /// Leaves search mode with the search bar's own Close (iOS 26) or Cancel,
    /// which clears the query and dismisses the keyboard on iPhone and iPad.
    private func endMealsListSearch() {
        let close = app.navigationBars.buttons.matching(
            NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", "Close", "Cancel"),
        ).allElementsBoundByIndex.first { $0.exists && $0.isHittable }
        if let close {
            close.tap()
        } else {
            // iPad's drawer search bar has no Close; hide the keyboard with its
            // own key. The bar keeps search focus until the next touch.
            let hide = app.keyboards.buttons.matching(
                NSPredicate(format: "label CONTAINS[c] %@", "hide keyboard"),
            ).firstMatch
            if hide.exists, hide.isHittable {
                hide.tap()
            }
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { !self.app.keyboards.firstMatch.exists },
                      "Leaving Meals search did not dismiss the keyboard.\n\(app.debugDescription)")
    }

    private func setMealsListSearch(_ text: String) throws {
        let field = mealsListSearchField()
        guard field.waitForExistence(timeout: Timeout.normal) else {
            throw HarnessError(description: "The Meals search field is missing.\n\(app.debugDescription)")
        }
        field.tap()
        let current = field.value as? String ?? ""
        if !current.isEmpty, current != field.placeholderValue {
            // The tap can land the caret mid-text, so prefer the field's own
            // clear control over a counted run of deletes.
            let clear = field.buttons["Clear text"]
            if clear.exists, clear.isHittable {
                clear.tap()
            } else {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
            }
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                let value = field.value as? String ?? ""
                return value.isEmpty || value == field.placeholderValue
            }, "The Meals search field did not clear.")
            if !app.keyboards.firstMatch.exists {
                field.tap()
            }
        }
        if !text.isEmpty {
            field.typeText(text)
        }
        // Leave the keyboard up: the following checks only read list rows.
        // `endMealsListSearch()` exits search mode before row gestures.
    }

    /// The current Library UI exposes no ad-hoc Log-only / Save-food-and-log
    /// entry: `Library.add.custom` opens only the metadata editor and
    /// `createWithAI` is hard-coded to purpose `.customFood`. No product route
    /// is invented. This journey therefore verifies the genuinely reachable
    /// metadata CRUD (create → detail → edit → delete) with zero log mutation.
    func testLibraryCustomFoodEditDeleteMetadataOnly() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let before = try mockCounts()
        let beforeCounters = try fanoutLibraryCounters()
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.add.custom",
        )
        let name = app.textFields["library.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long),
                      "The manual Library editor did not open.")
        XCTAssertTrue(libraryCreationEditorExit().exists)
        XCTAssertFalse(app.buttons["library.editor.back"].exists)
        name.tap()
        name.typeText("CRUD QA Food")
        XCTAssertEqual(name.value as? String, "CRUD QA Food", "The food name was not retained.")
        try dismissFanoutLibraryKeyboard()
        for (code, value) in [("ENERGY_KCAL", "175"), ("PROTEIN_G", "10"),
                              ("CARBS_G", "20"), ("FAT_G", "5")]
        {
            let field = try revealFanoutControl("library.nutrient.\(code).field",
                                                marker: "library.editor.name")
            XCTAssertTrue(replaceFieldText(field, with: value),
                          "The required \(code) amount was not replaced.")
            XCTAssertEqual(field.value as? String, value,
                           "The required \(code) amount was not retained.")
            try dismissFanoutLibraryKeyboard()
        }
        try dismissFanoutLibraryKeyboard()
        try tapFoodEditorToolbarSave()
        try returnToLibraryListAfterSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            let rows = self.libraryFoodRows()
            return rows.count == 1
                && (rows.first?.exists ?? false)
                && (rows.first?.label.contains("CRUD QA Food") ?? false)
        }, "Exactly one named saved food row did not return to Library.\n\(app.debugDescription)")
        let rows = libraryFoodRows()
        let row = try XCTUnwrap(rows.first, "The saved food row is missing.")
        let afterCreate = try mockCounts()
        let afterCreateCounters = try fanoutLibraryCounters()
        XCTAssertEqual(afterCreate.foodCreates, before.foodCreates + 1,
                       "Create did not issue exactly one food POST.")
        XCTAssertEqual(afterCreateCounters.creates, beforeCounters.creates + 1,
                       "Create did not increment the custom-food create counter.")
        XCTAssertTrue(row.isHittable, "The saved food row is not hittable.")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["library.detail"]
            .waitForExistence(timeout: Timeout.long), "The food detail did not open.")
        captureVisual("library-food-detail")

        try tapFanoutButton("library.detail.edit")
        XCTAssertTrue(app.textFields["library.editor.name"]
            .waitForExistence(timeout: Timeout.long), "The edit editor did not open.")
        XCTAssertFalse(app.buttons["library.editor.cancel"].exists)
        XCTAssertFalse(app.buttons["library.editor.back"].exists)
        try tapSemanticBack(labels: ["CRUD QA Food", "Back"])
        XCTAssertTrue(app.buttons["library.detail.edit"].waitForExistence(timeout: Timeout.normal))
        try tapFanoutButton("library.detail.edit")
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(replaceFieldText(name, with: "Discarded CRUD edit"))
        try tapFanoutButton("library.editor.back")
        try settleFoodEditorDiscard(confirm: false)
        XCTAssertEqual(name.value as? String, "Discarded CRUD edit")
        XCTAssertEqual(try fanoutLibraryCounters().updates, beforeCounters.updates)
        try tapFanoutButton("library.editor.back")
        try settleFoodEditorDiscard(confirm: true)
        XCTAssertTrue(app.buttons["library.detail.edit"].waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(try fanoutLibraryCounters().updates, beforeCounters.updates)
        XCTAssertEqual(try mockCounts().foodCreates, afterCreate.foodCreates)
        try tapFanoutButton("library.detail.edit")
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(tapTab("Diary"))
        XCTAssertTrue(tapTab("Library"))
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(name.value as? String, "CRUD QA Food")
        XCTAssertFalse(app.buttons["library.editor.cancel"].exists)
        let editName = app.textFields["library.editor.name"]
        XCTAssertTrue(clearFieldText(editName),
                      "The food name could not be cleared before editing.")
        XCTAssertEqual(editName.placeholderValue, "Name",
                       "The name field placeholder is not the expected Name value.")
        XCTAssertEqual(editName.value as? String, editName.placeholderValue,
                       "The name field was not cleared before editing.")
        editName.typeText("CRUD QA Food Edited")
        XCTAssertEqual(editName.value as? String, "CRUD QA Food Edited",
                       "The edited food name was not retained.")
        try dismissFanoutLibraryKeyboard()
        captureVisual("library-food-editor-edit")
        try tapFoodEditorToolbarSave()
        // Save opens the refreshed detail; check it before returning to the list.
        assertVisibleLibraryDetailName("CRUD QA Food Edited")
        try returnToLibraryListAfterSave()

        let editedRowPredicate = NSPredicate(
            format: "identifier BEGINSWITH %@ AND label ==[c] %@",
            "library.row.", "CRUD QA Food Edited",
        )
        func hittableEditedRowCount() -> Int {
            app.buttons.matching(editedRowPredicate)
                .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }.count
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            hittableEditedRowCount() == 1
        },
        "Expected exactly one hittable renamed row after the PUT, "
            + "got \(hittableEditedRowCount()).\n\(app.debugDescription)")
        let editedRows = app.buttons.matching(editedRowPredicate)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(editedRows.count, 1,
                       "The edited food row was not uniquely published on the Foods list.\n\(app.debugDescription)")
        let afterEditCounters = try fanoutLibraryCounters()
        XCTAssertEqual(afterEditCounters.updates, beforeCounters.updates + 1,
                       "Edit did not issue exactly one food PUT.")
        XCTAssertEqual(afterEditCounters.foods, afterCreateCounters.foods,
                       "Edit changed the food count.")
        let editedRow = try XCTUnwrap(editedRows.count == 1 ? editedRows.first : nil)
        editedRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["library.detail"]
            .waitForExistence(timeout: Timeout.long),
            "Reopening the edited row did not show the food detail.")
        assertVisibleLibraryDetailName("CRUD QA Food Edited")
        assertLibraryDetailNutrition()

        let beforeDeleteCounters = try fanoutLibraryCounters()
        try tapFanoutButton("library.detail.delete")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.hasLibraryDeleteConfirmAction()
        }, "The destructive delete confirmation did not expose actionable buttons.\n\(app.debugDescription)")
        _ = try libraryDeleteConfirmButton()
        captureVisual("library-delete-confirmation")
        XCTAssertEqual(try fanoutLibraryCounters().deletes, beforeDeleteCounters.deletes,
                       "Opening the confirmation issued a DELETE.")
        XCTAssertEqual(try fanoutLibraryCounters().foods, beforeDeleteCounters.foods,
                       "Opening the confirmation removed the food.")
        try dismissLibraryDeleteConfirmation()
        XCTAssertEqual(try fanoutLibraryCounters().deletes, beforeDeleteCounters.deletes,
                       "Cancel issued a DELETE.")
        XCTAssertEqual(try fanoutLibraryCounters().foods, beforeDeleteCounters.foods,
                       "Cancel removed the food.")
        XCTAssertTrue(app.descendants(matching: .any)["library.detail"].exists,
                      "Cancel left the saved food detail.")

        try tapFanoutButton("library.detail.delete")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.hasLibraryDeleteConfirmAction()
        }, "The second delete request did not reopen the confirmation.\n\(app.debugDescription)")
        let confirm = try libraryDeleteConfirmButton()
        confirm.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.fanoutLibraryCounters())?.foods == beforeCounters.foods
        }, "Confirmed delete did not remove exactly one food.")
        let afterDelete = try mockCounts()
        XCTAssertEqual(try fanoutLibraryCounters().deletes, beforeCounters.deletes + 1,
                       "Confirmed delete did not issue exactly one food DELETE.")
        XCTAssertEqual(afterDelete.logAttempts, before.logAttempts,
                       "Food metadata CRUD wrote a log.")
        XCTAssertEqual(afterDelete.logCount, before.logCount,
                       "Food metadata CRUD changed the log set.")

        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.descendants(matching: .any)["library.detail"].isHittable
        }, "The stale food detail is still on top after the confirmed delete.")
        let foodsAdd = app.buttons["library.add"]
        XCTAssertTrue(foodsAdd.waitForExistence(timeout: Timeout.normal)
            && foodsAdd.isHittable && foodsAdd.isEnabled,
            "The Library Foods root Add control is not reachable after delete.")
        XCTAssertTrue(app.descendants(matching: .any)["library.empty"].exists,
                      "The Library Foods empty state is not published after the last food was deleted.")
        captureVisual("library-after-delete")

        XCTAssertTrue(tapTab("Diary"), "The Diary tab is not reachable after Library CRUD.")
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000),
                      "Food metadata CRUD changed the Diary summary.")
    }

    func testDiaryCalendarCancelAndUnchangedDayWriteNothing() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "The native diary marker is missing.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2000, goal: 2000),
            "Today must start at 0 / 2000 / 2000.",
        )
        XCTAssertTrue(isTodaySelected(), "Today was not selected at baseline.")
        let calendarLabel = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertFalse(calendarLabel.isEmpty, "The today calendar label is empty.")
        let before = try fixtureState()
        XCTAssertEqual(before.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(before.logPostAttempts, 0, "The fixture already saw a log write.")
        let baselineLogsGetAttempts = before.logsGetAttempts

        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The calendar control is not reachable.")
        XCTAssertTrue(tap(Identifier.calendar), "The calendar control did not open the calendar.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.calendarSheet]
                .waitForExistence(timeout: Timeout.normal),
            "The calendar sheet did not open.",
        )
        let cancel = app.buttons[Identifier.calendarCancel]
        XCTAssertTrue(cancel.waitForExistence(timeout: Timeout.normal),
                      "diary.calendar.cancel is missing.")
        XCTAssertTrue(cancel.isHittable, "Cancel is not hittable in the calendar sheet.")
        XCTAssertTrue(cancel.isEnabled, "Cancel is disabled in the calendar sheet.")
        captureVisual("diary-calendar")

        cancel.tap()
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.calendarSheet].exists
            },
            "Cancel did not dismiss the calendar sheet.",
        )
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "Cancel did not return the native Diary.",
        )
        XCTAssertTrue(isTodaySelected(), "Cancel changed the selected date.")
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, calendarLabel,
                       "Cancel changed the calendar date label.")
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000),
                      "Cancel changed Today's summary.")
        let afterCancel = try fixtureState()
        XCTAssertEqual(afterCancel.logPostAttempts, before.logPostAttempts,
                       "Cancel wrote a log.")
        XCTAssertEqual(afterCancel.logCount, before.logCount,
                       "Cancel added or removed a log.")
        XCTAssertEqual(afterCancel.logs.map(\.id), before.logs.map(\.id),
                       "Cancel changed the fixture log identities.")

        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The calendar control is not reachable on reopen.")
        XCTAssertTrue(tap(Identifier.calendar), "The calendar control did not reopen the calendar.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.calendarSheet]
                .waitForExistence(timeout: Timeout.normal),
            "The calendar sheet did not reopen.",
        )
        let today = try fixtureState().today
        let todayCellID = Identifier.calendarDay(today)
        let todayCell = try XCTUnwrap(scrollToElement(
            todayCellID, marker: Identifier.calendarSheet, direction: .upward,
        ), "Today's calendar day cell is missing.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                todayCell.exists && todayCell.isHittable
            },
            "Today's calendar day cell is not hittable.",
        )
        todayCell.tap()
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.calendarSheet].exists
            },
            "Tapping today's day cell did not dismiss the calendar sheet.",
        )
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "Tapping today's day cell did not return the native Diary.",
        )
        XCTAssertTrue(isTodaySelected(), "Tapping today changed the selected date.")
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, calendarLabel,
                       "Tapping today changed the calendar date label.")
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000),
                      "Tapping today changed Today's summary.")
        let afterTap = try fixtureState()
        XCTAssertEqual(afterTap.logPostAttempts, before.logPostAttempts,
                       "Tapping today wrote a log.")
        XCTAssertEqual(afterTap.logCount, before.logCount,
                       "Tapping today added or removed a log.")
        XCTAssertEqual(afterTap.logs.map(\.id), before.logs.map(\.id),
                       "Tapping today changed the fixture log identities.")
        if let baselineLogsGetAttempts {
            XCTAssertEqual(afterTap.logsGetAttempts, baselineLogsGetAttempts,
                           "Tapping the already-selected day issued a diary logs GET.")
        }
    }

    func testDiaryCalendarShowsLoggedHistoricalDayAndTapNavigatesDiaryToThatDate() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "The native diary marker is missing.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2000, goal: 2000),
            "Today must start at 0 / 2000 / 2000.",
        )
        XCTAssertTrue(isTodaySelected(), "Today was not selected at baseline.")

        let before = try fixtureState()
        XCTAssertEqual(before.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(before.logPostAttempts, 0, "The fixture already saw a log write.")
        let historicalDate = historicalDayDate(fromFixtureToday: before.today)
        let historicalDay = Self.isoDay(historicalDate)
        let baselineLogsGetCommits = before.logsGetCommits
        let baselineLogsGetAttempts = before.logsGetAttempts

        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The calendar control is not reachable.")
        XCTAssertTrue(tap(Identifier.calendar), "The calendar control did not open the calendar.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.calendarSheet]
                .waitForExistence(timeout: Timeout.normal),
            "The calendar sheet did not open.",
        )

        let historicalCellID = Identifier.calendarDay(historicalDay)
        let historicalCell = try XCTUnwrap(scrollToElement(
            historicalCellID, marker: Identifier.calendarSheet, direction: .upward,
        ), "The logged historical calendar day cell is missing.")
        XCTAssertTrue(historicalCell.exists, "The logged historical calendar day cell does not exist.")
        XCTAssertTrue(historicalCell.isHittable,
                      "The logged historical calendar day cell is not hittable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                historicalCell.label.contains("800 kilocalories logged")
            },
            "The historical cell never published its logged-day label: \(historicalCell.label)",
        )
        XCTAssertFalse(historicalCell.label.contains("no food logged"),
                       "The historical cell claims no food was logged.")

        historicalCell.tap()
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.calendarSheet].exists
            },
            "Tapping the historical day did not dismiss the calendar sheet.",
        )
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "Tapping the historical day did not return the native Diary.",
        )
        XCTAssertFalse(isTodaySelected(), "Tapping the historical day left Today selected.")
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical fixture day did not load 800 / 1200 / 2000.",
        )

        if let baselineLogsGetAttempts, let baselineLogsGetCommits {
            XCTAssertTrue(
                CalCoE2E.waitUntil(timeout: Timeout.long) {
                    guard let state = self.fixtureStateBackground() else { return false }
                    return state.logsGetAttempts == baselineLogsGetAttempts + 1
                        && state.logsGetCommits == baselineLogsGetCommits + 1
                        && state.logsGetInFlight == 0
                },
                "The date selection did not perform exactly one settled diary read.",
            )
        }

        let after = try fixtureState()
        XCTAssertEqual(after.logPostAttempts, before.logPostAttempts,
                       "The calendar journey wrote a log.")
        XCTAssertEqual(after.logCount, before.logCount,
                       "The calendar journey added or removed a log.")
        XCTAssertEqual(after.logs.map(\.id), before.logs.map(\.id),
                       "The calendar journey changed the fixture log identities.")
    }

    /// The fixture has no zero or unknown nutrient amounts, so this journey cannot prove those display rules.
    func testDiaryHistoricalNutritionDetailsReportOpensAndReturnsWithExactHistory() throws {
        try resetFixture(trackNutritionReads: true)
        let seededState = try fixtureState()
        let expectedHistoricalDay = Self.isoDay(
            historicalDayDate(fromFixtureToday: seededState.today),
        )
        XCTAssertTrue(try launchSignedIn())
        let preNavigationState = try fixtureState()
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            try waitForSummaryAndCommit(
                logged: 800, remaining: 1200, goal: 2000,
                baselineCommits: XCTUnwrap(preNavigationState.logsGetCommits),
            ),
            "The historical day did not settle at 800 / 1200 / 2000.",
        )
        XCTAssertEqual(
            collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs),
            "The historical log rows were not all retained before the report.",
        )
        XCTAssertTrue(
            revealDiaryTopControl(Identifier.calendar),
            "The historical date control is unreachable before the report.",
        )
        XCTAssertFalse(isTodaySelected(), "Today was selected instead of the historical day.")
        let calendarBefore = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertFalse(calendarBefore.isEmpty, "The historical calendar label is empty.")

        XCTAssertTrue(
            waitForHittableButton(app.buttons.matching(identifier: Identifier.nutrition)),
            "The historical Nutrition toolbar control is unreachable before the report.\n\(app.debugDescription)",
        )
        captureDiarySummaryVisual("diary-summary-before-nutrition")
        XCTAssertTrue(tap(Identifier.nutrition), "diary.nutrition is not reachable.")
        XCTAssertTrue(
            app.descendants(matching: .any)["nutrition.details"]
                .waitForExistence(timeout: Timeout.long),
            "The dedicated Nutrition details report did not open.\n\(app.debugDescription)",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                !self.app.descendants(matching: .any)["nutrition.loading"].exists
            },
            "The Nutrition details report never left its loading phase.",
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["nutrition.error"].exists,
            "The Nutrition details report surfaced an error.",
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["nutrition.sessionExpired"].exists,
            "The Nutrition details report expired the session.",
        )

        XCTAssertTrue(
            app.descendants(matching: .any)["nutrition.overview"]
                .waitForExistence(timeout: Timeout.normal),
            "nutrition.overview is missing from the report.",
        )
        XCTAssertTrue(app.descendants(matching: .any)["nutrition.coverage"].exists,
                      "nutrition.coverage is missing from the report.")
        XCTAssertTrue(app.descendants(matching: .any)["nutrition.reference"].exists,
                      "nutrition.reference is missing from the report.")
        XCTAssertTrue(app.descendants(matching: .any)["nutrition.reference.source"].exists,
                      "The fixture's valid reference source link is missing.")

        let energyLabel = try uniqueNutritionOverviewLabel("nutrition.overview.ENERGY_KCAL")
        XCTAssertTrue(energyLabel.localizedCaseInsensitiveContains("Energy"),
                      "The energy overview row lost its name.")
        XCTAssertTrue(
            energyLabel.range(of: "(?:^|\\D)800(?:\\D|$)", options: .regularExpression) != nil,
            "The report did not show the historical day's 800 kcal total: \(energyLabel)",
        )
        let proteinLabel = try uniqueNutritionOverviewLabel("nutrition.overview.PROTEIN_G")
        XCTAssertTrue(proteinLabel.localizedCaseInsensitiveContains("Protein"),
                      "The protein overview row lost its name.")
        XCTAssertTrue(
            proteinLabel.range(of: "(?:^|\\D)8(?:\\D|$)", options: .regularExpression) != nil,
            "The report did not show the fixture's known minimum 8 g: \(proteinLabel)",
        )
        XCTAssertTrue(proteinLabel.localizedCaseInsensitiveContains("Known minimum"),
                      "The partial protein coverage lost its known-minimum semantics.")
        let coverageLabel = try uniqueNutritionOverviewLabel("nutrition.coverage")
        XCTAssertTrue(coverageLabel.localizedCaseInsensitiveContains("incomplete nutrition data"),
                      "The coverage banner did not report partial coverage.")
        let recordedDates = try XCTUnwrap(
            try (fixtureState()).nutritionDetailsRequestedDates,
            "The opt-in nutrition read diagnostic is absent from QA state.",
        )
        XCTAssertEqual(
            recordedDates, [expectedHistoricalDay],
            "The app did not request exactly one report for the captured historical day.",
        )
        captureNutritionReportVisual("nutrition-details-report")

        let backs = app.navigationBars.buttons.matching(
            NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", "Back", "Diary"),
        ).allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(backs.count, 1,
                       "Expected one semantic Back affordance from Nutrition details.\n\(app.debugDescription)")
        try XCTUnwrap(backs.count == 1 ? backs.first : nil).tap()

        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                self.isSignedInDiaryVisible()
            },
            "Back did not restore the native Diary.",
        )
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The returned historical calendar is unreachable.")
        XCTAssertFalse(isTodaySelected(), "Back changed the selected date to Today.")
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, calendarBefore,
                       "Back changed the historical date.")
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000),
                      "Back changed the historical summary.")
        XCTAssertEqual(collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs),
                       "Back dropped or changed a historical log row.")
        XCTAssertEqual(try fixtureState().logCount, 8, "The report journey added or removed a log.")
        XCTAssertEqual(try fixtureState().logPostAttempts, 0, "The report journey wrote a log.")
    }

    func testSearchRecentAndCatalogLoggingStayOnSearch() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(tapTab("Search"), "The Search tab is not reachable.")

        let field = searchField()
        XCTAssertTrue(field.waitForExistence(timeout: Timeout.normal),
                      "The native Search drawer is not visible.")
        let recent = app.buttons["search.recent.product:qa-apple"]
        XCTAssertTrue(recent.waitForExistence(timeout: Timeout.long),
                      "The initial recents list is missing Native QA Apple.")
        let recentLabel = recent.label
        XCTAssertTrue(recentLabel.localizedCaseInsensitiveContains("Native QA Apple"))
        let labelWithoutName = recentLabel.replacingOccurrences(
            of: "Native QA Apple",
            with: "",
            options: .caseInsensitive,
        )
        XCTAssertTrue(labelWithoutName.localizedCaseInsensitiveContains("Native QA"),
                      "The recent row did not announce a brand separate from the product name: \(recentLabel)")
        XCTAssertTrue(recentLabel.localizedCaseInsensitiveContains("100 g"))
        let historicalDay = Self.isoDay(historicalDayDate(fromFixtureToday: baseline.today))
        XCTAssertTrue(recentLabel.contains(historicalDay),
                      "The recent row did not show its last-used date: \(recentLabel)")

        // Recents are available before opening native search. On iPad the
        // empty search presentation can consume an outside tap to close itself.
        // The catalog leg below still exercises selecting with search focused.
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.keyboards.firstMatch.exists && recent.exists && recent.isHittable
        }, "Initial recents must be reachable outside the native search presentation.")
        let created = try logRecentAppleUsing50gShortcut()
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { !self.app.keyboards.firstMatch.exists },
            "The Search keyboard returned after the recent portion sheet closed.",
        )
        XCTAssertTrue(searchField().exists, "Successful logging left the Search tab.")
        XCTAssertFalse(app.descendants(matching: .any)["foodLog.sheet"].exists)
        XCTAssertEqual(created.date, baseline.today, "Search-root recent logging changed its captured date.")
        XCTAssertEqual(created.amount, "50", "The 50 g recent shortcut was not submitted.")
        XCTAssertEqual(created.unit, "g")

        let afterRecent = try fixtureState()
        XCTAssertEqual(afterRecent.logPostAttempts, baseline.logPostAttempts + 1)
        XCTAssertEqual(afterRecent.logCount, baseline.logCount + 1)

        _ = try focusSearchField()
        try selectSearchScope("History")
        let historyField = try focusSearchField()
        historyField.typeText("apple")
        let result = app.buttons["search.result.qa-apple"]
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { result.exists && result.isHittable },
                      "The debounced Native QA Apple catalog result is not reachable.")
        captureVisual("search-results")
        XCTAssertTrue(app.keyboards.firstMatch.exists,
                      "The catalog Cancel journey must start with the Search keyboard active.")
        result.tap()

        let foodLogSheet = app.descendants(matching: .any)["foodLog.sheet"]
        XCTAssertTrue(foodLogSheet.waitForExistence(timeout: Timeout.long),
                      "The catalog result did not open the portion sheet.")
        let amount = app.textFields["foodDetail.amount.field"]
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long),
                      "The portion sheet did not load.\n\(app.debugDescription)")
        let amountBeforeDetails = amount.value as? String ?? ""
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts + 1,
                       "Opening the catalog portion sheet wrote before Log.")

        let energy = app.staticTexts["foodDetail.liveNutrition.energy"]
        XCTAssertNotNil(scrollToElement(
            "foodDetail.liveNutrition.energy",
            marker: "foodDetail.amount.field",
            direction: .upward,
        ))
        XCTAssertGreaterThan(energy.frame.height, 20, "The live nutrition figure is not readable.")
        XCTAssertTrue(app.staticTexts["foodDetail.liveNutrition.protein"].exists)
        XCTAssertTrue(app.staticTexts["foodDetail.liveNutrition.carbs"].exists)
        XCTAssertTrue(app.staticTexts["foodDetail.liveNutrition.fat"].exists)
        captureVisual("nutrition-food-log-live")

        let details = try revealFanoutControl("foodLog.details", marker: "foodDetail.amount.field")
        details.tap()
        XCTAssertTrue(app.staticTexts["foodDetail.header"].waitForExistence(timeout: Timeout.long),
                      "The read-only food details header is missing.")
        XCTAssertTrue(app.descendants(matching: .any)["foodDetail.nutritionPreview"]
            .waitForExistence(timeout: Timeout.long),
            "The read-only nutrition table is missing.")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(amount.value as? String, amountBeforeDetails,
                       "Returning from Nutrition details lost the catalog portion.")
        let cancelFoodLog = app.buttons["foodLog.cancel"]
        XCTAssertTrue(cancelFoodLog.waitForExistence(timeout: Timeout.normal) && cancelFoodLog.isHittable)
        cancelFoodLog.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !foodLogSheet.exists },
                      "Cancel did not close the portion sheet.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { !self.app.keyboards.firstMatch.exists },
            "Cancel restored the Search keyboard.",
        )
        XCTAssertEqual(searchField().value as? String, "apple",
                       "Cancel did not preserve the catalog query.")

        let returnedField = try focusSearchField()
        XCTAssertEqual(returnedField.value as? String, "apple",
                       "Focusing the returned Search field changed its query.")
        XCTAssertTrue(app.segmentedControls["scopeBar"].buttons["History"].isSelected,
                      "Cancel did not preserve the History scope.")

        let final = try fixtureState()
        XCTAssertEqual(final.logPostAttempts, baseline.logPostAttempts + 1,
                       "Reviewing and canceling the catalog portion sheet wrote another log.")
        XCTAssertEqual(final.logCount, baseline.logCount + 1,
                       "Reviewing and canceling the catalog portion sheet created another row.")
    }

    private func barcodeField() -> XCUIElement {
        app.descendants(matching: .any)["search.barcode.field"]
    }

    private func openScanner() throws {
        let field = barcodeField()
        if field.exists, field.isHittable {
            return
        }
        let scan = app.buttons["search.scanBarcode"]
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            scan.exists && scan.isHittable
        }) else {
            throw HarnessError(description: "The scan barcode button is not reachable.\n\(app.debugDescription)")
        }
        scan.tap()
        guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            field.exists && field.isHittable
        }) else {
            throw HarnessError(description: "The scanner barcode field is not reachable.\n\(app.debugDescription)")
        }
    }

    private func submitBarcode(
        _ code: String,
        captureKeyboardVisual: Bool = false,
    ) throws {
        try openScanner()
        let field = barcodeField()
        field.tap()
        // An empty field reports its placeholder as `value`, so treat that as empty.
        if let prior = field.value as? String,
           !prior.isEmpty,
           prior != field.placeholderValue
        {
            let clear = field.buttons["Clear text"]
            if clear.exists, clear.isHittable {
                clear.tap()
                guard CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
                    let current = self.barcodeField()
                    return current.exists && current.isHittable && current.value as? String != prior
                }) else {
                    throw HarnessError(description: "The scanner field did not clear the previous barcode.")
                }
            } else {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: prior.count))
            }
        }
        field.typeText(code)
        XCTAssertEqual(field.value as? String, code, "The scanner field changed the barcode.")
        let keyboardLookup = app.buttons["search.barcode.keyboardLookup"]
        XCTAssertTrue(keyboardLookup.waitForExistence(timeout: Timeout.normal),
                      "Barcode keyboard Look up is missing.")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal, condition: {
            keyboardLookup.isHittable && keyboardLookup.isEnabled
        }), "Barcode keyboard Look up is not actionable.")
        if captureKeyboardVisual {
            captureVisual("add-food-barcode-keyboard")
        }
        keyboardLookup.tap()
    }

    private func assertBarcodePairEqualWidth() {
        let scan = app.buttons["search.barcode.scanButton"]
        let lookup = app.buttons["search.barcode.lookupButton"]
        XCTAssertTrue(scan.waitForExistence(timeout: Timeout.normal),
                      "The barcode Scan control is missing.")
        XCTAssertTrue(lookup.waitForExistence(timeout: Timeout.normal),
                      "The barcode Look up control is missing.")
        XCTAssertEqual(scan.frame.width, lookup.frame.width, accuracy: 1,
                       "Scan and Look up must be equal-width.")
        if ProcessInfo.processInfo.environment["CALCO_BARCODE_PAIR_STACKED"] == "1" {
            XCTAssertEqual(scan.frame.minX, lookup.frame.minX, accuracy: 1,
                           "Stacked Scan and Look up must share one full-width column.")
            XCTAssertLessThan(scan.frame.maxY, lookup.frame.minY + 1,
                              "Scan must sit above Look up when the barcode pair stacks.")
        } else {
            XCTAssertEqual(scan.frame.minY, lookup.frame.minY, accuracy: 1,
                           "Scan and Look up must sit on one barcode row at default text size.")
        }
    }

    func testSearchBarcodeFoundOpensPortionAndUnknownOffersAdHocActions() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        func assertNoWrites() throws {
            let current = try mockCounts()
            XCTAssertEqual(current.logAttempts, baseline.logAttempts)
            XCTAssertEqual(current.logCount, baseline.logCount)
            XCTAssertEqual(Set(current.logs.map(\.id)), Set(baseline.logs.map(\.id)))
            XCTAssertEqual(current.foodCreates, baseline.foodCreates)
        }
        XCTAssertTrue(tapTab("Search"))
        try openScanner()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.barcodeField().placeholderValue == "Enter barcode"
        })
        assertBarcodePairEqualWidth()
        XCTAssertEqual(app.buttons["search.barcode.lookupButton"].label, "Look up",
                       "The barcode primary action must stay Look up.")
        XCTAssertEqual(app.buttons["search.barcode.scanButton"].label, "Scan",
                       "The barcode secondary action must stay Scan.")
        captureVisual("search-barcode-pair")
        try submitBarcode("0123456789012")

        let sheet = app.descendants(matching: .any)["foodLog.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long), "The hit should open the portion sheet directly.")
        let note = app.descendants(matching: .any)["foodLog.lookupNote"]
        XCTAssertTrue(note.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(note.label, "Imported from Open Food Facts")
        XCTAssertTrue(app.navigationBars["Log food"].exists)
        // The section's identifier replaces the child's, so the first header text is the food name.
        let sheetName = app.staticTexts["foodDetail.header"].firstMatch
        XCTAssertTrue(sheetName.waitForExistence(timeout: Timeout.normal)
            && sheetName.label.localizedCaseInsensitiveContains("Native QA Apple"),
            "The log sheet must show the full food name once, wrapping in its header.")
        let amount = app.textFields["foodDetail.amount.field"]
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(amount.value as? String, "100")
        let unit = app.buttons["foodDetail.unit.picker"]
        XCTAssertTrue((unit.label + " " + (unit.value as? String ?? "")).contains("Gram"))
        XCTAssertNotNil(scrollToElement(
            "foodDetail.liveNutrition.energy", marker: "foodDetail.amount.field", direction: .upward,
        ))
        for (macro, expected) in [("energy", "100"), ("protein", "1"), ("carbs", "20"), ("fat", "0.5")] {
            let value = app.staticTexts["foodDetail.liveNutrition.\(macro)"]
            XCTAssertTrue(value.exists)
            let label = value.label
            let number = try XCTUnwrap(label.range(of: #"[0-9]+(?:[.,][0-9]+)?"#, options: .regularExpression))
            XCTAssertEqual(
                label[number].replacingOccurrences(of: ",", with: "."),
                expected,
                "Unexpected \(macro): \(label)",
            )
        }
        XCTAssertEqual(app.buttons["foodLog.submit"].label, "Log",
                       "The portion sheet primary action must read Log.")
        try assertNoWrites()
        try tapFanoutButton("foodLog.cancel")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !sheet.exists })
        XCTAssertFalse(barcodeField().exists,
                       "Cancelling the log sheet must not re-present the scanner.")
        XCTAssertNotEqual(searchField().value as? String, "0123456789012",
                          "The scanner must not write the barcode into the search field.")
        try assertNoWrites()

        try openScanner()
        try submitBarcode("0012345")
        let noFood = app.staticTexts["search.barcode.notFound"]
        XCTAssertTrue(noFood.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(noFood.label, "No food found for that barcode.")
        let assistant = app.buttons["search.barcode.createWithAI"]
        let manual = app.buttons["search.barcode.enterManually"]
        XCTAssertTrue(assistant.exists && manual.exists)
        XCTAssertEqual(assistant.label, "Create with AI")
        XCTAssertEqual(manual.label, "Enter manually")
        captureVisual("search-barcode-not-found")
        try assertNoWrites()
        XCTAssertFalse(sheet.exists)

        try dismissSearchKeyboardIfNeeded(contentMarker: "search.barcode.notFound")
        try revealFanoutControl("search.barcode.enterManually", marker: "search.barcode.notFound").tap()
        let adHoc = app.descendants(matching: .any)["library.adHoc"]
        XCTAssertTrue(adHoc.waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.navigationBars["Ad-hoc food"].exists)
        XCTAssertTrue(app.textFields["Food name"].waitForExistence(timeout: Timeout.long))
        let saveToggle = app.switches["library.adHoc.saveToFoods"]
        XCTAssertTrue(saveToggle.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(saveToggle.label, "Save to My Foods")
        XCTAssertEqual(saveToggle.value as? String, "0", "Save to My Foods defaults off.")
        XCTAssertFalse(app.textFields["library.adHoc.categories"].exists)
        XCTAssertFalse(app.buttons["library.adHoc.serving.add"].exists)
        let adHocName = app.textFields["Food name"]
        adHocName.tap()
        adHocName.typeText("One-off barcode food")
        try dismissFanoutLibraryKeyboard()
        for (code, value) in [("ENERGY_KCAL", "100"), ("PROTEIN_G", "4"), ("CARBS_G", "10"), ("FAT_G", "2")] {
            let field = try revealFanoutControl("library.nutrient.\(code).field", marker: "library.adHoc")
            XCTAssertTrue(replaceFieldText(field, with: value))
            XCTAssertEqual(field.value as? String, value)
            if code != "FAT_G" {
                try dismissFanoutLibraryKeyboard()
            }
        }
        let review = app.buttons["library.adHoc.review"]
        XCTAssertTrue(review.isHittable, "Pinned Review is covered by the keyboard.\n\(app.debugDescription)")
        XCTAssertEqual(app.buttons.matching(identifier: "library.adHoc.review").count, 1)
        review.tap()
        let reviewAlert = app.alerts.firstMatch
        XCTAssertTrue(reviewAlert.waitForExistence(timeout: Timeout.normal))
        XCTAssertFalse(reviewAlert.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Also saves it to My Foods."),
        ).firstMatch.exists, "Log-only review must not say it also saves to My Foods.")
        reviewAlert.buttons["Cancel"].tap()
        try assertNoWrites()
        review.tap()
        let adHocConfirm = app.buttons["library.adHoc.review.confirm"].firstMatch
        XCTAssertTrue(adHocConfirm.waitForExistence(timeout: Timeout.normal),
                      "The ad hoc review confirmation is missing.")
        XCTAssertEqual(adHocConfirm.label, "Log",
                       "library.adHoc.review.confirm must drop the noun.")
        try tapFanoutButton("library.adHoc.review.confirm")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !adHoc.exists })
        XCTAssertFalse(barcodeField().exists,
                       "The scanner must stay dismissed after logging the ad-hoc food.")
        XCTAssertEqual(try mockCounts().logAttempts, baseline.logAttempts + 1)
        XCTAssertEqual(try mockCounts().logCount, baseline.logCount + 1)
        XCTAssertEqual(try mockCounts().foodCreates, baseline.foodCreates)
    }

    func testSearchMealResultOpensMealAndLogs() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        XCTAssertTrue(tapTab("Search"))
        let field = try focusSearchField()
        field.typeText("Native QA Meal")
        let mealRow = app.buttons["search.result.meal.qa-meal-1"]
        XCTAssertTrue(mealRow.waitForExistence(timeout: Timeout.long),
                      "The Native QA Meal result is missing.\n\(app.debugDescription)")
        mealRow.tap()
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.long), "The meal detail did not open.")
        try tapFanoutButton("meals.detail.openLog")
        let sheet = app.descendants(matching: .any)["meals.log.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long),
                      "Meals log sheet did not open.\n\(app.debugDescription)")
        XCTAssertEqual(app.textFields["foodDetail.amount.field"].value as? String, "100")
        let unit = app.buttons["foodDetail.unit.picker"]
        XCTAssertTrue((unit.label + " " + (unit.value as? String ?? "")).contains("Gram"))
        try tapFanoutButton("meals.detail.log")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !sheet.exists },
                      "The meal log task did not dismiss after submission.")
        let logged = try fixtureState()
        XCTAssertEqual(logged.logPostAttempts, baseline.logAttempts + 1)
        XCTAssertEqual(logged.logCount, baseline.logCount + 1)
        XCTAssertEqual(logged.logs.last?.amount, "100")
        XCTAssertEqual(logged.logs.last?.unit, "g")
    }

    func testSearchBarcodeScannerHitShowsFoodLogSheet() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        XCTAssertTrue(tapTab("Search"))
        try openScanner()
        try submitBarcode("0123456789012")
        let sheet = app.descendants(matching: .any)["foodLog.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long),
                      "The barcode hit did not open the portion sheet.")
        XCTAssertTrue(app.navigationBars["Log food"].exists)
        // The section's identifier replaces the child's, so the first header text is the food name.
        let name = app.staticTexts["foodDetail.header"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(name.label.localizedCaseInsensitiveContains("Native QA Apple"),
                      "The log sheet must show the scanned food name: \(name.label)")
        XCTAssertEqual(app.textFields["foodDetail.amount.field"].value as? String, "100")
        let unit = app.buttons["foodDetail.unit.picker"]
        XCTAssertTrue((unit.label + " " + (unit.value as? String ?? "")).contains("Gram"))
        XCTAssertEqual(try mockCounts().logAttempts, baseline.logAttempts)
        XCTAssertEqual(try mockCounts().logCount, baseline.logCount)
        try tapFanoutButton("foodLog.cancel")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !sheet.exists },
                      "Cancel did not close the portion sheet.")
    }

    func testSearchBarcodeScannerNotFoundEnterManuallyShowsAdHocSheet() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        XCTAssertTrue(tapTab("Search"))
        try openScanner()
        try submitBarcode("0012345")
        let noFood = app.staticTexts["search.barcode.notFound"]
        XCTAssertTrue(noFood.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(noFood.label, "No food found for that barcode.")
        XCTAssertTrue(app.buttons["search.barcode.enterManually"].exists)
        try dismissSearchKeyboardIfNeeded(contentMarker: "search.barcode.notFound")
        try revealFanoutControl("search.barcode.enterManually", marker: "search.barcode.notFound").tap()
        let adHoc = app.descendants(matching: .any)["library.adHoc"]
        XCTAssertTrue(adHoc.waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.navigationBars["Ad-hoc food"].exists)
        XCTAssertTrue(app.textFields["Food name"].waitForExistence(timeout: Timeout.long))
        XCTAssertFalse(barcodeField().exists, "The scanner must dismiss before the ad-hoc sheet.")
        XCTAssertEqual(try mockCounts().logAttempts, baseline.logAttempts)
    }

    func testSearchAdHocEnterManuallyWithSaveToFoodsCreatesFoodAndLogsProduct() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        XCTAssertEqual(baseline.logAttempts, 0)
        XCTAssertTrue(tapTab("Search"), "The Search tab is not reachable.")
        XCTAssertTrue(searchField().waitForExistence(timeout: Timeout.normal))
        XCTAssertFalse(
            app.descendants(matching: .any)["search.adHoc"].exists,
            "The removed inline ad-hoc section is still rendered.\n\(app.debugDescription)",
        )
        XCTAssertFalse(
            app.staticTexts["Create an ad-hoc food log"].exists,
            "The removed ad-hoc section title is still rendered.\n\(app.debugDescription)",
        )
        XCTAssertFalse(
            app.staticTexts["Log a one-off food, or save it to My Foods while logging."].exists,
            "The removed ad-hoc section description is still rendered.\n\(app.debugDescription)",
        )
        let searchAdd = app.buttons["search.add"]
        XCTAssertTrue(
            searchAdd.waitForExistence(timeout: Timeout.normal) && searchAdd.isHittable,
            "The Search toolbar add menu is missing.\n\(app.debugDescription)",
        )
        XCTAssertEqual(
            searchAdd.label,
            CreationMenu.searchTriggerLabel,
            "The Search toolbar add menu label changed.\n\(app.debugDescription)",
        )

        for scope in ["History", "My Foods", "All", "My Meals"] {
            try selectSearchScope(scope)
            try dismissSearchKeyboardIfNeeded(contentMarker: "search.loggingContext")
            let scopeAdd = app.buttons["search.add"]
            XCTAssertTrue(
                scopeAdd.exists && scopeAdd.isHittable,
                "The Search add menu is missing in the \(scope) scope.\n\(app.debugDescription)",
            )
            _ = try openCreationMenu(
                trigger: CreationMenu.searchTrigger,
                header: CreationMenu.searchHeader,
                actions: CreationMenu.searchActions,
            )
            try dismissSearchCreationMenu(actions: CreationMenu.searchActions)
        }

        try openSearchAdHocActionWithRaisedKeyboard(
            "search.adHoc.enterManually",
            settledControls: [
                app.switches["library.adHoc.saveToFoods"],
                app.textFields["Food name"],
            ],
        )
        XCTAssertTrue(app.descendants(matching: .any)["library.adHoc"]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.navigationBars["Ad-hoc food"].exists)
        let saveToggle = app.switches["library.adHoc.saveToFoods"]
        XCTAssertTrue(saveToggle.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(saveToggle.label, "Save to My Foods")
        XCTAssertEqual(saveToggle.value as? String, "0")
        XCTAssertTrue(
            app.staticTexts["Save this as a reusable custom food before logging it."].exists,
        )
        XCTAssertFalse(app.textFields["library.adHoc.categories"].exists)
        XCTAssertFalse(app.buttons["library.adHoc.serving.add"].exists)

        let name = app.textFields["Food name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        name.tap()
        name.typeText("Native QA Ad Hoc")
        try dismissFanoutLibraryKeyboard()

        setFormSwitch("library.adHoc.saveToFoods", on: true, marker: "library.adHoc")
        let categories = app.textFields["library.adHoc.categories"]
        XCTAssertTrue(categories.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(app.staticTexts["Separate categories with commas."]
            .waitForExistence(timeout: Timeout.normal))
        categories.tap()
        XCTAssertTrue(replaceFieldText(categories, with: "Grain, grain, Breakfast"))
        try dismissFanoutLibraryKeyboard()

        let addServing = try XCTUnwrap(
            scrollToElement(
                "library.adHoc.serving.add", marker: "library.adHoc", direction: .upward,
            ),
            "The servings section is not reachable after enabling Save to My Foods.",
        )
        XCTAssertTrue(addServing.exists)

        for (code, value) in [("ENERGY_KCAL", "100"), ("PROTEIN_G", "4"),
                              ("CARBS_G", "10"), ("FAT_G", "2")]
        {
            let field = try revealFanoutControl("library.nutrient.\(code).field", marker: "library.adHoc")
            XCTAssertTrue(replaceFieldText(field, with: value))
            XCTAssertEqual(field.value as? String, value)
            try dismissFanoutLibraryKeyboard()
        }

        try revealFanoutControl("library.adHoc.serving.add", marker: "library.adHoc").tap()
        let unitField = app.textFields["Serving unit"].firstMatch
        let gramsField = app.textFields["Grams per serving"].firstMatch
        XCTAssertNotNil(scrollToElement("Serving unit", marker: "library.adHoc", direction: .down))
        XCTAssertTrue(unitField.waitForExistence(timeout: Timeout.normal))
        XCTAssertNotNil(scrollToElement("Grams per serving", marker: "library.adHoc", direction: .down))
        XCTAssertTrue(gramsField.waitForExistence(timeout: Timeout.normal))
        unitField.tap()
        unitField.typeText("slice")
        try dismissFanoutLibraryKeyboard()
        gramsField.tap()
        gramsField.typeText("25")
        try dismissFanoutLibraryKeyboard()

        let beforeReview = try mockCounts()
        XCTAssertEqual(beforeReview.foodCreates, baseline.foodCreates)
        XCTAssertEqual(beforeReview.logAttempts, baseline.logAttempts)
        XCTAssertEqual(beforeReview.logCreateAttempts, baseline.logCreateAttempts)
        XCTAssertEqual(beforeReview.adHocLogAttempts, baseline.adHocLogAttempts)

        try tapFanoutButton("library.adHoc.review")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(alert.staticTexts["Review log"].exists)
        XCTAssertTrue(alert.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Native QA Ad Hoc"),
        ).firstMatch.exists)
        XCTAssertTrue(alert.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Also saves it to My Foods."),
        ).firstMatch.exists)
        let confirm = app.buttons["library.adHoc.review.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(confirm.label, "Log")
        try tapFanoutButton("library.adHoc.review.confirm")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.descendants(matching: .any)["library.adHoc"].exists
        })
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            guard let counts = try? self.mockCounts() else { return false }
            return counts.foodCreates == baseline.foodCreates + 1
                && counts.logCount == baseline.logCount + 1
        })

        let final = try mockCounts()
        XCTAssertEqual(final.foodCreates, baseline.foodCreates + 1, "one POST /api/foods/custom")
        XCTAssertEqual(final.customFoodCount, baseline.customFoodCount + 1)
        XCTAssertEqual(final.logCreateAttempts, baseline.logCreateAttempts + 1, "one POST /api/logs")
        XCTAssertEqual(final.adHocLogAttempts, baseline.adHocLogAttempts, "zero POST /api/logs/ad-hoc")
        XCTAssertEqual(final.logAttempts, baseline.logAttempts + 1)
        XCTAssertEqual(final.logCount, baseline.logCount + 1)
        let body = try XCTUnwrap(final.lastCustomFoodCreate)
        XCTAssertEqual(body.name, "Native QA Ad Hoc")
        XCTAssertNil(body.brand)
        XCTAssertEqual(body.categories, ["grain", "breakfast"])
        XCTAssertEqual(body.defaultQuantity, 100)
        XCTAssertEqual(body.defaultUnit, "g")
        XCTAssertEqual(body.servings.map(\.unit), ["slice"])
        XCTAssertEqual(body.servings.map(\.gramsPerUnit), [25])
        let nutrientAmounts = Dictionary(
            uniqueKeysWithValues: body.nutrients.map { ($0.code, $0.amountPer100g) },
        )
        XCTAssertEqual(nutrientAmounts["ENERGY_KCAL"], 100)
        XCTAssertEqual(nutrientAmounts["PROTEIN_G"], 4)
        XCTAssertEqual(nutrientAmounts["CARBS_G"], 10)
        XCTAssertEqual(nutrientAmounts["FAT_G"], 2)
        XCTAssertEqual(final.logs.last?.amount, "100")
        XCTAssertEqual(final.logs.last?.unit, "g")
        XCTAssertNil(final.logs.last?.mealSlot)
    }

    func testSearchAdHocCreateWithAIAcceptedDraftSavesToFoodsAndLogsProduct() throws {
        try resetFixture(assistantEnabled: true)
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        XCTAssertEqual(baseline.logAttempts, 0)
        XCTAssertTrue(tapTab("Search"), "The Search tab is not reachable.")
        XCTAssertTrue(searchField().waitForExistence(timeout: Timeout.normal))
        XCTAssertFalse(
            app.descendants(matching: .any)["search.adHoc"].exists,
            "The removed inline ad-hoc section is still rendered.\n\(app.debugDescription)",
        )
        try openSearchAdHocActionWithRaisedKeyboard(
            "search.adHoc.createWithAI",
            settledControls: [app.textFields["assistant.composer"]],
        )
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.buttons["assistant.send"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["library.adHoc"].exists)

        sendAssistantPrompt("I ate a bowl of oats for breakfast.")
        let accept = app.buttons["assistant.draft.accept"]
        XCTAssertTrue(accept.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(try mockCounts().assistantLastPurpose, "ad_hoc_log")
        XCTAssertEqual(try mockCounts().draftRequests, baseline.draftRequests + 1)
        XCTAssertTrue(app.staticTexts["Native QA AI Oats"].exists)
        captureVisual("search-adHoc-ai-draft")
        XCTAssertEqual(try mockCounts().foodCreates, baseline.foodCreates)
        XCTAssertEqual(try mockCounts().logAttempts, baseline.logAttempts)

        accept.tap()
        XCTAssertTrue(app.descendants(matching: .any)["library.adHoc"]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.navigationBars["Ad-hoc food"].waitForExistence(timeout: Timeout.normal))
        XCTAssertFalse(app.descendants(matching: .any)["library.editor"].exists)
        let name = app.textFields["Food name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(name.value as? String, "Native QA AI Oats")
        let amount = app.textFields["library.adHoc.amount"]
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(amount.value as? String, "1")
        let portionWeight = app.textFields["library.adHoc.portionWeight"]
        XCTAssertTrue(portionWeight.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(portionWeight.value as? String, "40")
        let saveToggle = app.switches["library.adHoc.saveToFoods"]
        XCTAssertTrue(saveToggle.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(saveToggle.label, "Save to My Foods")
        XCTAssertEqual(saveToggle.value as? String, "0")
        XCTAssertFalse(app.textFields["library.adHoc.categories"].exists)

        setFormSwitch("library.adHoc.saveToFoods", on: true, marker: "library.adHoc")
        let categories = app.textFields["library.adHoc.categories"]
        XCTAssertTrue(categories.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(categories.value as? String, "breakfast")
        let unitField = app.textFields["Serving unit"].firstMatch
        let gramsField = app.textFields["Grams per serving"].firstMatch
        XCTAssertNotNil(scrollToElement("Serving unit", marker: "library.adHoc", direction: .upward))
        XCTAssertTrue(unitField.waitForExistence(timeout: Timeout.normal))
        XCTAssertNotNil(scrollToElement("Grams per serving", marker: "library.adHoc", direction: .upward))
        XCTAssertTrue(gramsField.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(unitField.value as? String, "bowl")
        XCTAssertEqual(gramsField.value as? String, "40")
        XCTAssertNotNil(scrollToElement(
            "library.adHoc.serving.add", marker: "library.adHoc", direction: .upward,
        ))

        let beforeReview = try mockCounts()
        XCTAssertEqual(beforeReview.foodCreates, baseline.foodCreates)
        XCTAssertEqual(beforeReview.logAttempts, baseline.logAttempts)

        try tapFanoutButton("library.adHoc.review")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(alert.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Native QA AI Oats"),
        ).firstMatch.exists)
        XCTAssertTrue(alert.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Also saves it to My Foods."),
        ).firstMatch.exists)
        let confirm = app.buttons["library.adHoc.review.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(confirm.label, "Log")
        try tapFanoutButton("library.adHoc.review.confirm")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.descendants(matching: .any)["library.adHoc"].exists
        })
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            guard let counts = try? self.mockCounts() else { return false }
            return counts.foodCreates == baseline.foodCreates + 1
                && counts.logCount == baseline.logCount + 1
        })

        let final = try mockCounts()
        XCTAssertEqual(final.foodCreates, baseline.foodCreates + 1)
        XCTAssertEqual(final.customFoodCount, baseline.customFoodCount + 1)
        XCTAssertEqual(final.logCreateAttempts, baseline.logCreateAttempts + 1)
        XCTAssertEqual(final.adHocLogAttempts, baseline.adHocLogAttempts, "zero POST /api/logs/ad-hoc")
        XCTAssertEqual(final.logAttempts, baseline.logAttempts + 1)
        XCTAssertEqual(final.logCount, baseline.logCount + 1)
        XCTAssertEqual(final.assistantLastPurpose, "ad_hoc_log")
        let body = try XCTUnwrap(final.lastCustomFoodCreate)
        XCTAssertEqual(body.name, "Native QA AI Oats")
        XCTAssertEqual(body.brand, "Native QA")
        XCTAssertEqual(body.categories, ["breakfast"])
        XCTAssertEqual(body.defaultQuantity, 1)
        XCTAssertEqual(body.defaultUnit, "bowl")
        XCTAssertEqual(body.servings.map(\.unit), ["bowl"])
        XCTAssertEqual(body.servings.map(\.gramsPerUnit), [40])
        let nutrientAmounts = Dictionary(
            uniqueKeysWithValues: body.nutrients.map { ($0.code, $0.amountPer100g) },
        )
        XCTAssertEqual(nutrientAmounts["ENERGY_KCAL"], 380)
        XCTAssertEqual(nutrientAmounts["PROTEIN_G"], 13.5)
        XCTAssertEqual(nutrientAmounts["CARBS_G"], 60.25)
        XCTAssertEqual(nutrientAmounts["FAT_G"], 7.5)
        XCTAssertEqual(final.logs.last?.amount, "1")
        XCTAssertEqual(final.logs.last?.unit, "bowl")
        XCTAssertNil(final.logs.last?.mealSlot)
    }

    /// Saving a food opens its detail. On iPhone that covers the list.
    private func returnToLibraryListAfterSave() throws {
        XCTAssertTrue(app.buttons["library.detail.edit"].waitForExistence(timeout: Timeout.long),
                      "Saving did not open the food detail.\n\(app.debugDescription)")
        let add = app.buttons["library.add"]
        if add.exists, add.isHittable {
            return
        }
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: Timeout.normal), "The detail has no Back.")
        back.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { add.exists && add.isHittable },
                      "The Library list did not return.")
    }

    /// Creation exits differ by layout: Cancel in an iPad pane, the guarded
    /// Back when dirty on iPhone, otherwise the system Back.
    private func libraryCreationEditorExit() -> XCUIElement {
        let cancel = app.buttons["library.editor.cancel"]
        let back = app.buttons["library.editor.back"]
        let systemBack = app.navigationBars.buttons["BackButton"].firstMatch
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            cancel.isHittable || back.isHittable || systemBack.isHittable
        }, "The creation editor has no hittable exit.\n\(app.debugDescription)")
        if cancel.exists {
            return cancel
        }
        if back.exists {
            return back
        }
        return systemBack
    }

    private func tapFoodEditorToolbarSave() throws {
        let save = app.buttons.matching(identifier: "library.editor.save")
        XCTAssertTrue(save.firstMatch.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(save.count, 1, "There must be exactly one toolbar Save.")
        XCTAssertTrue(save.firstMatch.isHittable && save.firstMatch.isEnabled)
        save.firstMatch.tap()
    }

    private func settleFoodEditorDiscard(confirm: Bool) throws {
        let alert = app.alerts["Discard unsaved changes?"]
        XCTAssertTrue(alert.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(alert.staticTexts["Your changes haven't been saved. Discard them?"].exists)
        alert.buttons[confirm ? "Discard changes" : "Cancel"].tap()
    }

    // MARK: - iPad split variants (regular width only)

    func testSearchCatalogTapOpensLogSheetDirectlyOnIPad() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        try XCTSkipUnless(app.frame.width >= 700, "Requires regular width.")
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(tapTab("Search"), "The Search tab is not reachable.")

        // Recents keep the direct sheet quick-log.
        let created = try logRecentAppleUsing50gShortcut()
        XCTAssertEqual(created.amount, "50", "The 50 g recent shortcut was not submitted.")
        let afterRecent = try fixtureState()
        XCTAssertEqual(afterRecent.logPostAttempts, baseline.logPostAttempts + 1)

        // In portrait catalog taps open the log sheet directly from the
        // single Search column; landscape shows two panes instead (covered
        // by testSearchLandscapeLogsBesideResultsOnIPad).
        let field = try focusSearchField()
        field.typeText("apple")
        let result = app.buttons["search.result.qa-apple"]
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { result.exists && result.isHittable },
                      "The debounced Native QA Apple catalog result is not reachable.")
        result.tap()

        let sheet = app.descendants(matching: .any)["foodLog.sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: Timeout.long),
                      "Tapping the catalog result did not open the log sheet directly.\n\(app.debugDescription)")
        XCTAssertFalse(app.buttons["search.detail.log"].exists,
                       "Search must not browse catalog results in a split detail.")
        let amount = app.textFields["foodDetail.amount.field"]
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long),
                      "The portion sheet did not load.\n\(app.debugDescription)")
        captureVisual("search-catalog-log-sheet")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts + 1,
                       "Opening the portion sheet wrote before Log.")
        try revealFanoutControl("foodLog.submit", marker: "foodDetail.amount.field").tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !sheet.exists },
                      "The catalog Log submission did not close the sheet.")
        XCTAssertTrue(waitForFixtureState {
            $0.logPostAttempts == self.baselineLogAttempts(afterRecent) + 1
        }, "The catalog Log action did not settle at exactly one more POST.")
    }

    func testSearchLandscapeLogsBesideResultsOnIPad() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        try rotateToTwoPaneLandscape()
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(tapTab("Search"), "The Search tab is not reachable.")

        // Landscape Search starts with results beside the empty detail pane.
        let emptyPane = app.descendants(matching: .any)["search.detail.empty"].firstMatch
        XCTAssertTrue(emptyPane.waitForExistence(timeout: Timeout.long),
                      "Landscape Search did not show the empty detail pane.\n\(app.debugDescription)")

        let field = try focusSearchField()
        field.typeText("apple")
        try submitNativeSearch()
        let apple = app.buttons["search.result.qa-apple"].firstMatch
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { apple.exists && apple.isHittable },
                      "The Native QA Apple catalog result is not reachable beside the detail pane.")
        apple.tap()

        let form = app.descendants(matching: .any)["foodLog.sheet"].firstMatch
        let amount = app.textFields["foodDetail.amount.field"].firstMatch
        // The section's identifier replaces the child's, so the first header text is the food name.
        let name = app.staticTexts["foodDetail.header"].firstMatch
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long),
                      "Tapping the apple result did not open the log form in the detail pane.\n\(app.debugDescription)")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            name.exists && name.label.localizedCaseInsensitiveContains("Native QA Apple")
        }, "The log form did not show the apple.\n\(app.debugDescription)")
        XCTAssertTrue(form.exists, "The log form container foodLog.sheet is missing.\n\(app.debugDescription)")
        XCTAssertTrue(apple.exists && apple.isHittable,
                      "The apple result must stay reachable beside the form. "
                          + "exists=\(apple.exists) hittable=\(apple.isHittable)\n\(app.debugDescription)")

        // Selecting another result replaces the open form instead of writing.
        let pear = app.buttons["search.result.qa-pear"].firstMatch
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { pear.exists && pear.isHittable },
                      "The Native QA Pear catalog result is not reachable beside the open form.")
        pear.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            name.exists && name.label.localizedCaseInsensitiveContains("Native QA Pear")
                && amount.exists
        }, "Tapping the pear result did not replace the form with the pear food.\n\(app.debugDescription)")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts,
                       "Replacing the open form with another result wrote a log.")
        XCTAssertEqual(try fixtureState().logCount, baseline.logCount,
                       "Replacing the open form created a log row.")

        XCTAssertTrue(replaceFieldText(amount, with: "50"), "The 50 amount was not retained.")
        try tapFanoutButton("logForm.keyboard.done")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
            !self.app.keyboards.firstMatch.exists
        }, "The amount keyboard did not dismiss before rotating.")

        // Portrait keeps the same form, typed amount included, as a sheet.
        XCTAssertTrue(rotateIPad(to: .portrait) { $0 < 1060 },
                      "The iPad did not rotate to portrait. frame=\(app.frame)")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            form.exists && amount.exists && amount.value as? String == "50"
        }, "Rotating to portrait did not keep the typed 50 amount in the sheet.\n\(app.debugDescription)")
        XCTAssertEqual(amount.value as? String, "50", "The portrait sheet lost the typed amount.")

        XCTAssertTrue(rotateIPad(to: .landscapeRight) { $0 >= 1060 },
                      "The iPad did not rotate back to landscape. frame=\(app.frame)")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            form.exists && amount.exists && amount.isHittable && amount.value as? String == "50"
        }, "Rotating back did not return the 50-amount form to the detail pane.\n\(app.debugDescription)")

        try revealFanoutControl("foodLog.submit", marker: "foodDetail.amount.field").tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            emptyPane.exists && !form.exists
        }, "Logging beside the results did not return to the empty detail pane.")
        XCTAssertEqual(searchField().value as? String, "apple", "Logging changed the Search query.")
        XCTAssertTrue(waitForFixtureState {
            $0.logPostAttempts == baseline.logPostAttempts + 1
                && $0.logCount == baseline.logCount + 1
        }, "The beside-results Log did not settle at exactly one more POST and row.")
        let afterLog = try fixtureState()
        XCTAssertEqual(afterLog.logPostAttempts, baseline.logPostAttempts + 1,
                       "Logging beside the results did not grow log POSTs by exactly 1.")
        // The replacement form (edited to 50) was submitted, not the default 100 of the apple form.
        let knownIDs = Set(baseline.logs.map(\.id))
        let newLogs = afterLog.logs.filter { !knownIDs.contains($0.id) }
        XCTAssertEqual(newLogs.map(\.amount), ["50"],
                       "The logged row is not the replacement form's 50 amount: \(newLogs)")

        // Selection is not stuck: the apple form opens again.
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { apple.exists && apple.isHittable },
                      "The apple result is not reachable after logging.")
        apple.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            form.exists && amount.exists && name.exists
                && name.label.localizedCaseInsensitiveContains("Native QA Apple")
        }, "Tapping the apple again did not reopen its log form.\n\(app.debugDescription)")
    }

    private func baselineLogAttempts(_ state: FixtureState) -> Int {
        state.logPostAttempts
    }

    func testLibrarySplitFoodEditCancelDiscardAndSaveReturnsToDetail() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        try XCTSkipUnless(app.frame.width >= 700, "Library split requires regular width.")
        let beforeCounters = try fanoutLibraryCounters()
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)

        // Create in the detail pane, then drive the split detail.
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.add.custom",
        )
        let name = app.textFields["library.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long),
                      "The manual Library editor did not open.")
        name.tap()
        name.typeText("CRUD QA Food")
        try dismissFanoutLibraryKeyboard()
        for (code, value) in [("ENERGY_KCAL", "175"), ("PROTEIN_G", "10"),
                              ("CARBS_G", "20"), ("FAT_G", "5")]
        {
            let field = try revealFanoutControl("library.nutrient.\(code).field",
                                                marker: "library.editor.name")
            XCTAssertTrue(replaceFieldText(field, with: value),
                          "The required \(code) amount was not replaced.")
            try dismissFanoutLibraryKeyboard()
        }
        try tapFoodEditorToolbarSave()
        try returnToLibraryListAfterSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            let rows = self.libraryFoodRows()
            return rows.count == 1 && (rows.first?.label.contains("CRUD QA Food") ?? false)
        }, "Exactly one named saved food row did not return to Library.\n\(app.debugDescription)")
        let row = try XCTUnwrap(libraryFoodRows().first, "The saved food row is missing.")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["library.detail"]
            .waitForExistence(timeout: Timeout.long), "The food detail did not open.")

        // Edit swaps the detail column to the editor with exactly one exit:
        // the split Cancel (no custom dirty Back alongside it).
        try tapFanoutButton("library.detail.edit")
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long), "The edit editor did not open.")
        let cancel = app.buttons["library.editor.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: Timeout.normal) && cancel.isHittable,
                      "The split editor must offer its Cancel action.")
        XCTAssertFalse(app.buttons["library.editor.back"].exists,
                       "The split editor must not duplicate Cancel with a custom Back.")

        // Clean Cancel returns to Show without writing.
        cancel.tap()
        XCTAssertTrue(app.buttons["library.detail.edit"].waitForExistence(timeout: Timeout.normal),
                      "Clean Cancel did not return to the food detail.")
        XCTAssertEqual(try fanoutLibraryCounters().updates, beforeCounters.updates)

        // Dirty Cancel preserves the discard confirmation, then returns to Show.
        try tapFanoutButton("library.detail.edit")
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(replaceFieldText(name, with: "Discarded split edit"))
        XCTAssertFalse(app.buttons["library.editor.back"].exists,
                       "Dirty split editor must keep exactly one exit affordance (Cancel).")
        try tapFanoutButton("library.editor.cancel")
        try settleFoodEditorDiscard(confirm: false)
        XCTAssertEqual(name.value as? String, "Discarded split edit",
                       "Cancelling the discard lost the dirty edit.")
        try tapFanoutButton("library.editor.cancel")
        try settleFoodEditorDiscard(confirm: true)
        XCTAssertTrue(app.buttons["library.detail.edit"].waitForExistence(timeout: Timeout.normal),
                      "Confirmed discard did not return to the food detail.")
        XCTAssertEqual(try fanoutLibraryCounters().updates, beforeCounters.updates)

        // Save swaps back to a refreshed Show beside the updated sidebar row.
        try tapFanoutButton("library.detail.edit")
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(clearFieldText(name), "The food name could not be cleared before editing.")
        name.typeText("CRUD QA Food Edited")
        try dismissFanoutLibraryKeyboard()
        try tapFoodEditorToolbarSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            self.app.buttons["library.detail.edit"].exists && self.app.buttons["library.detail.edit"].isHittable
        }, "Save did not return to the food detail in the split.\n\(app.debugDescription)")
        assertVisibleLibraryDetailName("CRUD QA Food Edited")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.libraryFoodRows().contains { $0.label.localizedCaseInsensitiveContains("CRUD QA Food Edited") }
        }, "The renamed row did not appear in the split sidebar.")
        XCTAssertEqual(try fanoutLibraryCounters().updates, beforeCounters.updates + 1,
                       "Edit did not issue exactly one food PUT.")
    }

    /// Choosing one food after another in the iPad Library must load the second
    /// one; a replaced detail used to stay on its loading state.
    func testLibraryChoosingFoodsOneAfterAnotherLoadsEachOnIPad() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        try XCTSkipUnless(app.frame.width >= 700, "The detail pane requires regular width.")
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)
        let firstID = try createLibraryFoodForSwipeJourney(named: "Select Alpha")
        let secondID = try createLibraryFoodForSwipeJourney(named: "Select Beta", existingRows: 1)

        for (id, name) in [(firstID, "Select Alpha"), (secondID, "Select Beta"),
                           (firstID, "Select Alpha"), (secondID, "Select Beta")]
        {
            let row = app.descendants(matching: .any)["library.row.\(id)"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: Timeout.long), "The \(name) row is missing.")
            row.tap()
            XCTAssertTrue(app.buttons["library.detail.edit"].firstMatch.waitForExistence(timeout: Timeout.long),
                          "Choosing \(name) did not finish loading its detail.\n\(app.debugDescription)")
            assertVisibleLibraryDetailName(name)
        }
    }

    func testAssistantPhotoControlsHiddenWhenImagesUnsupported() throws {
        try resetFixture(assistantEnabled: true, assistantSupportsImages: false)
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.createWithAI",
        )
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(app.buttons["assistant.send"].waitForExistence(timeout: Timeout.normal))
        XCTAssertFalse(app.descendants(matching: .any)["assistant.photos.optional"].exists)
        XCTAssertFalse(app.buttons["assistant.photos.choose"].exists)
        XCTAssertFalse(app.buttons["assistant.photos.take"].exists)
        XCTAssertFalse(app.staticTexts["Photos (optional)"].exists)
        XCTAssertFalse(app.staticTexts["Four photos attached (maximum)."].exists)
        sendAssistantPrompt("Draft a 100 g oat food with four macros for review.")
        XCTAssertTrue(app.descendants(matching: .any)["assistant.draft"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["assistant.photos.optional"].exists)
        XCTAssertFalse(app.buttons["assistant.photos.choose"].exists)
        XCTAssertFalse(app.buttons["assistant.photos.take"].exists)
    }

    func testAssistantPhotoControlsVisibleWhenImagesSupported() throws {
        try resetFixture(assistantEnabled: true, assistantSupportsImages: true)
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.createWithAI",
        )
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(app.buttons["assistant.send"].waitForExistence(timeout: Timeout.normal))
        let caption = app.descendants(matching: .any)["assistant.photos.optional"]
        XCTAssertTrue(caption.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(caption.label, "Photos (optional)")
        let choose = app.buttons["assistant.photos.choose"]
        XCTAssertTrue(choose.waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(choose.isHittable && choose.isEnabled)
        XCTAssertEqual(choose.label, "Choose photos")
        XCTAssertFalse(app.buttons["assistant.photos.take"].exists,
                       "The simulator has no camera, so Take photo must not render.")
        XCTAssertFalse(app.buttons["assistant.photos.remove.0"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["assistant.photos.processing"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["assistant.photos.error"].exists)
        captureVisual("assistant-photos-input")
        let baseline = try mockCounts()
        sendAssistantPrompt("Draft a 100 g oat food with four macros for review.")
        XCTAssertTrue(app.buttons["assistant.draft.accept"].waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"].isHittable)
        XCTAssertTrue(app.buttons["assistant.send"].isHittable)
        XCTAssertTrue(caption.exists && choose.exists && choose.isHittable)
        XCTAssertFalse(app.buttons["assistant.photos.remove.0"].exists)
        XCTAssertEqual(try mockCounts().draftRequests, baseline.draftRequests + 1)
    }

    func testLibraryAssistantDraftSurvivesLeavingOnIPad() throws {
        try resetFixture(assistantEnabled: true)
        XCTAssertTrue(try launchSignedIn())
        try XCTSkipUnless(app.frame.width >= 700, "The assistant pane requires regular width.")
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(0)
        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.createWithAI",
        )
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"]
            .waitForExistence(timeout: Timeout.normal),
            "The assistant composer did not open in the detail pane.\n\(app.debugDescription)")
        let add = app.buttons["library.add"]
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { add.exists && add.isHittable },
                      "The Library list is not beside the assistant pane.")
        sendAssistantPrompt("Draft a 100 g oat food with four macros for review.")
        let accept = app.buttons["assistant.draft.accept"]
        XCTAssertTrue(accept.waitForExistence(timeout: Timeout.normal),
                      "The assistant draft accept action did not appear.")
        let afterDraft = try mockCounts()

        // The pane draft survives tab and segment switches without redrafting.
        XCTAssertTrue(tapTab("Diary"), "The Diary tab is not reachable.")
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable after Diary.")
        selectLibrarySegment(1)
        selectLibrarySegment(0)
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { accept.isHittable },
                      "The assistant draft did not survive leaving and returning.")
        XCTAssertEqual(try mockCounts().draftRequests, afterDraft.draftRequests,
                       "Leaving and returning issued a new draft request.")

        try tapCreationMenuAction(
            trigger: CreationMenu.libraryTrigger,
            header: CreationMenu.libraryHeader,
            actions: CreationMenu.libraryActions,
            identifier: "library.add.custom",
        )
        // The alert button appears as nested elements; one match keeps isHittable defined.
        let replaceCancel = app.buttons["library.replace.cancel"].firstMatch
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            replaceCancel.exists && replaceCancel.isHittable
        }, "Choosing Add custom did not ask to replace the open draft.\n\(app.debugDescription)")
        replaceCancel.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { accept.isHittable },
                      "Cancelling the replace lost the assistant draft.")

        // One short draft leaves the action at the screen's bottom edge; lift it clear first.
        app.descendants(matching: .any)["assistant.draft"].firstMatch.swipeUp()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { accept.isHittable },
                      "The accept action is not reachable after scrolling.")
        accept.tap()
        let name = app.textFields["library.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long),
                      "Accepting the draft did not open the review editor.\n\(app.debugDescription)")
        try tapFoodEditorToolbarSave()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.mockCounts().foodCreates) == afterDraft.foodCreates + 1
        }, "Saving the accepted draft did not create exactly one food: \(String(describing: try? mockCounts())).")
        XCTAssertTrue(app.buttons["library.detail.edit"].waitForExistence(timeout: Timeout.long),
                      "Saving the accepted draft did not open its detail.\n\(app.debugDescription)")
    }

    /// Rotation requests are occasionally dropped while a field is focused, so
    /// the request is repeated until the window reaches the wanted width.
    private func rotateIPad(to orientation: UIDeviceOrientation, widthMatches: @escaping (CGFloat) -> Bool) -> Bool {
        CalCoE2E.waitUntil(timeout: Timeout.long) {
            if widthMatches(self.app.frame.width) {
                return true
            }
            XCUIDevice.shared.orientation = orientation
            return false
        }
    }

    private func rotateToTwoPaneLandscape() throws {
        try XCTSkipUnless(app.frame.width >= 700, "Two panes require an iPad.")
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { self.app.frame.width >= 1060 },
                      "The iPad did not rotate to landscape. frame=\(app.frame)")
    }

    func testDiaryLandscapeShowsContextBesideDayOnIPad() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        try rotateToTwoPaneLandscape()

        // Idle landscape: the day fills the screen; Nutrition is
        // opened on request, not shown all the time. Idle, the day uses the full width.
        let calendar = app.descendants(matching: .any)[Identifier.calendar].firstMatch
        let nutritionDetails = app.descendants(matching: .any)["nutrition.details"].firstMatch
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            calendar.exists && calendar.isHittable && calendar.frame.midX > 450
        }, "Landscape idle did not give the day the full width.\n\(app.debugDescription)")
        XCTAssertFalse(nutritionDetails.exists, "Nutrition must not be open until it is asked for.")
        XCTAssertTrue(tap(Identifier.nutrition), "diary.nutrition is not reachable in the two-pane layout.")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            nutritionDetails.exists && nutritionDetails.isHittable && calendar.isHittable
        }, "Nutrition did not open beside the day.\n\(app.debugDescription)")

        // Add food opens Search in the right pane while the day stays put.
        guard let addFood = scrollToElement(
            Identifier.addFoodBreakfast,
            marker: Identifier.calories,
            direction: .upward,
        ) else {
            XCTFail("The Breakfast Add food control is not reachable in landscape.")
            return
        }
        addFood.tap()
        let searchContext = app.descendants(matching: .any)["search.loggingContext"].firstMatch
        XCTAssertTrue(
            searchContext.waitForExistence(timeout: Timeout.long),
            "Add food did not open Search in the right pane.",
        )
        if !calendar.isHittable {
            // Scrolling only the left pane back to its top cannot disturb
            // the Search pane beside it.
            XCTAssertTrue(
                revealDiaryTopControl(Identifier.calendar),
                "The day header is not reachable beside Search.",
            )
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            calendar.exists && calendar.isHittable
        }, "The day did not stay on screen while Search was open beside it.")

        // Changing day closes Add food and shows that day's Nutrition.
        let preNavigationState = try fixtureState()
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            try waitForSummaryAndCommit(
                logged: 800, remaining: 1200, goal: 2000,
                baselineCommits: XCTUnwrap(preNavigationState.logsGetCommits),
            ),
            "The historical day did not settle at 800 / 1200 / 2000.",
        )
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.descendants(matching: .any)["search.loggingContext"].firstMatch.exists
                && self.app.descendants(matching: .any)[Identifier.calendar].firstMatch.frame.midX > 450
        }, "Changing day did not close Add food and return the day to full width.")

        // A seeded historical row opens the editor in the right pane. A
        // pane has nothing behind it, so Cancel is its only exit.
        let rowID = "diary.log.hist-log-001"
        guard scrollToElement(
            rowID, marker: Identifier.calories, direction: .upward,
        ) != nil else {
            XCTFail("The historical row hist-log-001 is not reachable in landscape.")
            return
        }
        app.descendants(matching: .any)[rowID].firstMatch.tap()

        let amount = app.descendants(matching: .textField)["diary.editor.amount"].firstMatch
        XCTAssertTrue(
            amount.waitForExistence(timeout: Timeout.long),
            "The log editor did not open in the right pane.",
        )
        if !calendar.isHittable {
            XCTAssertTrue(
                revealDiaryTopControl(Identifier.calendar),
                "The day header is not reachable beside the editor.",
            )
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            calendar.exists && calendar.isHittable && amount.exists && amount.isHittable
        }, "The editor amount is not beside the day calendar.")
        let cancel = app.buttons["diary.editor.cancel"].firstMatch
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            cancel.exists && cancel.isHittable
        }, "The pane editor must offer its Cancel action.")
        XCTAssertFalse(
            app.buttons["diary.editor.back"].firstMatch.exists,
            "The pane editor must not also offer a Back button.",
        )
        XCTAssertFalse(
            app.navigationBars.buttons["BackButton"].firstMatch.exists,
            "The pane editor must not offer the system Back button.",
        )

        // Keyboard-edit the amount (no long-press edit menu) and save.
        let preSaveState = try fixtureState()
        let putBaseline = try XCTUnwrap(preSaveState.logPutAttempts)
        XCTAssertEqual(preSaveState.logCount, 8, "Unexpected fixture log baseline.")
        let initialAmount = amount.value as? String ?? ""
        XCTAssertEqual(
            initialAmount, "100",
            "The seeded row amount was not 100 before editing.",
        )
        amount.tap()
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: Timeout.normal),
            "The amount field did not focus in the pane editor.",
        )
        // Place the cursor at the end, then clear by backspace and retype.
        amount.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        for _ in 0 ..< initialAmount.count {
            amount.typeText(XCUIKeyboardKey.delete.rawValue)
        }
        amount.typeText("200")
        XCTAssertEqual(
            amount.value as? String, "200",
            "Keyboard-only amount edit failed. field=\(amount.frame) "
                + "value=\(String(describing: amount.value)) initial=\(initialAmount)",
        )
        try tapFanoutButton("diary.editor.save")
        XCTAssertTrue(
            waitForSummary(logged: 900, remaining: 1100, goal: 2000),
            "The saved row did not reconcile to 900 / 1100 / 2000.",
        )
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.descendants(matching: .textField)["diary.editor.amount"].firstMatch.exists
                && self.app.descendants(matching: .any)[Identifier.calendar].firstMatch.frame.midX > 450
        }, "Saving did not return the day to full width.")
        XCTAssertTrue(
            waitForFixtureState(timeout: Timeout.long) {
                $0.logPutAttempts == putBaseline + 1
            },
            "Saving the edited row did not issue exactly one log PUT.",
        )
        let afterSaveState = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterSaveState.logPutAttempts), putBaseline + 1)
        guard let savedRow = afterSaveState.logs.first(where: { $0.id == "hist-log-001" }) else {
            XCTFail("The edited row lost its original server ID.")
            return
        }
        XCTAssertEqual(savedRow.amount, "200", "The PUT did not persist the new amount.")

        // Reopen the editor, then rotate: portrait keeps it open as a
        // full-width page with a Back button, landscape puts it back
        // beside the day with Cancel instead.
        guard scrollToElement(
            rowID, marker: Identifier.calories, direction: .upward,
        ) != nil else {
            XCTFail("The edited row hist-log-001 is not reachable in landscape.")
            return
        }
        app.descendants(matching: .any)[rowID].firstMatch.tap()
        XCTAssertTrue(
            amount.waitForExistence(timeout: Timeout.long),
            "Reopening the edited row did not open the editor.",
        )
        XCTAssertEqual(
            amount.value as? String, "200",
            "The reopened editor lost the saved amount.",
        )

        XCTAssertTrue(rotateIPad(to: .portrait) { $0 < 1060 },
                      "The iPad did not rotate to portrait. frame=\(app.frame)")
        let systemBack = app.navigationBars.buttons["BackButton"].firstMatch
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            amount.exists && amount.isHittable && systemBack.exists && systemBack.isHittable
        }, "In portrait the open editor must stay open with a Back button.")
        XCTAssertFalse(
            app.buttons["diary.editor.cancel"].firstMatch.exists,
            "The portrait page editor must not offer the pane Cancel.",
        )
        XCTAssertFalse(
            calendar.isHittable,
            "In portrait the editor covers the day instead of sitting beside it.",
        )

        XCTAssertTrue(rotateIPad(to: .landscapeRight) { $0 >= 1060 },
                      "The iPad did not rotate back to landscape. frame=\(app.frame)")
        if !calendar.isHittable {
            XCTAssertTrue(
                revealDiaryTopControl(Identifier.calendar),
                "The day header is not reachable after rotating back.",
            )
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            calendar.exists && calendar.isHittable
                && amount.exists && amount.isHittable
                && cancel.exists && cancel.isHittable
        }, "Rotating back did not put the editor beside the day again.")
        XCTAssertFalse(
            app.buttons["diary.editor.back"].firstMatch.exists,
            "The pane editor must not offer a Back button after rotating back.",
        )
        XCTAssertFalse(
            systemBack.exists,
            "The pane editor must not offer the system Back button after rotating back.",
        )
    }

    // MARK: - Fix-round diagnostics

    /// Keyboard-only amount edit (no long-press edit menu): settles whether
    /// the landscape diary-editor failure is harness menu presentation or
    /// an app defect. Runs in any orientation; intended for landscape.
    func testDiaryEditorKeyboardAmountEditSavesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let seed = try fixtureState()
        XCTAssertEqual(seed.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(seed.logPostAttempts, 0, "The fixture already saw a log write.")

        let created = try logRecentHistoricalBreakfastApple(baseline: seed)
        XCTAssertTrue(created.id.contains("new-log-"),
                      "The recent portion-sheet path did not create a fresh row.")
        guard scrollToElement(
            "diary.log.\(created.id)",
            marker: Identifier.calories,
            direction: .upward,
        ) != nil else {
            XCTFail("The fresh recent portion-sheet row is not visible on the diary.")
            return
        }
        app.descendants(matching: .any)["diary.log.\(created.id)"].tap()

        let amount = app.descendants(matching: .textField)["diary.editor.amount"]
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long),
                      "The legacy editor amount field did not open.")
        XCTAssertTrue(amount.label.localizedCaseInsensitiveContains("Amount"),
                      "The amount field lost its AX label.")
        let initial = amount.value as? String ?? ""
        XCTAssertFalse(initial.isEmpty,
                       "The amount field started empty; cannot keyboard-clear it.")
        amount.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: Timeout.normal),
                      "The amount field did not focus (frame=\(amount.frame)).")
        // Place the cursor at the end without the long-press edit menu, then
        // clear by backspace and type the new amount.
        amount.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        for _ in 0 ..< initial.count {
            amount.typeText(XCUIKeyboardKey.delete.rawValue)
        }
        amount.typeText("200")
        XCTAssertEqual(amount.value as? String, "200",
                       "Keyboard-only amount edit failed. field=\(amount.frame) "
                           + "value=\(String(describing: amount.value)) initial=\(initial)")

        try tapFanoutButton("diary.editor.save")
        XCTAssertTrue(waitForSummary(logged: 1000, remaining: 1000, goal: 2000),
                      "The saved row did not reconcile to 1000 / 1000 / 2000.")
        let after = try fixtureState()
        XCTAssertEqual(after.logPostAttempts, seed.logPostAttempts + 1,
                       "Editing must not add a POST.")
        XCTAssertEqual(after.logCount, seed.logCount + 1, "Editing must not add a row.")
        guard let savedRow = after.logs.first(where: { $0.id == created.id }) else {
            XCTFail("The edited row lost its original server ID.")
            return
        }
        XCTAssertEqual(savedRow.amount, "200", "The PUT did not persist the new amount.")
        XCTAssertEqual(savedRow.date, created.date, "The PUT changed the captured date.")
    }

    func testDiaryEditorSixDecimalAmountDisplaysTwoDpUntilFocusedAndPreservesOnNotesSave() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let seed = try fixtureState()
        XCTAssertEqual(seed.logCount, 8, "Unexpected fixture log baseline.")

        let created = try logRecentHistoricalBreakfastApple(baseline: seed)
        XCTAssertTrue(created.id.contains("new-log-"),
                      "The recent portion-sheet path did not create a fresh row.")

        guard scrollToElement(
            "diary.log.\(created.id)",
            marker: Identifier.calories,
            direction: .upward,
        ) != nil else {
            XCTFail("The fresh recent portion-sheet row is not visible on the diary.")
            return
        }
        app.descendants(matching: .any)["diary.log.\(created.id)"].tap()

        let amount = app.descendants(matching: .textField)["diary.editor.amount"]
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long),
                      "The legacy editor amount field did not open.")
        XCTAssertTrue(replaceAmount(with: "33.333333"),
                      "Could not set the editor amount to a six-decimal value.")
        XCTAssertEqual(amount.value as? String, "33.333333",
                       "Focused editing must show the raw six-decimal amount.")

        let keyboardDone = app.buttons["diary.editor.keyboardDone"]
        XCTAssertTrue(keyboardDone.waitForExistence(timeout: Timeout.normal),
                      "The log editor keyboard Done control is missing.")
        keyboardDone.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            amount.value as? String == "33.33"
        }, "Unfocused amount must display two decimals, got \(String(describing: amount.value)).")

        amount.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: Timeout.normal),
                      "Refocusing the amount field did not present the keyboard.")
        // SwiftUI does not re-pull binding values into a field that is
        // already editing, so refocus alone may keep showing the formatted
        // text; the raw state must still survive blur + save untouched
        // (asserted via the PUT below).

        XCTAssertTrue(keyboardDone.waitForExistence(timeout: Timeout.normal))
        keyboardDone.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            amount.value as? String == "33.33"
        }, "Blurring without editing must return to two-decimal display.")

        let notes = try revealFanoutControl("diary.editor.notes", marker: "diary.editor.amount")
        notes.tap()
        notes.typeText("Precision check")
        try tapFanoutButton("diary.editor.save")
        XCTAssertTrue(waitForFixtureState {
            $0.logPutAttempts == 1
                && $0.logs.first(where: { $0.id == created.id })?.amount == "33.333333"
        }, "The notes-only save must persist the raw six-decimal amount.")

        let row = app.descendants(matching: .any)["diary.log.\(created.id)"]
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            row.exists && row.label.contains("33.33 g") && !row.label.contains("33.333333")
        }, "The saved diary row must display the quantity at two decimals: \(row.label)")

        guard scrollToElement(
            "diary.log.\(created.id)",
            marker: Identifier.calories,
            direction: .upward,
        ) != nil else {
            XCTFail("The saved row is not visible after save.")
            return
        }
        row.tap()
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long),
                      "Reopening the saved row did not open the editor.")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            amount.value as? String == "33.33"
        }, "A reopened six-decimal amount must load unfocused at two decimals.")
        amount.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: Timeout.normal),
                      "Refocusing the reopened amount field did not present the keyboard.")
        XCTAssertTrue(keyboardDone.waitForExistence(timeout: Timeout.normal))
        keyboardDone.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            amount.value as? String == "33.33"
        }, "Blur after reopen must return to two-decimal display.")

        let reopenedNotes = try revealFanoutControl(
            "diary.editor.notes", marker: "diary.editor.amount",
        )
        reopenedNotes.tap()
        reopenedNotes.typeText(" 2")
        try tapFanoutButton("diary.editor.save")
        XCTAssertTrue(waitForFixtureState {
            $0.logPutAttempts == 2
                && $0.logs.first(where: { $0.id == created.id })?.amount == "33.333333"
        }, "Saving the reopened row must still persist the raw amount.")

        // A genuine focused edit that lands exactly on the 2dp form must
        // store: retype 33.333 while focused, then backspace once to
        // 33.33 and save — the PUT must carry 33.33, not the old 33.333.
        guard scrollToElement(
            "diary.log.\(created.id)",
            marker: Identifier.calories,
            direction: .upward,
        ) != nil else {
            XCTFail("The saved row is not visible for the backspace phase.")
            return
        }
        app.descendants(matching: .any)["diary.log.\(created.id)"].tap()
        XCTAssertTrue(amount.waitForExistence(timeout: Timeout.long),
                      "Reopening for the backspace phase did not open the editor.")
        XCTAssertTrue(replaceAmount(with: "33.333"),
                      "Could not retype the amount as 33.333.")
        XCTAssertEqual(amount.value as? String, "33.333",
                       "Focused retyping must show 33.333 before backspace.")
        amount.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(amount.value as? String, "33.33",
                       "Backspace must leave 33.33 while focused.")
        XCTAssertTrue(keyboardDone.waitForExistence(timeout: Timeout.normal))
        keyboardDone.tap()
        let thirdNotes = try revealFanoutControl(
            "diary.editor.notes", marker: "diary.editor.amount",
        )
        thirdNotes.tap()
        thirdNotes.typeText(" 3")
        try tapFanoutButton("diary.editor.save")
        XCTAssertTrue(waitForFixtureState {
            $0.logPutAttempts == 3
                && $0.logs.first(where: { $0.id == created.id })?.amount == "33.33"
        }, "Backspacing to the 2dp form while focused must persist 33.33.")
    }

    func testMealsSheetDirtyDiscardLeavesCloseEnabled() throws {
        _ = try prepareHistoricalFanout()
        try openHistoricalFanoutSearch()
        let field = try focusSearchField()
        field.typeText("Native QA Meal")
        try submitNativeSearch()
        let mealRow = app.buttons["search.result.meal.qa-meal-1"]
        XCTAssertTrue(mealRow.waitForExistence(timeout: Timeout.long),
                      "The Native QA Meal result is missing.\n\(app.debugDescription)")
        mealRow.tap()
        try tapFanoutButton("meals.detail.edit")

        let name = app.textFields["meals.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long),
                      "The meal editor did not open.\n\(app.debugDescription)")
        XCTAssertTrue(replaceFieldText(name, with: "Dirty QA Meal"),
                      "Could not dirty the meal name.\n\(app.debugDescription)")

        try tapFanoutButton("meals.editor.back")
        let alert = app.alerts["Discard changes?"]
        XCTAssertTrue(alert.waitForExistence(timeout: Timeout.normal),
                      "The dirty meal editor did not present its discard guard.")
        alert.buttons["Discard"].tap()

        // Return to the sheet root, where Close lives. The popped editor's
        // late dirty recompute must not relock dismissal there.
        try tapSemanticBack(labels: ["My Meals", "Back"])
        let close = app.buttons["meals.close"]
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            close.exists && close.isHittable && close.isEnabled
        }, "Meals sheet Close stayed disabled after discard.\n\(app.debugDescription)")
        close.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { !close.exists },
                      "Meals sheet Close did not dismiss the sheet.")
    }

    func testSettingsRootDrillDownsAndSignOutConfirmation() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try fixtureState()
        let counts = try mockCounts()
        let library = try fanoutLibraryCounters()

        XCTAssertTrue(tapTab("Settings"))
        let root = app.descendants(matching: .any)[Identifier.settingsRoot]
        XCTAssertTrue(root.waitForExistence(timeout: Timeout.normal))
        for identifier in ["settings.row.goals", "settings.row.slots", "settings.apiKeys.entry"] {
            XCTAssertTrue(app.buttons[identifier].exists, "Missing Settings row \(identifier).")
        }
        let server = app.descendants(matching: .any)["settings.server.connected"]
        XCTAssertTrue(server.exists)
        let serverLabels = ([server] + server.descendants(matching: .any).allElementsBoundByIndex)
            .map(\.label).joined(separator: " ")
        XCTAssertTrue(serverLabels.contains("Connected to"))
        XCTAssertTrue(serverLabels.contains(Fixture.baseURL), "Settings must display the injected fixture server.")
        XCTAssertFalse(app.buttons[Identifier.settingsSave].exists)
        XCTAssertFalse(app.buttons[Identifier.settingsSlotsSave].exists)
        XCTAssertFalse(app.navigationBars.buttons.matching(
            NSPredicate(format: "label IN %@", ["Back", "Close", "Cancel"]),
        ).firstMatch.exists)

        try tapFanoutButton("settings.row.goals")
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsGoals]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(app.textFields[Identifier.settingsCalories].waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(app.navigationBars["Daily goals"].exists)
        let goalSaves = app.navigationBars.buttons.matching(identifier: Identifier.settingsSave)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(goalSaves.count, 1)
        XCTAssertFalse(try XCTUnwrap(goalSaves.first).isEnabled, "Clean goals cannot be saved.")
        for identifier in [Identifier.settingsBreakfast, Identifier.settingsLunch, Identifier.settingsDinner,
                           Identifier.settingsSnack, Identifier.settingsLateNightSnack]
        {
            XCTAssertFalse(app.switches[identifier].exists)
        }
        try backToSettingsRoot()

        try tapFanoutButton("settings.row.slots")
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsSlots]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.settingsRow(Identifier.settingsBreakfast) != nil
        })
        XCTAssertTrue(app.navigationBars["Meal slots"].exists)
        let slotSaves = app.navigationBars.buttons.matching(identifier: Identifier.settingsSlotsSave)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(slotSaves.count, 1)
        XCTAssertFalse(try XCTUnwrap(slotSaves.first).isEnabled, "Clean slots cannot be saved.")
        for identifier in [Identifier.settingsCalories, Identifier.settingsProtein,
                           Identifier.settingsCarbs, Identifier.settingsFat]
        {
            XCTAssertFalse(app.textFields[identifier].exists)
        }
        try backToSettingsRoot()

        // Cancel must keep the draft; explicit discard must return without a write.
        try tapFanoutButton("settings.row.goals")
        XCTAssertTrue(app.textFields[Identifier.settingsCalories].waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(replaceGoalField(Identifier.settingsCalories, with: "2230"))
        try tapFanoutButton("settings.keyboard.done")
        try tapFanoutButton("settings.goals.back")
        let discardAlert = app.alerts.firstMatch
        XCTAssertTrue(discardAlert.waitForExistence(timeout: Timeout.normal))
        discardAlert.buttons["Cancel"].tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) { !discardAlert.exists })
        XCTAssertEqual(goalFieldValue(Identifier.settingsCalories), "2230")
        try tapFanoutButton("settings.goals.back")
        XCTAssertTrue(discardAlert.waitForExistence(timeout: Timeout.normal))
        discardAlert.buttons["Discard changes"].tap()
        XCTAssertTrue(root.waitForExistence(timeout: Timeout.normal))
        XCTAssertEqual(try fixtureState().canonical, baseline.canonical)

        let beforeSignOut = try mockCounts()
        try tapFanoutButton("auth.signOut")
        let confirm = app.buttons["settings.signOut.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal))
        // An anchored dialog may render as a popover without a Cancel button
        // (dismissed by tapping outside); a sheet-style dialog shows Cancel.
        let cancel = app.buttons.matching(NSPredicate(format: "label == %@", "Cancel"))
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertLessThanOrEqual(cancel.count, 1)
        if let cancel = cancel.first {
            cancel.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) { !confirm.exists })
        XCTAssertTrue(root.exists)
        XCTAssertTrue(tapTab("Diary"))
        XCTAssertTrue(CalCoE2E.waitForLoadedDiary(in: app, timeout: Timeout.normal))
        XCTAssertEqual(try fixtureState().canonical, baseline.canonical)
        XCTAssertEqual(try fanoutLibraryCounters(), library)
        XCTAssertEqual(try mockCounts().logAttempts, beforeSignOut.logAttempts)

        XCTAssertTrue(tapTab("Settings"))
        XCTAssertTrue(root.waitForExistence(timeout: Timeout.normal))
        try tapFanoutButton("auth.signOut")
        XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal))
        try tapFanoutButton("settings.signOut.confirm")
        XCTAssertTrue(CalCoE2E.waitForLogin(in: app, timeout: Timeout.long))
        XCTAssertFalse(root.exists)
        XCTAssertFalse(app.descendants(matching: .any)[Identifier.calories].exists)
        let after = try mockCounts()
        XCTAssertEqual(after.foodCreates, counts.foodCreates)
        XCTAssertEqual(after.logAttempts, counts.logAttempts)
        XCTAssertEqual(after.logPutAttempts, counts.logPutAttempts)
        XCTAssertEqual(after.logDeleteAttempts, counts.logDeleteAttempts)
        XCTAssertEqual(after.logCount, counts.logCount)
        XCTAssertEqual(after.apiKeys, counts.apiKeys)
        XCTAssertEqual(try fanoutLibraryCounters(), library)
        // /__qa/state contains domain/diagnostics, not authentication session fields.
        let final = try fixtureState()
        XCTAssertEqual(final.canonical, baseline.canonical)
        XCTAssertEqual(try XCTUnwrap(final.logsGetAttempts), try XCTUnwrap(baseline.logsGetAttempts))
        XCTAssertEqual(try XCTUnwrap(final.logsGetCommits), try XCTUnwrap(baseline.logsGetCommits))
    }

    func testAPIKeySecretSceneAndDiscardGuards() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Settings"))
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsRoot]
            .waitForExistence(timeout: Timeout.normal))
        try tapFanoutButton("settings.apiKeys.entry")
        let keysList = app.collectionViews["settings.apiKeys"]
        XCTAssertTrue(keysList.waitForExistence(timeout: Timeout.normal),
                      "The API Keys list is not visible.")
        let seededKey = try revealFanoutControl("settings.apiKeys.row.qa-api-key-1",
                                                marker: "settings.apiKeys.revoke.qa-api-key-1")
        XCTAssertTrue(seededKey.exists && seededKey.isHittable,
                      "The seeded API key row is not visible.")
        let beforeKey = try mockCounts()
        app.buttons["settings.apiKeys.create"].tap()
        let name = app.textFields["settings.apiKeys.create.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.normal))
        name.tap()
        name.typeText("Critical QA key")
        var submit = app.buttons["settings.apiKeys.create.submit"]
        if !submit.isHittable {
            submit = app.buttons.matching(
                NSPredicate(format: "label CONTAINS[c] %@", "Create API key"),
            ).firstMatch
        }
        for _ in 0 ..< 5 where !submit.isHittable {
            let forms = app.collectionViews.containing(
                .textField, identifier: "settings.apiKeys.create.name",
            ).allElementsBoundByIndex.filter(\.exists)
            guard let createForm = forms.last else { break }
            createForm.swipeUp()
        }
        XCTAssertTrue(submit.exists && submit.isHittable, "Create API key is not reachable.")
        submit.tap()
        XCTAssertTrue(app.descendants(matching: .any)["settings.apiKeys.secret"]
            .waitForExistence(timeout: Timeout.long),
            "The one-time secret reveal did not appear.")
        XCTAssertTrue(app.descendants(matching: .any)["settings.apiKeys.secret.warning"].exists)
        app.buttons["settings.apiKeys.secret.copy"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["settings.apiKeys.secret.copied"]
            .waitForExistence(timeout: Timeout.normal),
            "Copy did not confirm the secret copy.")
        app.buttons["settings.apiKeys.secret.done"].tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.mockCounts())?.apiKeys == beforeKey.apiKeys + 1
        }, "The API-key create did not settle at one new key.")
        let revoke = app.buttons["settings.apiKeys.revoke.qa-api-key-1"]
        XCTAssertTrue(revoke.waitForExistence(timeout: Timeout.normal))
        revoke.tap()
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: Timeout.normal) {
            XCTAssertTrue(alert.buttons["Revoke"].exists)
            alert.buttons["Revoke"].tap()
        } else {
            let confirm = app.sheets.firstMatch.buttons["Revoke"]
            XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal))
            confirm.tap()
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.buttons["settings.apiKeys.revoke.qa-api-key-1"].exists
        }, "The revoked key remained listed.")

        XCTAssertTrue(tapTab("Diary"))
        openGoalsFromDiary()
        _ = try revealFanoutControl(Identifier.settingsCalories,
                                    marker: Identifier.settingsGoals)
        XCTAssertTrue(app.textFields[Identifier.settingsCalories]
            .waitForExistence(timeout: Timeout.normal))
        replaceGoalField(Identifier.settingsCalories, with: "2299")
        try tapFanoutButton("settings.keyboard.done")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) { !self.app.keyboards.firstMatch.exists },
                      "The Settings keyboard did not dismiss.\n\(app.debugDescription)")
        XCTAssertEqual(app.textFields[Identifier.settingsCalories].value as? String, "2299",
                       "The dirty calories draft was not retained after closing the keyboard.")
        XCTAssertTrue(tapTab("Diary"))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) { !self.app.alerts.firstMatch.exists },
                      "Changing tabs unexpectedly presented an alert.")
        XCTAssertTrue(tapTab("Settings"))
        XCTAssertTrue(app.textFields[Identifier.settingsCalories]
            .waitForExistence(timeout: Timeout.normal), "The Settings draft did not remain visible.")
        XCTAssertEqual(app.textFields[Identifier.settingsCalories].value as? String, "2299",
                       "The Settings draft was not preserved when changing tabs.")
    }

    private struct FixtureCustomFoodCreate: Decodable {
        struct Serving: Decodable {
            let unit: String
            let gramsPerUnit: Double

            enum CodingKeys: String, CodingKey {
                case unit
                case gramsPerUnit = "grams_per_unit"
            }
        }

        struct Nutrient: Decodable {
            let code: String
            let amountPer100g: Double

            enum CodingKeys: String, CodingKey {
                case code
                case amountPer100g = "amount_per_100g"
            }
        }

        let name: String
        let brand: String?
        let categories: [String]
        let defaultQuantity: Double?
        let defaultUnit: String?
        let nutrients: [Nutrient]
        let servings: [Serving]

        enum CodingKeys: String, CodingKey {
            case name, brand, categories, nutrients, servings
            case defaultQuantity = "default_quantity"
            case defaultUnit = "default_unit"
        }
    }

    private struct MockCounts: Decodable {
        let draftRequests: Int
        let foodCreates: Int
        let customFoodCount: Int
        let logAttempts: Int
        let logCreateAttempts: Int
        let adHocLogAttempts: Int
        let logCount: Int
        let apiKeys: Int
        let logs: [FixtureLog]
        let assistantLastPurpose: String?
        let lastCustomFoodCreate: FixtureCustomFoodCreate?
        let logDeleteAttempts: Int?
        let logPutAttempts: Int?
        let failLogPutOnce: Bool?
        let logPutFailOnceArmed: Bool?
        let customFoodDeleteAttempts: Int?
        let mealDeleteAttempts: Int?

        enum CodingKeys: String, CodingKey {
            case logs
            case draftRequests = "assistant_draft_request_count"
            case foodCreates = "custom_food_create_count"
            case customFoodCount = "custom_food_count"
            case logAttempts = "log_post_attempts"
            case logCreateAttempts = "log_create_post_attempts"
            case adHocLogAttempts = "ad_hoc_log_post_attempts"
            case logCount = "log_count"
            case apiKeys = "api_key_count"
            case assistantLastPurpose = "assistant_last_purpose"
            case lastCustomFoodCreate = "last_custom_food_create"
            case logDeleteAttempts = "log_delete_attempts"
            case logPutAttempts = "log_put_attempts"
            case failLogPutOnce = "fail_log_put_once"
            case logPutFailOnceArmed = "log_put_fail_once_armed"
            case customFoodDeleteAttempts = "custom_food_delete_attempts"
            case mealDeleteAttempts = "meal_delete_attempts"
        }
    }

    private func mockCounts() throws -> MockCounts {
        let response = try mockRequest(method: "GET", path: "/__qa/state")
        XCTAssertEqual(response.status, 200)
        return try JSONDecoder().decode(MockCounts.self, from: response.data)
    }

    private func tapSemanticBack(labels: [String] = ["Back", "Diary"]) throws {
        let predicate = NSCompoundPredicate(orPredicateWithSubpredicates: labels.map {
            NSPredicate(format: "label ==[c] %@", $0)
        })
        let backs = app.navigationBars.buttons.matching(predicate)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(backs.count, 1,
                       "Expected one semantic Back affordance.\n\(app.debugDescription)")
        try XCTUnwrap(backs.count == 1 ? backs.first : nil).tap()
    }

    private func tapTab(_ label: String) -> Bool {
        let typedIdentifier: String? = switch label {
        case "Diary": Identifier.diaryTab
        case "Search": "app.tab.search"
        case "Library": "app.tab.library"
        case "Settings": "app.tab.settings"
        default: nil
        }
        if let identifier = typedIdentifier {
            guard CalCoE2E.waitUntil(timeout: Timeout.long, condition: {
                let tabs = self.canonicalTabElements(identifier)
                return tabs.count == 1 && tabs[0].isHittable && tabs[0].isEnabled
            }) else { return false }
            let tabs = canonicalTabElements(identifier)
            guard tabs.count == 1, let tab = tabs.first, tab.exists,
                  tab.isHittable, tab.isEnabled
            else {
                return false
            }
            tab.tap()
            return true
        }
        func actionableLeaf(_ query: XCUIElementQuery, identifier: String?) -> XCUIElement? {
            let candidates = query.allElementsBoundByIndex.filter {
                $0.exists && $0.isHittable && $0.isEnabled
            }
            let leaves = candidates.filter { element in
                guard let identifier else { return true }
                return element.descendants(matching: .button)
                    .matching(identifier: identifier).count == 0
            }
            return (leaves.isEmpty ? candidates : leaves).first
        }
        let labelPredicate = NSPredicate(format: "label == %@", label)
        if let button = actionableLeaf(app.buttons.matching(labelPredicate), identifier: nil) {
            button.tap()
            return true
        }
        guard let element = actionableLeaf(
            app.descendants(matching: .any).matching(labelPredicate), identifier: nil,
        ) else { return false }
        element.tap()
        return true
    }

    private func tabLabel(for identifier: String) -> String? {
        switch identifier {
        case "app.tab.diary": "Diary"
        case "app.tab.search": "Search"
        case "app.tab.library": "Library"
        case "app.tab.settings": "Settings"
        default: nil
        }
    }

    private func sendAssistantPrompt(_ text: String) {
        let composer = app.textFields["assistant.composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: Timeout.normal),
                      "The assistant composer is not reachable.")
        composer.tap()
        composer.typeText(text)
        app.buttons["assistant.send"].tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.app.descendants(matching: .any)["assistant.draft"].exists
        }, "The assistant draft did not settle.")
    }

    /// Regression for the keyboard-obscured edit-menu clear: verifies the
    /// numeric and alphabetic Meals fields without the unrelated Done reveal.
    func testFocusedMealsEditMenuClearBothKeyboardTypes() throws {
        try resetFixture()
        let baseline = try fixtureState()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(1)
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.long), "The Meals list did not load.")
        try tapFanoutButton("meals.list.row.qa-meal-1")
        try tapFanoutButton("meals.detail.edit")
        let name = app.textFields["meals.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long), "The edit editor did not open.")
        XCTAssertEqual(name.value as? String, "Native QA Meal", "Fixture meal name changed.")

        // Numeric keyboard first: the field class blocked in the create journey.
        let quantityQuery = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                        "meals.editor.component.", ".quantity"),
        )
        let quantities = quantityQuery.allElementsBoundByIndex.filter {
            $0.exists && $0.isHittable
        }
        XCTAssertEqual(quantities.count, 1, "Expected one numeric quantity field; "
            + "found \(quantities.count). \(app.debugDescription)")
        let quantity = try XCTUnwrap(quantities.first)
        XCTAssertEqual(quantity.value as? String, "100", "Fixture quantity is not 100.")
        XCTAssertTrue(clearFieldText(quantity), "Numeric quantity was not cleared by Select All.")
        XCTAssertEqual(quantity.value as? String ?? "", quantity.placeholderValue ?? "",
                       "Numeric quantity was not cleared before replacement.")
        quantity.typeText("100")
        XCTAssertEqual(quantity.value as? String, "100", "Numeric quantity was not retained.")
        XCTAssertTrue(replaceFieldText(quantity, with: "125"), "Numeric replacement failed.")
        XCTAssertEqual(quantity.value as? String, "125", "Numeric replacement was not retained.")

        // Alphabetic keyboard second.
        XCTAssertTrue(
            revealFieldAboveKeyboard(name, scrollAnchor: quantity),
            "Could not scroll back to the name field.",
        )
        XCTAssertTrue(name.isHittable, "The alphabetic name field is not reachable after quantity.")
        XCTAssertTrue(clearFieldText(name), "Alphabetic name was not cleared by Select All.")
        XCTAssertEqual(name.value as? String ?? "", name.placeholderValue ?? "",
                       "Alphabetic name was not cleared before replacement.")
        name.typeText("Probe QA Meal")
        XCTAssertEqual(name.value as? String, "Probe QA Meal", "Alphabetic name was not retained.")
        XCTAssertTrue(replaceFieldText(name, with: "Probe QA Renamed"), "Name replacement failed.")
        XCTAssertEqual(name.value as? String, "Probe QA Renamed", "Name replacement was not retained.")

        // No Save was performed: confirm the probe left the fixture untouched.
        XCTAssertEqual(try fixtureState().canonical, baseline.canonical,
                       "The focused clear probe persisted a write without Save.")
    }

    func testMealsEditorSixDecimalComponentDisplaysTwoDpUntilFocused() throws {
        try resetFixture()
        let baseline = try fixtureState()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        selectLibrarySegment(1)
        XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
            .waitForExistence(timeout: Timeout.long), "The Meals list did not load.")
        try tapFanoutButton("meals.list.row.qa-meal-1")
        try tapFanoutButton("meals.detail.edit")
        let name = app.textFields["meals.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long), "The edit editor did not open.")

        let quantityQuery = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                        "meals.editor.component.", ".quantity"),
        )
        let quantities = quantityQuery.allElementsBoundByIndex.filter {
            $0.exists && $0.isHittable
        }
        XCTAssertEqual(quantities.count, 1, "Expected one numeric quantity field; "
            + "found \(quantities.count). \(app.debugDescription)")
        let quantity = try XCTUnwrap(quantities.first)
        XCTAssertTrue(replaceFieldText(quantity, with: "33.333333"),
                      "Could not set a six-decimal component quantity.")
        XCTAssertEqual(quantity.value as? String, "33.333333",
                       "Focused component editing must show the raw amount.")

        XCTAssertTrue(
            revealFieldAboveKeyboard(name, scrollAnchor: quantity),
            "Could not scroll back to the name field.",
        )
        name.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            quantity.value as? String == "33.33"
        }, "Unfocused component quantity must display two decimals, "
            + "got \(String(describing: quantity.value)).")

        XCTAssertTrue(revealFieldAboveKeyboard(quantity), "Could not reveal the quantity field.")
        quantity.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: Timeout.normal),
                      "Refocusing the component quantity did not present the keyboard.")
        // As in the diary editor, SwiftUI may keep showing the formatted
        // text while editing after refocus (accepted platform semantics:
        // the field does not re-pull binding text mid-edit); the raw
        // state must still survive blur + save, asserted via the PUT below.

        XCTAssertTrue(
            revealFieldAboveKeyboard(name, scrollAnchor: quantity),
            "Could not scroll back to the name field again.",
        )
        name.tap()
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            quantity.value as? String == "33.33"
        }, "Blurring without editing must return to two-decimal display.")

        try dismissMealsKeyboard()
        try tapFanoutButton("meals.editor.save")
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.long), "Meal save did not return to the detail.")
        XCTAssertEqual(
            try XCTUnwrap(fixtureState().mealUpdateCount),
            (baseline.mealUpdateCount ?? 0) + 1,
            "Saving the edited meal must issue exactly one PUT.",
        )
        let savedMeal = try XCTUnwrap(savedFixtureMeals().first { $0.id == "qa-meal-1" })
        XCTAssertEqual(
            savedMeal.components.first?.quantity,
            .init(amount: "33.333333", unit: "g"),
            "The saved meal component must persist the raw six-decimal amount.",
        )
    }
}
