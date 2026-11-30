import Foundation
import XCTest
#if os(macOS)
    import AppKit
#endif

final class CalCoCriticalJourneysUITests: XCTestCase {
    private var app: XCUIApplication!
    private var ownedBatchHold = false
    private var ownedLogsGetHold = false

    private enum Fixture {
        static let baseURL = "http://127.0.0.1:3932"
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
        static let previousDay = "diary.previousDay"
        static let nextDay = "diary.nextDay"
        static let manageSlots = "diary.manageSlots"
        static let editGoals = "diary.editGoals"
        static let datePicker = "diary.datePicker"
        static let datePickerCancel = "diary.datePicker.cancel"
        static let datePickerDone = "diary.datePicker.done"
        static let latestBreakfast = "diary.latest.breakfast"
        static let addFoodBreakfast = "diary.addFood.breakfast"
        static let latestReview = "diary.latest.review"
        static let latestCancel = "diary.latest.cancel"
        static let latestSubmit = "diary.latest.submit"
        static let sheetLatestError = "diary.latest.error"

        static let historicalLogIDs = (1 ... 8).map { String(format: "diary.log.hist-log-%03d", $0) }
        static let historicalItemIDs = ["diary.latest.item.hist-log-001", "diary.latest.item.hist-log-002"]

        static let settingsSheet = "settings.sheet"
        static let settingsCalories = "settings.goals.calories"
        static let settingsProtein = "settings.goals.protein"
        static let settingsCarbs = "settings.goals.carbs"
        static let settingsFat = "settings.goals.fat"
        static let settingsSave = "settings.goals.save"
        static let settingsSaved = "settings.goals.saved"
        static let mutationNotice = "diary.mutationNotice"
        static let diaryTab = "app.tab.diary"

        static let settingsSlotsSave = "settings.slots.save"
        static let settingsSlotsSaved = "settings.slots.saved"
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

    /// Visual QA must never capture the password form, the Save Password prompt, or the API-key secret.
    private func captureVisual(_ name: String) {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else { return }
        #if os(macOS)
            let deadline = Date().addingTimeInterval(5)
            let bundle = "dev.calco.CalCo.Test"
            func frameKey(_ frame: CGRect) -> String {
                "\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width)),\(Int(frame.height))"
            }
            func captureReady() -> Bool {
                app.state == .runningForeground
                    && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle
                    && app.windows.firstMatch.exists
                    && app.windows.firstMatch.frame.width > 0
                    && app.windows.firstMatch.frame.height > 0
            }
            var captured: XCUIScreenshot?
            var iterations = 0
            var lastReadyDirect = false
            var lastReadyWait = false
            var lastStage = "start"
            var lastPreFrontmost = "none"
            var lastPreState = "unknown"
            var lastPostFrontmost = "none"
            var lastPostState = "unknown"
            var lastBefore = "none"
            while Date() < deadline {
                iterations += 1
                let remaining = max(0, deadline.timeIntervalSinceNow)
                app.activate()
                let direct = captureReady()
                let waited = direct ? true
                    : CalCoE2E.waitUntil(timeout: min(1, remaining), condition: captureReady)
                lastReadyDirect = direct
                lastReadyWait = waited
                let ready = direct || waited
                lastPreFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
                lastPreState = String(describing: app.state)
                let beforeWindow = app.windows.firstMatch
                lastBefore = "id=\(beforeWindow.identifier),frame=\(frameKey(beforeWindow.frame))"
                guard ready, lastPreFrontmost == bundle, app.state == .runningForeground else {
                    lastStage = "pre-not-ready"
                    continue
                }
                let image = app.screenshot()
                lastPostFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
                lastPostState = String(describing: app.state)
                if lastPostFrontmost == bundle, app.state == .runningForeground {
                    lastStage = "attached"
                    captured = image
                    break
                }
                lastStage = "post-frontness-failed"
            }
            guard let image = captured else {
                let windows = app.windows
                let first = windows.firstMatch
                XCTFail("CalCo was not frontmost for a trustworthy screenshot \(name); "
                    + "stage=\(lastStage), iterations=\(iterations), "
                    + "directReady=\(lastReadyDirect), waitReady=\(lastReadyWait), "
                    + "preFrontmost=\(lastPreFrontmost), preState=\(lastPreState), "
                    + "postFrontmost=\(lastPostFrontmost), postState=\(lastPostState), "
                    + "windowCount=\(windows.count), exists=\(first.exists), "
                    + "frame=\(frameKey(first.frame)), enabled=\(first.isEnabled), "
                    + "hittable=\(first.isHittable), before=[\(lastBefore)].")
                return
            }
            let attachment = XCTAttachment(screenshot: image)
        #else
            // Fail fast: an unready screenshot must never be attached. The
            // macOS frontmost/window proof is left untouched (Mac UI deferred).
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
        #endif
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
        captureVisual(name)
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
    }

    private final class ResponseBox: @unchecked Sendable {
        var status = -1
        var data = Data()
        var error: Error?
    }

    private struct CalorieSummary {
        let logged: Int
        let remaining: Int
        let goal: Int
    }

    private struct FixtureLog: Decodable {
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
        let logsGetAttempts: Int?
        let logsGetInFlight: Int?
        let logsGetHoldArmed: Bool?
        let logsGetCommits: Int?

        enum CodingKeys: String, CodingKey {
            case today, logs
            case typedGoalCalories = "goal_calories"
            case nutritionDetailsRequestedDates = "nutrition_details_requested_dates"
            case mealCount = "meal_count"
            case mealCreateCount = "meal_create_count"
            case mealUpdateCount = "meal_update_count"
            case mealDeleteCount = "meal_delete_count"
            case logsGetAttempts = "logs_get_attempts"
            case logsGetInFlight = "logs_get_in_flight"
            case logsGetHoldArmed = "logs_get_hold_armed"
            case logsGetCommits = "logs_get_commits"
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
        let logsGetAttempts: Int?
        let logsGetInFlight: Int?
        let logsGetHoldArmed: Bool?
        let logsGetCommits: Int?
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

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if os(iOS)
            if let requested = ProcessInfo.processInfo.environment["CALCO_VISUAL_ORIENTATION"] {
                switch requested {
                case "portrait":
                    XCUIDevice.shared.orientation = .portrait
                case "landscape":
                    XCUIDevice.shared.orientation = .landscapeLeft
                default:
                    throw HarnessError(description:
                        "Unsupported CALCO_VISUAL_ORIENTATION '\(requested)': "
                            + "expected exactly 'portrait' or 'landscape'.")
                }
            }
        #endif
        try requireMockFixture()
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

    func testNativeDiaryInitialRenderExactSummaryAndControls() throws {
        try resetFixture()
        XCTAssertTrue(
            try launchSignedIn(),
            "The QA-gated native diary did not load.",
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
            Identifier.manageSlots,
            Identifier.editGoals,
            Identifier.latestBreakfast,
            Identifier.addFoodBreakfast,
        ] {
            XCTAssertTrue(
                app.descendants(matching: .any)[identifier].exists,
                "Stable control \(identifier) is missing from the native diary.",
            )
        }
        captureVisual("diary-today-initial")

        #if os(iOS)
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
        #endif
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

        XCTAssertNotNil(
            scrollToElement(Identifier.editGoals, marker: Identifier.calories, direction: .upward),
            "Edit Goals was not revealed by bounded diary scrolling.",
        )
        XCTAssertTrue(tap(Identifier.editGoals), "Edit Goals is not reachable.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.settingsSheet]
                .waitForExistence(timeout: Timeout.normal),
            "settings.sheet is missing.",
        )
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
        XCTAssertTrue(save.isEnabled, "Save is disabled for a valid 2230 goal.")
        save.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.settingsSaved]
                .waitForExistence(timeout: Timeout.long),
            "The settings save barrier never settled.",
        )
        XCTAssertTrue(
            waitForFixtureState(timeout: Timeout.long) { $0.typedGoalCalories == 2230 },
            "The fixture did not persist goal_calories 2230.",
        )

        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
            },
            "settings.sheet was not dismissed.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2230, goal: 2230),
            "Today did not settle at 0 logged / 2230 remaining / 2230 goal.",
        )
        assertExactMacroTotals(protein: 0, carbs: 0, fat: 0)
        XCTAssertFalse(
            app.descendants(matching: .any)[Identifier.mutationNotice].exists,
            "A goal save must not show a mutation notice.",
        )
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
        XCTAssertTrue(revealDiaryTopControl(Identifier.previousDay),
                      "Previous Day was not revealed by bounded diary scrolling.")
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not keep its 2000 goal.",
        )
        captureVisual("diary-history-goal-2000")
        let afterPreviousState = try fixtureState()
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
        XCTAssertTrue(tap(Identifier.nextDay), "Next Day is not reachable.")
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2230, goal: 2230),
            "Returning to Today did not show the saved 2230 goal.",
        )
        captureVisual("diary-today-goal-2230")
        let afterNextState = try fixtureState()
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

        let macroMenu = app.descendants(matching: .any)[Identifier.macroMode]
        XCTAssertTrue(macroMenu.waitForExistence(timeout: Timeout.normal), "Macro menu is missing.")
        macroMenu.tap()
        XCTAssertTrue(selectMenuOption("Percent"), "The Percent option was not selectable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { self.assertMacroModePercent() },
            "Macro mode did not switch to Percent.",
        )

        let baselineState = try fixtureState()

        XCTAssertTrue(tap(Identifier.manageSlots), "Manage Slots is not reachable.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.settingsSheet]
                .waitForExistence(timeout: Timeout.normal),
            "settings.sheet is missing.",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                self.settingsRow(Identifier.settingsCalories) != nil
                    && self.settingsRow(Identifier.settingsBreakfast) != nil
            },
            "Settings did not load both the goal and meal-slot sections.",
        )

        setSlotToggle(Identifier.settingsBreakfast, on: false)
        setSlotToggle(Identifier.settingsLunch, on: false)
        setSlotToggle(Identifier.settingsDinner, on: true)
        setSlotToggle(Identifier.settingsSnack, on: true)
        setSlotToggle(Identifier.settingsLateNightSnack, on: true)
        captureVisual("settings-meal-slots")

        let save = app.buttons[Identifier.settingsSlotsSave]
        XCTAssertTrue(save.waitForExistence(timeout: Timeout.normal), "settings.slots.save is missing.")
        XCTAssertTrue(save.isEnabled, "Save is disabled for a valid preference draft.")
        save.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.settingsSlotsSaved]
                .waitForExistence(timeout: Timeout.long),
            "The preferences save barrier never settled.",
        )

        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
            },
            "settings.sheet was not dismissed.",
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
        XCTAssertFalse(
            app.descendants(matching: .any)[Identifier.mutationNotice].exists,
            "A preference save must not show a mutation notice.",
        )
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
            waitForSummary(logged: 0, remaining: 2000, goal: 2000),
            "Today did not settle at 0/2000/2000.",
        )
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
        XCTAssertFalse(
            app.descendants(matching: .any)[Identifier.mutationNotice].exists,
            "A date change must not show a mutation notice.",
        )
        XCTAssertTrue(
            assertDisabledEmptySectionsAbsentOnToday(),
            "A disabled empty breakfast/lunch section was rendered on Today.",
        )
        captureVisual("diary-today-slots-hidden")

        XCTAssertTrue(
            revealDiaryTopControl(Identifier.manageSlots), "Today's Manage Slots could not be revealed.",
        )
        XCTAssertTrue(tap(Identifier.manageSlots), "Manage Slots is not reachable on Today.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.settingsSheet]
                .waitForExistence(timeout: Timeout.normal),
            "settings.sheet did not reopen.",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                self.settingsRow(Identifier.settingsBreakfast) != nil
            },
            "The meal-slot section did not reload.",
        )
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsBreakfast), false, "Breakfast did not persist OFF.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsLunch), false, "Lunch did not persist OFF.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsDinner), true, "Dinner did not persist ON.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsSnack), true, "Snack did not persist ON.")
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsLateNightSnack), true, "Late-night did not persist ON.")

        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
            },
            "settings.sheet was not dismissed after the persistence check.",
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
        let node = app.descendants(matching: .any)[Identifier.calories]
        if node.exists, node.frame.width > 0, node.frame.height > 0 {
            return true
        }
        guard let container = scrollContainer(marker: Identifier.calories) else {
            return node.waitForExistence(timeout: Timeout.normal)
        }
        for _ in 0 ..< 8 {
            container.swipeDown()
            if node.exists, node.frame.width > 0, node.frame.height > 0 {
                return true
            }
        }
        return node.waitForExistence(timeout: Timeout.normal)
    }

    func testNativeDiaryAddFoodQuickAddReturnsToHistoricalDayWithOneWriteAndRead() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")

        let preNavigationState = try fixtureState()
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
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

        // Capture the pre-write counter HERE, while the Diary summary is still
        // on screen. It is absent once Add Food scrolls/navigates to Search, so
        // a later `fetchCount() ?? -1` would fabricate a baseline of -1.
        let preWriteState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(preWriteState.logsGetCommits), try XCTUnwrap(navigationState.logsGetCommits),
            "An unexpected logs GET settled before Add Food.",
        )

        let historicalDate = historicalDayDate(fromFixtureToday: baseline.today)
        let historicalDay = Self.isoDay(historicalDate)

        guard let addFood = scrollToElement(
            Identifier.addFoodBreakfast,
            marker: Identifier.calories,
            direction: .upward,
        ) else {
            XCTFail("The historical Breakfast Add Food control is not reachable.")
            return
        }
        addFood.tap()

        let context = app.descendants(matching: .any)["search.loggingContext"]
        XCTAssertTrue(
            context.waitForExistence(timeout: Timeout.long),
            "Add Food did not open the shared Search screen.",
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
        captureVisual("search-logging-context")

        let chip = app.buttons["search.quickAdd.product:qa-apple.100.g"]
        XCTAssertTrue(
            chip.waitForExistence(timeout: Timeout.long),
            "The existing Search recents quick-add chip did not appear.",
        )
        chip.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["search.quickAdd.added"]
                .waitForExistence(timeout: Timeout.long),
            "Quick add did not report success.",
        )

        let back = app.navigationBars.buttons.matching(
            NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", "Back", "Diary"),
        ).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: Timeout.normal), "No Back affordance reached Diary.")
        back.tap()

        let after = try fixtureState()
        XCTAssertEqual(
            after.logPostAttempts, baseline.logPostAttempts + 1,
            "One quick-add chip must be exactly one POST.",
        )
        XCTAssertEqual(after.logCount, baseline.logCount + 1, "Quick add must create exactly one row.")
        guard let created = after.logs.last else {
            XCTFail("The quick-added row was not written to the fixture.")
            return
        }
        XCTAssertEqual(created.date, historicalDay, "The write lost the captured historical date.")
        XCTAssertEqual(created.mealSlot, "breakfast", "The write lost the captured meal slot.")
        XCTAssertTrue(
            app.descendants(matching: .any)["diary.log.\(created.id)"]
                .waitForExistence(timeout: Timeout.long),
            "The new row is not visible on the returned historical diary.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 900, remaining: 1100, goal: 2000),
            "The historical summary did not include the newly logged 100 kcal.",
        )
        captureDiarySummaryVisual("diary-history-after-quickadd")
        let postWriteState = try fixtureState()
        XCTAssertEqual(
            try XCTUnwrap(postWriteState.logsGetAttempts), try XCTUnwrap(preWriteState.logsGetAttempts) + 1,
            "Add Food must trigger exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postWriteState.logsGetCommits), try XCTUnwrap(preWriteState.logsGetCommits) + 1,
            "Add Food must complete exactly one logs GET.",
        )
        XCTAssertEqual(
            try XCTUnwrap(postWriteState.logsGetInFlight), 0,
            "A logs GET is still parked after Add Food.",
        )
    }

    func testNativeDiaryEditorSaveFreshQuickAddedRowAppliesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let seed = try fixtureState()
        XCTAssertEqual(seed.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(seed.logPostAttempts, 0, "The fixture already saw a log write.")

        let created = try quickAddHistoricalBreakfastApple(baseline: seed)
        XCTAssertTrue(
            created.id.contains("new-log-"),
            "The accepted quick-add path did not create a fresh row.",
        )

        let preSaveState = try fixtureState()

        let row = app.descendants(matching: .any)["diary.log.\(created.id)"]
        guard scrollToElement(
            "diary.log.\(created.id)",
            marker: Identifier.calories,
            direction: .upward,
        ) != nil else {
            XCTFail("The fresh quick-added row is not visible on the diary.")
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
        XCTAssertTrue(replaceAmount(with: "200"), "Could not set the editor amount to 200.")
        captureVisual("diary-editor-amount-200")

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
            "The summary/notice band did not return into view after Save.",
        )
        assertNotice(message: "Food saved", title: "Native QA Apple")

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
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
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

        guard let editorList = editorCollectionView() else {
            XCTFail("The editor CollectionView is not uniquely reachable; cannot reveal Delete.")
            return
        }
        guard let delete = revealEditorDeleteButton(in: editorList) else {
            XCTFail("The typed editor Delete button did not become present and hittable.")
            return
        }
        XCTAssertEqual(
            delete.label, "Delete Food",
            "The editor Delete button label is not the exact English Delete Food string.",
        )
        delete.tap()

        guard let confirm = uniqueDeleteConfirmationButton() else {
            XCTFail("The unique destructive Delete confirmation leaf was not found in the sheet.")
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
            "The summary/notice band did not return into view after Delete.",
        )
        assertNotice(message: "Food deleted", title: "Historical Oats")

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

    private func quickAddHistoricalBreakfastApple(baseline: FixtureState) throws -> FixtureLog {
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
            throw HarnessError(description: "The historical Breakfast Add Food control is missing.")
        }
        addFood.tap()
        let context = app.descendants(matching: .any)["search.loggingContext"]
        guard context.waitForExistence(timeout: Timeout.long) else {
            throw HarnessError(description: "Add Food did not open the shared Search screen.")
        }
        let chip = app.buttons["search.quickAdd.product:qa-apple.100.g"]
        guard chip.waitForExistence(timeout: Timeout.long) else {
            throw HarnessError(description: "The quick-add chip did not appear.")
        }
        chip.tap()
        guard app.descendants(matching: .any)["search.quickAdd.added"]
            .waitForExistence(timeout: Timeout.long)
        else {
            throw HarnessError(description: "Quick add did not report success.")
        }

        let back = app.navigationBars.buttons.matching(
            NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", "Back", "Diary"),
        ).firstMatch
        guard back.waitForExistence(timeout: Timeout.normal) else {
            throw HarnessError(description: "No Back affordance reached Diary.")
        }
        back.tap()

        XCTAssertTrue(
            waitForSummary(logged: 900, remaining: 1100, goal: 2000),
            "The quick-added row did not reconcile to 900 / 1100 / 2000.",
        )
        let after = try fixtureState()
        XCTAssertEqual(after.logPostAttempts, baseline.logPostAttempts + 1)
        XCTAssertEqual(after.logCount, baseline.logCount + 1)
        guard let created = after.logs.last else {
            throw HarnessError(description: "The quick-added row was not written.")
        }
        return created
    }

    private func focusTextField(_ field: XCUIElement) {
        #if os(iOS)
            field.tap()
        #else
            field.click()
        #endif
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
    /// text-input Delete and an exact empty/placeholder check. The macOS
    /// branch and the credential path are untouched.
    private func clearFieldText(_ field: XCUIElement) -> Bool {
        guard field.elementType != .secureTextField else {
            XCTFail("Fixture text helpers must not operate on secure fields.")
            return false
        }
        focusTextField(field)
        #if os(iOS)
            let existing = field.value as? String ?? ""
            // XCTest can report the placeholder as the value of an empty field.
            // No edit menu is needed, or expected, for an already empty field.
            if existing.isEmpty || existing == field.placeholderValue {
                return true
            }
            guard revealFieldAboveKeyboard(field) else { return false }
            field.press(forDuration: 0.6)
            let predicate = NSPredicate(format: "label ==[c] %@", "Select All")
            let matches = app.menuItems.matching(predicate).allElementsBoundByIndex
                + app.buttons.matching(predicate).allElementsBoundByIndex
            var seenFrames: Set<String> = []
            let items = matches.filter { element in
                guard element.exists, element.isHittable else { return false }
                let frame = element.frame
                guard frame.width > 0, frame.height > 0 else { return false }
                let key = "\(Int(frame.origin.x)),\(Int(frame.origin.y)),"
                    + "\(Int(frame.width)),\(Int(frame.height))"
                return seenFrames.insert(key).inserted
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
        #else
            field.typeKey("a", modifierFlags: .command)
            field.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        #endif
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
        #if os(iOS)
            guard clearFieldText(field) else { return false }
        #else
            guard field.elementType != .secureTextField else {
                XCTFail("Fixture text helpers must not operate on secure fields.")
                return false
            }
            focusTextField(field)
            field.typeKey("a", modifierFlags: .command)
        #endif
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
            let sheets = app.sheets
            guard sheets.count == 1, sheets.element.exists else { return nil }
            let candidates = sheets.element.descendants(matching: .button)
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

    private func assertNotice(message: String, title: String) {
        let noticeID = "diary.mutationNotice"
        let messageQuery = app.staticTexts.matching(identifier: noticeID)
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                messageQuery.count == 1 && messageQuery.element.exists
            },
            "The mutation notice message did not appear as a unique static text.",
        )
        XCTAssertEqual(
            messageQuery.count, 1,
            "Expected exactly one mutation notice message static text.",
        )
        let messageText = messageQuery.element.label.isEmpty
            ? (messageQuery.element.value as? String ?? "")
            : messageQuery.element.label
        XCTAssertTrue(
            messageText.localizedCaseInsensitiveContains(message),
            "The notice is not the localized \(message) message: \(messageText)",
        )

        let titleQuery = app.otherElements
            .containing(.staticText, identifier: noticeID)
            .matching(NSPredicate(format: "value == %@", title))
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                titleQuery.count == 1 && titleQuery.element.exists
            },
            "The mutation notice title did not appear as a unique parent value.",
        )
        XCTAssertEqual(
            titleQuery.count, 1,
            "Expected exactly one mutation notice parent with title \(title).",
        )
        XCTAssertEqual(
            titleQuery.element.value as? String ?? "", title,
            "The notice title is not \(title).",
        )
    }

    private func makeApp() -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "dev.calco.CalCo.Test")
        app.launchEnvironment["CALCO_API_BASE_URL"] = Fixture.baseURL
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
        try CalCoE2E.requireFreshLogin(in: app)
        try signInFixture()
        CalCoE2E.dismissSavePasswordPromptWhenPresent(in: app, timeout: Timeout.short)
        guard CalCoE2E.waitForLoadedDiary(in: app, timeout: Timeout.long) else {
            XCTFail(
                "Fixture sign-in did not reach the diary. \(app.debugDescription)",
            )
            return false
        }
        CalCoE2E.dismissSavePasswordPrompt(in: app)
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.buttons["Not Now"].exists
            },
            "The Save Password sheet still covers the Diary after Not Now.",
        )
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
        #if os(iOS)
            username.tap()
        #else
            app.activate()
            username.click()
        #endif
        username.typeKey("a", modifierFlags: .command)
        username.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        username.typeText(Fixture.username)
        XCTAssertEqual(username.value as? String ?? "", Fixture.username,
                       "The fixture username did not populate the login field.")
        #if os(iOS)
            password.tap()
        #else
            password.click()
        #endif
        password.typeKey("a", modifierFlags: .command)
        password.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        password.typeText(Fixture.password)
        XCTAssertFalse(
            (password.value as? String ?? "").isEmpty,
            "The fixture password did not populate the secure field.",
        )
        #if os(iOS)
            let keyboardSubmit = app.buttons["auth.login.keyboard.submit"]
            if keyboardSubmit.exists, keyboardSubmit.isHittable {
                keyboardSubmit.tap()
            } else {
                app.buttons["auth.login.submit"].tap()
            }
        #else
            app.buttons["auth.login.submit"].click()
        #endif
        #if !os(iOS)
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
                !self.app.textFields["auth.login.username"].isHittable
                    || self.app.descendants(matching: .any)[Identifier.calories].exists
            }, "Hardware-keyboard fixture login did not leave the login form.")
        #endif
    }

    private func tap(_ identifier: String) -> Bool {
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

    private func isTodaySelected() -> Bool {
        let label = app.descendants(matching: .any)[Identifier.calendar].label
        return label.localizedCaseInsensitiveContains("today")
    }

    private func readCalorieSummary() -> CalorieSummary? {
        guard app.descendants(matching: .any)[Identifier.calories].exists else { return nil }
        let remainingNode = app.descendants(matching: .any)[Identifier.remaining]
        let remainingFrame = remainingNode.exists
            && remainingNode.frame.width > 0
            && remainingNode.frame.height > 0
            ? remainingNode.frame.insetBy(dx: -1, dy: -1)
            : nil

        // Logged is the only standalone integer leaf outside the remaining
        // subtree. The goal caption ("of 2,000 kcal") is not a pure integer.
        var loggedCandidates: [Int] = []
        var goalCandidates: [Int] = []
        let texts = app.descendants(matching: .any)[Identifier.calories]
            .descendants(matching: .staticText).allElementsBoundByIndex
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
        CalCoE2E.waitUntil(timeout: Timeout.long) {
            guard let summary = self.readCalorieSummary() else { return false }
            return summary.logged == logged
                && summary.remaining == remaining
                && summary.goal == goal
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

    private func scrollContainer(marker: String) -> XCUIElement? {
        let candidates = app.scrollViews.allElementsBoundByIndex
            + app.collectionViews.allElementsBoundByIndex
            + app.tables.allElementsBoundByIndex
        return candidates.first { $0.exists && $0.descendants(matching: .any)[marker].exists }
            ?? candidates.first { $0.exists }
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
        guard let field = try? revealFanoutControl(identifier, marker: "settings.sheet"),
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
        let control = app.descendants(matching: .any)[identifier]
        if control.exists, control.isHittable {
            return true
        }
        guard let container = scrollContainer(marker: Identifier.calories) else { return false }
        for _ in 0 ..< 14 {
            container.swipeDown()
            if control.exists, control.isHittable {
                return true
            }
        }
        return false
    }

    private func settingsForm() -> XCUIElement? {
        let candidates = app.collectionViews.allElementsBoundByIndex
            + app.tables.allElementsBoundByIndex
            + app.scrollViews.allElementsBoundByIndex
        return candidates.first { container in
            container.descendants(matching: .any)[Identifier.settingsCalories].exists
                || container.descendants(matching: .any)[Identifier.settingsBreakfast].exists
        }
    }

    private func settingsRow(_ identifier: String) -> XCUIElement? {
        let predicate = NSPredicate(format: "identifier ==[c] %@", identifier)
        let matches = app.descendants(matching: .any)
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
        let matches = app.descendants(matching: .any).matching(identifier: identifier)
            .allElementsBoundByIndex.filter {
                $0.exists && $0.frame.width > 0 && $0.frame.height > 0
                    && !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    private func uniqueSettingsSwitch(_ identifier: String) -> XCUIElement? {
        _ = scrollSettingsTo(identifier)
        let candidates = app.switches.matching(identifier: identifier)
            .allElementsBoundByIndex.filter(\.exists)
        let leaves = candidates.filter {
            $0.descendants(matching: .switch).matching(identifier: identifier).count == 0
        }
        let pool = leaves.isEmpty ? candidates : leaves
        guard pool.count == 1 else { return nil }
        return pool[0]
    }

    /// SwiftUI can publish duplicate accessibility wrappers for the same
    /// Library row on some layouts; prefer leaf buttons so a single saved food
    /// is not counted twice.
    private func libraryFoodRows() -> [XCUIElement] {
        let predicate = NSPredicate(format: "identifier BEGINSWITH %@", "library.row.")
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
        return slotToggleValue(toggle)
    }

    private func setSlotToggle(_ identifier: String, on desired: Bool) {
        guard let toggle = uniqueSettingsSwitch(identifier) else {
            XCTFail("The unique native switch \(identifier) is not reachable.")
            return
        }
        guard toggle.isEnabled else {
            XCTFail("The settings switch \(identifier) is disabled.")
            return
        }
        guard toggle.isHittable else {
            XCTFail("The unique native switch \(identifier) is not hittable.")
            return
        }
        guard let current = slotToggleValue(toggle) else {
            XCTFail("The settings switch \(identifier) has no readable boolean value.")
            return
        }
        if current != desired {
            // Semantic tap is attempted first, but SwiftUI publishes the whole
            // row as one hittable switch whose frame spans the row; on some
            // layouts the semantic tap does not reach the inner UISwitch. Keep
            // the previously verified trailing-edge coordinate tap as a narrow
            // fallback rather than leaving the tree regressed.
            var changed = false
            if toggle.isHittable {
                toggle.tap()
                changed = CalCoE2E.waitUntil(timeout: Timeout.short) {
                    self.slotToggleValue(toggle) == desired
                }
            }
            if !changed {
                let frame = toggle.frame
                guard frame.width > 0, frame.height > 0 else {
                    XCTFail("The native switch \(identifier) has no rendered frame.")
                    return
                }
                let inset = min(34, frame.width / 2)
                let point = CGPoint(x: frame.maxX - inset, y: frame.midY)
                let barTop = settingsBarTop()
                guard app.frame.contains(point), point.y <= barTop - 8 else {
                    XCTFail("The native switch point for \(identifier) is not reachable above the tab bar: "
                        + "point=\(point), barTop=\(barTop).")
                    return
                }
                toggle.coordinate(withNormalizedOffset: CGVector(
                    dx: max(0, min(1, (frame.width - inset) / frame.width)),
                    dy: 0.5,
                )).tap()
                XCTAssertTrue(
                    CalCoE2E.waitUntil(timeout: Timeout.short) {
                        self.slotToggleValue(toggle) == desired
                    },
                    "The settings switch \(identifier) did not change from \(current) to \(desired): "
                        + "value=\(String(describing: toggle.value)), "
                        + "hittable=\(toggle.isHittable), frame=\(toggle.frame).",
                )
            }
        }
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.slotToggleIsOn(identifier) == desired
            },
            "The settings row \(identifier) did not reach \(desired).",
        )
    }

    private func assertMacroModePercent() -> Bool {
        _ = waitForDiarySummaryVisible()
        let menu = app.descendants(matching: .any)[Identifier.macroMode]
        guard menu.exists, menu.label.localizedCaseInsensitiveContains("Percent") else {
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

    private func requireMockFixture() throws {
        let response: MockResponse
        do {
            response = try mockRequest(method: "GET", path: "/__qa/health")
        } catch {
            throw HarnessError(description:
                "MANDATORY fixture missing: NativeCompletionQAMockServer.py is not "
                    + "running at \(Fixture.baseURL): \(error)")
        }
        guard response.status == 200,
              let object = try? JSONSerialization.jsonObject(with: response.data)
              as? [String: Any],
              object["fixture"] as? String == Fixture.fixtureMarker
        else {
            throw HarnessError(description:
                "MANDATORY fixture mismatch: a service at \(Fixture.baseURL) is not the "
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
        trackNutritionReads: Bool = false,
    ) throws {
        var body: [String: Any] = [
            "today": Self.isoDay(Date()),
            "log_post": "success",
            "seed_logs": true,
            "assistant_enabled": assistantEnabled,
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
        ownedBatchHold = holdBatchPost
        let response = try mockRequest(method: "POST", path: "/__qa/reset", json: body)
        XCTAssertEqual(response.status, 200, "The native QA fixture rejected its reset.")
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
        XCTAssertEqual(response.status, 200, "The native QA fixture rejected its reset.")
    }

    private func parseFixtureState(_ data: Data) throws -> FixtureState {
        guard let object = try JSONSerialization.jsonObject(with: data)
            as? [String: Any]
        else {
            throw HarnessError(description: "The fixture returned malformed state.")
        }
        // Pull-refresh read diagnostics change on every legitimate GET. Remove
        // ONLY those four additive read counters from the canonical domain
        // snapshot; every preexisting field is compared exactly as before.
        var canonicalObject = object
        for key in ["logs_get_attempts", "logs_get_in_flight",
                    "logs_get_hold_armed", "logs_get_commits"]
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
            logsGetAttempts: payload?.logsGetAttempts,
            logsGetInFlight: payload?.logsGetInFlight,
            logsGetHoldArmed: payload?.logsGetHoldArmed,
            logsGetCommits: payload?.logsGetCommits,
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
            box.status = (response as? HTTPURLResponse)?.statusCode ?? -1
            box.error = error
            expectation.fulfill()
        }.resume()
        wait(for: [expectation], timeout: 15)
        if let error = box.error {
            throw error
        }
        return MockResponse(status: box.status, data: box.data)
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
        try tapFanoutButton("search.openMeals")
        try tapFanoutButton("meals.list.row.qa-meal-1")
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
        let nutrients = [("Calories", "100.00", "kcal"), ("Protein", "1.00", "g"),
                         ("Carbohydrates", "20.00", "g"), ("Fat", "0.50", "g")]
        func previewVisible() -> Bool {
            nutrients.allSatisfy { nutrient in
                [nutrient.0, nutrient.1, nutrient.2].allSatisfy { label in
                    sheet.descendants(matching: .staticText)
                        .matching(NSPredicate(format: "label == %@", label))
                        .allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
                }
            }
        }
        let container = try XCTUnwrap(scrollContainer(marker: "foodDetail.amount.field"))
        for _ in 0 ..< 6 where !previewVisible() {
            container.swipeUp()
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) { previewVisible() },
                      "The four exact meal preview nutrients are missing.")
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
        try tapFanoutButton("library.foods")
        XCTAssertTrue(app.descendants(matching: .any)["library.empty"]
            .waitForExistence(timeout: Timeout.long), "The reset Library should be empty.")
        captureVisual("library-empty")
        try tapFanoutButton("library.add")
        try tapFanoutButton("library.add.custom")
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
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try dismissFanoutLibraryKeyboard()
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try tapFanoutButton("library.editor.save")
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
        XCTAssertTrue(tap(Identifier.macroMode))
        XCTAssertTrue(selectMenuOption("Percent"))
        XCTAssertTrue(assertMacroModePercent())
        XCTAssertTrue(tap(Identifier.manageSlots))
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsSheet]
            .waitForExistence(timeout: Timeout.normal))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.settingsRow(Identifier.settingsBreakfast) != nil
        })
        for identifier in [Identifier.settingsBreakfast, Identifier.settingsLunch,
                           Identifier.settingsDinner, Identifier.settingsSnack]
        {
            setSlotToggle(identifier, on: true)
        }
        setSlotToggle(Identifier.settingsLateNightSnack, on: false)
        try tapFanoutButton(Identifier.settingsSlotsSave)
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsSlotsSaved]
            .waitForExistence(timeout: Timeout.long))
        try tapFanoutButton(Identifier.diaryTab)
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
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
        XCTAssertTrue(app.textFields["search.field"].waitForExistence(timeout: Timeout.normal))
        let backs = app.navigationBars.buttons.matching(
            NSPredicate(format: "label ==[c] %@ OR label ==[c] %@", "Back", "Diary"),
        ).allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(backs.count, 1, "Expected one semantic Search Back action.")
        try XCTUnwrap(backs.count == 1 ? backs.first : nil).tap()
    }

    private func assertHistoricalFanout(_ baseline: FanoutBaseline, addedCalories: Int) throws {
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.app.descendants(matching: .any)[Identifier.calories].exists
                && self.app.descendants(matching: .any)[Identifier.calendar].exists
        })
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        XCTAssertTrue(waitForSummary(logged: 800 + addedCalories,
                                     remaining: 1200 - addedCalories, goal: 2000))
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
            self.isSignedInDiaryVisible()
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
        XCTAssertTrue(revealDiaryTopControl(Identifier.manageSlots))
        XCTAssertTrue(tap(Identifier.manageSlots))
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsSheet]
            .waitForExistence(timeout: Timeout.normal))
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
        for identifier in [Identifier.settingsBreakfast, Identifier.settingsLunch,
                           Identifier.settingsDinner, Identifier.settingsSnack]
        {
            XCTAssertEqual(slotToggleIsOn(identifier), true)
        }
        XCTAssertEqual(slotToggleIsOn(Identifier.settingsLateNightSnack), false)
        try tapFanoutButton(Identifier.diaryTab)
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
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

    private func selectFanoutGramUnit() throws {
        let identifier = "foodDetail.unit.picker"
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

    private func assertFanoutBreakfastSelection(_ family: String) {
        let identifier = "foodDetail.mealSlot.picker"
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
        throw HarnessError(description: "Control \(identifier) is not reachable.")
    }

    private func dismissFanoutLibraryKeyboard() throws {
        #if os(iOS)
            if app.keyboards.firstMatch.exists {
                if CalCoE2E.waitUntil(timeout: Timeout.short, condition: {
                    self.app.buttons["library.editor.keyboard.done"].isHittable
                        && self.app.buttons["library.editor.keyboard.done"].isEnabled
                }) {
                    try tapFanoutButton("library.editor.keyboard.done")
                    XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                        !self.app.keyboards.firstMatch.exists
                    }, "The manual Library editor keyboard did not dismiss.\n\(app.debugDescription)")
                }
            } else {
                // iPadOS with hardware/external input has no software keyboard and
                // no Done accessory; callers still prove exact field values.
                XCTAssertFalse(app.keyboards.firstMatch.exists,
                               "An unexpected on-screen keyboard is present.\n\(app.debugDescription)")
            }
        #else
            XCTAssertFalse(app.keyboards.firstMatch.exists,
                           "macOS must not present an on-screen keyboard.\n\(app.debugDescription)")
        #endif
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
                    "logs_get_hold_armed", "logs_get_commits"]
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
        let menu = app.descendants(matching: .any)[Identifier.macroMode]
        guard menu.waitForExistence(timeout: Timeout.normal) else {
            throw HarnessError(description: "The macro mode menu is missing.")
        }
        XCTAssertTrue(
            menu.label.localizedCaseInsensitiveContains("Grams"),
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
        XCTAssertTrue(
            revealDiaryTopControl(Identifier.manageSlots),
            "Today's Manage Slots control was not reachable.",
        )
        XCTAssertTrue(tap(Identifier.manageSlots), "Manage Slots is not reachable.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.settingsSheet]
                .waitForExistence(timeout: Timeout.normal),
            "settings.sheet is missing.",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                self.settingsRow(Identifier.settingsCalories) != nil
                    && self.settingsRow(Identifier.settingsBreakfast) != nil
            },
            "Settings did not load both the goal and meal-slot sections.",
        )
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
        for identifier in [
            Identifier.settingsBreakfast, Identifier.settingsLunch,
            Identifier.settingsDinner, Identifier.settingsSnack,
            Identifier.settingsLateNightSnack,
        ] {
            XCTAssertEqual(slotToggleIsOn(identifier), true,
                           "\(identifier) must be enabled by default.")
        }
        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
            },
            "settings.sheet was not dismissed.",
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
        XCTAssertTrue(tap("library.foods"), "The Foods section is not reachable.")
        try tapFanoutButton("library.add")
        let createWithAI = app.buttons["library.createWithAI"]
        XCTAssertTrue(createWithAI.waitForExistence(timeout: Timeout.normal))
        createWithAI.tap()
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
        XCTAssertTrue(tap("library.foods"))
        try tapFanoutButton("library.add")
        XCTAssertTrue(tap("library.add.custom"), "Manual create is not reachable.")
        let manualName = app.textFields["library.editor.name"]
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
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try dismissFanoutLibraryKeyboard()
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try tapFanoutButton("library.editor.save")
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
        XCTAssertTrue(tap("library.foods"))
        try tapFanoutButton("library.add")
        XCTAssertTrue(tap("library.createWithAI"))
        XCTAssertTrue(app.descendants(matching: .any)["assistant.composer"]
            .waitForExistence(timeout: Timeout.normal))
        sendAssistantPrompt("Draft a 100 g oat food with four macros for review.")
        XCTAssertTrue(app.staticTexts["Native QA AI Oats"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["assistant.draft.warnings"].exists)
        captureVisual("assistant-draft-review")
        let beforeAccept = try mockCounts()
        XCTAssertEqual(beforeAccept.draftRequests, baseline.draftRequests + 1)
        app.buttons["assistant.draft.accept"].tap()
        let name = app.textFields["library.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long))
        XCTAssertEqual(name.value as? String, "Native QA AI Oats")
        XCTAssertEqual(try mockCounts().foodCreates, beforeAccept.foodCreates,
                       "Accepting the draft must not write a food.")
        XCTAssertEqual(try mockCounts().logAttempts, beforeAccept.logAttempts,
                       "Accepting the draft must not write a log.")
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try tapFanoutButton("library.editor.save")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.mockCounts())?.foodCreates == beforeAccept.foodCreates + 1
        }, "Explicit review did not issue exactly one food POST.")
        XCTAssertEqual(try mockCounts().logAttempts, beforeAccept.logAttempts,
                       "A custom-food save must not write a log.")
    }

    func testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000),
                      "The historical day did not settle at 800 / 1200 / 2000.")
        XCTAssertTrue(
            waitForDiarySummaryVisible(),
            "The historical diary summary was not visible before Food detail.",
        )
        let historicalDay = Self.isoDay(historicalDayDate(fromFixtureToday: baseline.today))
        let preWriteState = try fixtureState()

        guard let addFood = scrollToElement(
            Identifier.addFoodBreakfast, marker: Identifier.calories, direction: .upward,
        ) else {
            XCTFail("The historical Breakfast Add Food control is not reachable.")
            return
        }
        addFood.tap()
        XCTAssertTrue(app.descendants(matching: .any)["search.loggingContext"]
            .waitForExistence(timeout: Timeout.long), "Add Food did not open Search.")
        let searchField = app.textFields["search.field"]
        XCTAssertTrue(searchField.waitForExistence(timeout: Timeout.normal))
        searchField.tap()
        searchField.typeText("apple")
        let result = app.buttons["search.result.qa-apple"]
        XCTAssertTrue(result.waitForExistence(timeout: Timeout.long),
                      "The positive qa-apple result is missing.")
        result.tap()
        let amountField = app.textFields["foodDetail.amount.field"]
        XCTAssertTrue(amountField.waitForExistence(timeout: Timeout.long),
                      "Food detail did not load.\n\(app.debugDescription)")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts,
                       "Opening or editing Food detail wrote before Log.")

        XCTAssertTrue(replaceFieldText(amountField, with: "150"),
                      "The 150 g amount was not retained.")
        try selectFanoutGramUnit()
        assertFanoutBreakfastSelection("FoodDetail")
        let slotPicker = app.buttons["foodDetail.mealSlot.picker"]
        XCTAssertTrue(slotPicker.waitForExistence(timeout: Timeout.normal) && slotPicker.isHittable,
                      "The meal-slot picker is not hittable before Log.")
        XCTAssertEqual(try fixtureState().logPostAttempts, baseline.logPostAttempts,
                       "Amount/unit edits wrote before Log.")

        // iOS decimalPad has no Return key; the product's explicit LogForm Done
        // control is the native dismissal path (no coordinate hack). macOS has
        // a hardware keyboard and no Done control, so only iOS taps it. The
        // whole Log flow and its one-POST proof still run on every platform.
        #if os(iOS)
            try tapFanoutButton("logForm.keyboard.done")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.keyboards.firstMatch.exists
            }, "The LogForm Done control did not dismiss the decimal keyboard.")
        #endif
        XCTAssertFalse(app.keyboards.firstMatch.exists,
                       "An on-screen keyboard is still covering the Log form.")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
            let field = self.app.textFields["foodDetail.amount.field"]
            guard field.exists else { return false }
            let visible = field.frame.intersection(self.app.frame)
            return visible.width > 0 && visible.height > 0
        }, "The portion amount field is not in the visible viewport before capture.")
        captureVisual("food-detail-portion-form")
        let submit = try revealFanoutControl("foodDetail.submit", marker: "foodDetail.amount.field")
        XCTAssertTrue(submit.isHittable && submit.isEnabled,
                      "foodDetail.submit is not an actionable Log control.")
        captureVisual("food-detail-log-confirm")
        submit.tap()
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
        XCTAssertTrue(log.id.contains("new-log-"),
                      "The new row does not carry the POST-created ID prefix.")
        XCTAssertEqual(log.date, historicalDay, "The POST lost the captured historical date.")
        XCTAssertEqual(log.mealSlot, "breakfast", "The POST lost the captured Breakfast slot.")
        XCTAssertEqual(log.amount, "150", "The POST lost the edited 150 g amount.")
        XCTAssertEqual(log.unit, "g", "The POST lost the selected Gram unit.")

        try tapSemanticBack(labels: ["Back", "Search", "Diary"])
        XCTAssertTrue(app.textFields["search.field"]
            .waitForExistence(timeout: Timeout.long),
            "The first Back did not return to the visible Search screen.")
        XCTAssertTrue(app.textFields["search.field"].isHittable,
                      "Search is not genuinely on top after the first Back.")
        XCTAssertFalse(isSignedInDiaryVisible(),
                       "A hidden Diary was reported while Search was still on top.")
        try tapSemanticBack()

        let returnedMarker = app.descendants(matching: .any)[Identifier.calories]
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.isSignedInDiaryVisible()
        }, "The second Back did not return to the native Diary.")
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The returned historical calendar is unreachable.")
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

    /// Management-host Meals must own its stack: opening it from the Library
    /// hub stays on Meals, exposes exactly one root Back, and returning once
    /// lands on the hub. Repeat the round trip to catch a stale path write-back
    /// that only bounces on a later open.
    func testLibraryMealsSingleBackAndNoBounceOnManagementHost() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tapTab("Library"), "The Library tab is not reachable.")
        XCTAssertTrue(app.descendants(matching: .any)["library.meals"]
            .waitForExistence(timeout: Timeout.normal), "The hub Meals link is missing.")

        for round in 0 ..< 2 {
            XCTAssertTrue(tap("library.meals"),
                          "The Library Meals destination is not reachable (round \(round)).")
            XCTAssertTrue(app.descendants(matching: .any)["meals.list"]
                .waitForExistence(timeout: Timeout.long), "The Meals list did not load.")

            XCTAssertEqual(hittableCount("meals.library.back"), 1,
                           "Meals must expose exactly one reachable Library Back (round \(round)).")
            XCTAssertEqual(hittableCount("meals.close"), 0,
                           "A management host must not also show Close (round \(round)).")
            XCTAssertEqual(hittableCount("library.hub.back"), 0,
                           "The hub Back must not survive under Meals (round \(round)).")

            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                self.app.descendants(matching: .any)["meals.list"].exists
                    && !self.app.descendants(matching: .any)["library.meals"].isHittable
            }, "Opening Meals bounced back to the hub (round \(round)).")

            XCTAssertTrue(tap("meals.library.back"),
                          "The single Meals Back is not tappable (round \(round)).")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.app.descendants(matching: .any)["library.meals"].isHittable
                    && !self.app.descendants(matching: .any)["meals.list"].exists
            }, "Meals Back did not return once to the hub (round \(round)). \(app.debugDescription)")
            XCTAssertEqual(hittableCount("library.hub.back"), 0,
                           "The hub root must not expose a Back of its own (round \(round)).")
        }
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
        #if os(iOS)
            XCTAssertTrue(app.keyboards.firstMatch.exists,
                          "The Meals field did not present its software keyboard.")
            try tapFanoutButton("meals.editor.keyboard.done")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.keyboards.firstMatch.exists
                    && !self.app.buttons["meals.editor.keyboard.done"].exists
            }, "The unique Meals Done control did not dismiss the keyboard and clear focus.")
        #endif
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
        XCTAssertTrue(tap("library.meals"), "The Library Meals destination is not reachable.")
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
        // would create two genuine "Search Food" choosers, not AX aliases.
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

        try tapFanoutButton("meals.detail.delete")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: Timeout.normal),
                      "The destructive delete confirmation did not appear.")
        let confirm = alert.buttons["Delete Meal"]
        XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal) && confirm.isHittable,
                      "The Delete Meal confirmation is not actionable.")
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

        let hubBacks = app.navigationBars.buttons.matching(
            NSCompoundPredicate(orPredicateWithSubpredicates: [
                NSPredicate(format: "label ==[c] %@", "Back"),
                NSPredicate(format: "label ==[c] %@", "Library"),
            ]),
        ).allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        XCTAssertEqual(hubBacks.count, 1,
                       "Expected one semantic Back to the Library hub.\n\(app.debugDescription)")
        try XCTUnwrap(hubBacks.count == 1 ? hubBacks.first : nil).tap()
        XCTAssertTrue(app.descendants(matching: .any)["library.foods"]
            .waitForExistence(timeout: Timeout.normal),
            "Back did not return to the Library hub Foods link.")
        XCTAssertTrue(app.descendants(matching: .any)["library.foods"].isHittable,
                      "The Library hub Foods link is not hittable after Back.")
        XCTAssertTrue(app.descendants(matching: .any)["library.meals"].isHittable,
                      "The Library hub Meals link is not hittable after Back.")
        XCTAssertFalse(app.descendants(matching: .any)["meals.list"].isHittable,
                       "The Meals root is still on top after Back.")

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
        let scope = "library.detail.nutrients"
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
        let expected: [(code: String, name: String, amount: String, unit: String)] = [
            ("ENERGY_KCAL", "Calories", "175.00", "kcal"),
            ("PROTEIN_G", "Protein", "10.00", "g"),
            ("CARBS_G", "Carbohydrates", "20.00", "g"),
            ("FAT_G", "Fat", "5.00", "g"),
        ]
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

    private func libraryDeleteConfirmationContainer() -> XCUIElement? {
        let containers = app.sheets.allElementsBoundByIndex
            + app.alerts.allElementsBoundByIndex
            + app.popovers.allElementsBoundByIndex
            + app.dialogs.allElementsBoundByIndex
        var groups: [String: [XCUIElement]] = [:]
        for container in containers {
            guard container.exists, container.frame.width > 0, container.frame.height > 0 else { continue }
            let shown = container.frame.intersection(app.frame)
            guard shown.width > 0, shown.height > 0 else { continue }
            let titles = container.descendants(matching: .any).allElementsBoundByIndex.filter { node in
                node.exists
                    && node.label.trimmingCharacters(in: .whitespacesAndNewlines) == "Delete food?"
                    && node.frame.intersection(app.frame).width > 0
                    && node.frame.intersection(app.frame).height > 0
            }
            let titleFrames = Set(titles.map { libraryDeleteFrameKey($0.frame) })
            guard titleFrames.count == 1 else { continue }
            let actions = container.buttons.allElementsBoundByIndex.filter { button in
                button.exists && button.isHittable && button.isEnabled
                    && (button.identifier == "library.detail.delete.confirm.action"
                        || button.label.localizedCaseInsensitiveCompare("Delete food") == .orderedSame)
            }
            let actionFrames = Set(actions.map { libraryDeleteFrameKey($0.frame) })
            guard actionFrames.count == 1, let action = actions.first else { continue }
            let fingerprint = titleFrames.first! + "|" + actionFrames.first!
                + "|" + action.identifier + "|" + action.label
            groups[fingerprint, default: []].append(container)
        }
        guard groups.count == 1, let group = groups.first?.value else { return nil }
        var unique: [XCUIElement] = []
        for container in group {
            let key = "\(container.elementType.rawValue)|" + container.identifier + "|"
                + libraryDeleteFrameKey(container.frame)
            guard !unique.contains(where: {
                "\($0.elementType.rawValue)|\($0.identifier)|"
                    + libraryDeleteFrameKey($0.frame) == key
            }) else { continue }
            unique.append(container)
        }
        return unique.min { lhs, rhs in
            let lhsArea = lhs.frame.width * lhs.frame.height
            let rhsArea = rhs.frame.width * rhs.frame.height
            if lhsArea != rhsArea {
                return lhsArea < rhsArea
            }
            let lhsKey = "\(lhs.elementType.rawValue)|" + lhs.identifier + "|"
                + libraryDeleteFrameKey(lhs.frame)
            let rhsKey = "\(rhs.elementType.rawValue)|" + rhs.identifier + "|"
                + libraryDeleteFrameKey(rhs.frame)
            return lhsKey < rhsKey
        }
    }

    private func libraryDeleteDialogButtons() -> [XCUIElement] {
        guard let container = libraryDeleteConfirmationContainer() else { return [] }
        let candidates = container.buttons.allElementsBoundByIndex.filter {
            $0.exists && $0.isHittable && $0.isEnabled
        }
        let leaves = candidates.filter {
            $0.descendants(matching: .button).matching(identifier: $0.identifier).count == 0
        }
        let pool = leaves.isEmpty ? candidates : leaves
        var seen: Set<String> = []
        return pool.filter { element in
            let frame = element.frame
            let key = element.identifier + "|" + element.label + "|"
                + "\(frame.origin.x),\(frame.origin.y),\(frame.width),\(frame.height)"
            guard !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }
    }

    private func hasLibraryDeleteConfirmAction() -> Bool {
        let buttons = libraryDeleteDialogButtons()
        func has(_ identifier: String, label: String) -> Bool {
            buttons.filter { $0.identifier == identifier }.count == 1
                || buttons.filter {
                    $0.label.localizedCaseInsensitiveCompare(label) == .orderedSame
                }.count == 1
        }
        guard let container = libraryDeleteConfirmationContainer() else { return false }
        let titleVisible = container.descendants(matching: .any).allElementsBoundByIndex.contains { node in
            node.exists
                && node.label.trimmingCharacters(in: .whitespacesAndNewlines) == "Delete food?"
                && node.frame.intersection(app.frame).width > 0
                && node.frame.intersection(app.frame).height > 0
        }
        return titleVisible
            && has("library.detail.delete.confirm.action", label: "Delete food")
    }

    private func libraryDeleteConfirmButton() throws -> XCUIElement {
        let buttons = libraryDeleteDialogButtons()
        func pick(_ identifier: String, label: String, role: String) throws -> XCUIElement {
            let byID = buttons.filter { $0.identifier == identifier }
            XCTAssertTrue(byID.count <= 1, "Ambiguous \(role) identifier: \(byID.count).")
            if byID.count == 1 {
                return byID[0]
            }
            let byLabel = buttons.filter {
                $0.label.localizedCaseInsensitiveCompare(label) == .orderedSame
            }
            XCTAssertEqual(byLabel.count, 1,
                           "Expected exactly one \(role) button by semantic label; "
                               + "ids=\(byID.count), labels=\(byLabel.count).")
            guard byLabel.count == 1, let button = byLabel.first else {
                throw HarnessError(description: "No unique \(role) button in the delete confirmation.")
            }
            return button
        }
        return try pick("library.detail.delete.confirm.action", label: "Delete food", role: "confirm")
    }

    private func libraryDeleteCancelButton() -> XCUIElement? {
        let buttons = libraryDeleteDialogButtons()
        let byID = buttons.filter { $0.identifier == "library.detail.delete.confirm.cancel" }
        if byID.count == 1 {
            return byID[0]
        }
        guard byID.isEmpty else { return nil }
        let byLabel = buttons.filter {
            $0.label.localizedCaseInsensitiveCompare("Cancel") == .orderedSame
        }
        return byLabel.count == 1 ? byLabel[0] : nil
    }

    private func dismissLibraryDeleteConfirmation() throws {
        if let cancel = libraryDeleteCancelButton() {
            cancel.tap()
        } else {
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
            !self.hasLibraryDeleteConfirmAction()
        }, "Neither Cancel nor the native Escape dismissal closed the delete confirmation.\n\(app.debugDescription)")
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
        XCTAssertTrue(tap("library.foods"), "The Foods section is not reachable.")
        try tapFanoutButton("library.add")
        XCTAssertTrue(tap("library.add.custom"), "Manual create is not reachable.")
        let name = app.textFields["library.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: Timeout.long),
                      "The manual Library editor did not open.")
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
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try dismissFanoutLibraryKeyboard()
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try dismissFanoutLibraryKeyboard()
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try tapFanoutButton("library.editor.save")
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
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try tapFanoutButton("library.editor.save")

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
        XCTAssertFalse(app.descendants(matching: .any)["library.detail"].isHittable,
                       "The stale pre-Save detail is still on top after Save.")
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
        }, "The destructive delete confirmation did not expose actionable buttons.")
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
        }, "The second delete request did not reopen the confirmation.")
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

    func testDiaryCalendarPickerCancelAndDoneUnchangedDayWriteNothing() throws {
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

        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The calendar control is not reachable.")
        XCTAssertTrue(tap(Identifier.calendar), "The calendar control did not open the picker.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.datePicker]
                .waitForExistence(timeout: Timeout.normal),
            "The date-picker sheet did not open.",
        )
        let cancel = app.buttons[Identifier.datePickerCancel]
        let done = app.buttons[Identifier.datePickerDone]
        XCTAssertTrue(cancel.waitForExistence(timeout: Timeout.normal),
                      "diary.datePicker.cancel is missing.")
        XCTAssertTrue(cancel.isHittable, "Cancel is not hittable in the picker sheet.")
        XCTAssertTrue(cancel.isEnabled, "Cancel is disabled in the picker sheet.")
        XCTAssertTrue(done.waitForExistence(timeout: Timeout.normal),
                      "diary.datePicker.done is missing.")
        XCTAssertTrue(done.isHittable, "Done is not hittable in the picker sheet.")
        XCTAssertTrue(done.isEnabled, "Done is disabled before any change.")
        captureVisual("diary-calendar-picker")

        cancel.tap()
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.datePicker].exists
            },
            "Cancel did not dismiss the date-picker sheet.",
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
        XCTAssertEqual(try fixtureState().logPostAttempts, before.logPostAttempts,
                       "Cancel wrote a log.")
        XCTAssertEqual(try fixtureState().logCount, before.logCount,
                       "Cancel added or removed a log.")

        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The calendar control is not reachable on reopen.")
        XCTAssertTrue(tap(Identifier.calendar), "The calendar control did not reopen the picker.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.datePicker]
                .waitForExistence(timeout: Timeout.normal),
            "The date-picker sheet did not reopen.",
        )
        let doneAgain = app.buttons[Identifier.datePickerDone]
        XCTAssertTrue(doneAgain.waitForExistence(timeout: Timeout.normal),
                      "diary.datePicker.done is missing on reopen.")
        XCTAssertTrue(doneAgain.isHittable, "Done is not hittable on reopen.")
        XCTAssertTrue(doneAgain.isEnabled, "Done is disabled before any change on reopen.")
        doneAgain.tap()
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.datePicker].exists
            },
            "Done did not dismiss the date-picker sheet.",
        )
        XCTAssertTrue(
            isSignedInDiaryVisible(),
            "Done did not return the native Diary.",
        )
        XCTAssertTrue(isTodaySelected(), "Done changed the selected date.")
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, calendarLabel,
                       "Done changed the calendar date label.")
        XCTAssertTrue(waitForSummary(logged: 0, remaining: 2000, goal: 2000),
                      "Done changed Today's summary.")
        let after = try fixtureState()
        XCTAssertEqual(after.logPostAttempts, before.logPostAttempts, "Done wrote a log.")
        XCTAssertEqual(after.logCount, before.logCount, "Done added or removed a log.")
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
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not settle at 800 / 1200 / 2000.",
        )
        XCTAssertEqual(
            collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs),
            "The historical log rows were not all retained before the report.",
        )
        XCTAssertTrue(
            revealDiaryTopControl("diary.nutrition"),
            "The historical Nutrition card control is unreachable before the report.",
        )
        XCTAssertFalse(isTodaySelected(), "Today was selected instead of the historical day.")
        let calendarBefore = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertFalse(calendarBefore.isEmpty, "The historical calendar label is empty.")

        XCTAssertTrue(tap("diary.nutrition"), "diary.nutrition is not reachable.")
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
        XCTAssertFalse(app.descendants(matching: .any)[Identifier.mutationNotice].exists,
                       "The report journey showed a mutation notice.")
        XCTAssertEqual(try fixtureState().logCount, 8, "The report journey added or removed a log.")
        XCTAssertEqual(try fixtureState().logPostAttempts, 0, "The report journey wrote a log.")
    }

    func testSearchBarcodeNutritionAndRecentsJourney() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        XCTAssertTrue(tapTab("Search"), "The Search tab is not reachable.")
        XCTAssertTrue(app.textFields["search.field"].waitForExistence(timeout: Timeout.normal))

        XCTAssertFalse(app.descendants(matching: .any)["search.recent.select.product:qa-apple"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["search.batch.reviewButton"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["search.batch.submit"].exists)

        let barcodeScope = app.segmentedControls["search.scope"].firstMatch.buttons["Barcode"]
        XCTAssertTrue(barcodeScope.waitForExistence(timeout: Timeout.normal) && barcodeScope.isHittable)
        barcodeScope.tap()
        let barcode = app.textFields["search.barcode.field"]
        XCTAssertTrue(barcode.waitForExistence(timeout: Timeout.normal))
        barcode.tap()
        barcode.typeText("0012345")
        XCTAssertEqual(barcode.value as? String, "0012345", "Leading zeros were stripped.")
        app.buttons["search.barcode.lookupButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["search.barcode.notFound"]
            .waitForExistence(timeout: Timeout.long),
            "The 404 did not show a reviewed not-found state.")

        captureVisual("search-barcode-not-found")

        XCTAssertTrue(tapTab("Diary"))
        try revealFanoutControl(Identifier.addFoodBreakfast, marker: Identifier.calories).tap()
        let field = app.textFields["search.field"]
        field.tap()
        field.typeText("apple")
        let result = app.buttons["search.result.qa-apple"]
        XCTAssertTrue(result.waitForExistence(timeout: Timeout.long))
        captureVisual("search-results")
        result.tap()
        XCTAssertTrue(app.textFields["foodDetail.amount.field"]
            .waitForExistence(timeout: Timeout.long),
            "Food detail did not load.\n\(app.debugDescription)")
        let energy = app.staticTexts["foodDetail.liveNutrition.energy"]
        XCTAssertNotNil(scrollToElement("foodDetail.liveNutrition.energy",
                                        marker: "foodDetail.amount.field", direction: .upward))
        XCTAssertGreaterThan(energy.frame.height, 20, "The live nutrition figure is not readable.")
        XCTAssertTrue(app.staticTexts["Protein"].exists)
        XCTAssertTrue(app.staticTexts["Carbohydrates"].exists)
        XCTAssertTrue(app.staticTexts["Fat"].exists)
        captureVisual("nutrition-food-detail-live")

        XCTAssertTrue(tapTab("Diary"))
        try revealFanoutControl(Identifier.addFoodBreakfast, marker: Identifier.calories).tap()
        let quickAdd = app.buttons["search.quickAdd.product:qa-apple.100.g"]
        XCTAssertTrue(quickAdd.waitForExistence(timeout: Timeout.long))
        quickAdd.tap()
        XCTAssertTrue(app.descendants(matching: .any)["search.quickAdd.added"]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            guard let counts = try? self.mockCounts() else { return false }
            return counts.logAttempts == baseline.logAttempts + 1
                && counts.logCount == baseline.logCount + 1
        }, "One quantity chip must be exactly one log POST and one row.")
        let final = try mockCounts()
        guard let created = final.logs.last else {
            XCTFail("The recents quick-add row was not written.")
            return
        }
        XCTAssertEqual(created.date, Self.isoDay(Date()))
        XCTAssertNotNil(created.mealSlot)
    }

    func testAPIKeySecretSceneAndDiscardGuards() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(tap(Identifier.editGoals), "Settings is not reachable.")
        XCTAssertTrue(app.textFields[Identifier.settingsCalories]
            .waitForExistence(timeout: Timeout.normal))
        guard let entry = scrollToElement("settings.apiKeys.entry",
                                          marker: Identifier.settingsSheet,
                                          direction: .upward)
        else {
            XCTFail("The API-key entry is not reachable in Settings.")
            return
        }
        entry.tap()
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
                NSPredicate(format: "label CONTAINS[c] %@", "Create API Key"),
            ).firstMatch
        }
        for _ in 0 ..< 5 where !submit.isHittable {
            let forms = app.collectionViews.allElementsBoundByIndex
            guard let createForm = forms.last, createForm.exists else { break }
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
            XCTAssertTrue(alert.buttons["Revoke key"].exists)
            alert.buttons["Revoke key"].tap()
        } else {
            let confirm = app.sheets.firstMatch.buttons["Revoke key"]
            XCTAssertTrue(confirm.waitForExistence(timeout: Timeout.normal))
            confirm.tap()
        }
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            !self.app.buttons["settings.apiKeys.revoke.qa-api-key-1"].exists
        }, "The revoked key remained listed.")

        XCTAssertTrue(tapTab("Diary"))
        XCTAssertTrue(tap(Identifier.editGoals))
        _ = try revealFanoutControl(Identifier.settingsCalories,
                                    marker: "settings.apiKeys.entry")
        XCTAssertTrue(app.textFields[Identifier.settingsCalories]
            .waitForExistence(timeout: Timeout.normal))
        replaceGoalField(Identifier.settingsCalories, with: "2299")
        #if os(iOS)
            try tapFanoutButton("settings.keyboard.done")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) { !self.app.keyboards.firstMatch.exists },
                          "The Settings keyboard did not dismiss.\n\(app.debugDescription)")
        #else
            XCTAssertFalse(app.keyboards.firstMatch.exists,
                           "macOS must not present an on-screen keyboard in Settings.\n\(app.debugDescription)")
        #endif
        XCTAssertEqual(app.textFields[Identifier.settingsCalories].value as? String, "2299",
                       "The dirty calories draft was not retained after closing the keyboard.")
        XCTAssertTrue(tapTab("Diary"))
        let draftAlert = app.alerts.firstMatch
        XCTAssertTrue(draftAlert.waitForExistence(timeout: Timeout.normal),
                      "Leaving a dirty Settings draft did not ask for confirmation.")
        try tapFanoutButton("settings.discard.cancel")
        XCTAssertTrue(app.textFields[Identifier.settingsCalories].exists,
                      "Cancel discarded the dirty draft.")
        XCTAssertEqual(app.textFields[Identifier.settingsCalories].value as? String, "2299",
                       "Cancel did not retain the dirty draft.")
    }

    private struct MockCounts: Decodable {
        let draftRequests: Int
        let foodCreates: Int
        let logAttempts: Int
        let logCount: Int
        let apiKeys: Int
        let logs: [FixtureLog]

        enum CodingKeys: String, CodingKey {
            case logs
            case draftRequests = "assistant_draft_request_count"
            case foodCreates = "custom_food_create_count"
            case logAttempts = "log_post_attempts"
            case logCount = "log_count"
            case apiKeys = "api_key_count"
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
        if let identifier = typedIdentifier {
            let tabs = canonicalTabElements(identifier)
            XCTAssertTrue(tabs.count <= 1,
                          "Ambiguous physical tabs for \(identifier): \(tabs.count).")
            if tabs.count == 1 {
                let target = tabs[0]
                if target.exists, target.isHittable, target.isEnabled {
                    target.tap()
                    return true
                }
                return false
            }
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
        try tapFanoutButton("library.meals")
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
        #if os(iOS)
            XCTAssertTrue(
                revealFieldAboveKeyboard(name, scrollAnchor: quantity),
                "Could not scroll back to the name field.",
            )
        #endif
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
}
