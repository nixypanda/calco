import Foundation
import XCTest
#if os(macOS)
    import AppKit
#endif

// Critical native end-to-end acceptance journeys.
//
// The app under test is the real isolated Test app (dev.calco.CalCo.Test) on
// the native UX; only the network fixture is fake. The loopback fixture is
// NativeCompletionQAMockServer on 127.0.0.1:3932. No QA ownership flag is set:
// the native Diary is the unconditional production UX, and the CALCO_TEST
// fetch-completion marker is supplied by the Test build itself.
//
// Tests fail (never skip) when a journey's real UI or fixture fact is absent.
// There are no sleeps, no index-based AX assumptions, and no direct DB or
// private app routes — fixture state is read only through typed /__qa/state
// fields with URLSession, and every action goes through real accessibility
// controls. Bounded XCTest waits and predicates are used throughout.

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
        static let nativeMarker = "diary.screen.native"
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
        static let fetchCount = "diary.fetchCompletionCount"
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

        // Settings surface (11th test only; old cases keep their bodies).
        static let settingsSheet = "settings.sheet"
        static let settingsCalories = "settings.goals.calories"
        static let settingsProtein = "settings.goals.protein"
        static let settingsCarbs = "settings.goals.carbs"
        static let settingsFat = "settings.goals.fat"
        static let settingsSave = "settings.goals.save"
        static let settingsSaved = "settings.goals.saved"
        static let mutationNotice = "diary.mutationNotice"
        static let diaryTab = "app.tab.diary"

        // 12th test: meal-slot preference writeback (row-toggles + bounded scroll).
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

    /// Opt-in named screenshot attachments for visual QA. Enabled ONLY when the
    /// test process carries CALCO_VISUAL_QA=1; a no-op otherwise, so default
    /// acceptance runs are byte-for-byte unchanged. Every call site sits after
    /// an existing bounded wait/assertion, and `launchSignedIn()` has already
    /// dismissed the post-login "Save Password" sheet. The password login form
    /// and the API-key one-time-secret scene are never captured.
    private func captureVisual(_ name: String) {
        guard ProcessInfo.processInfo.environment["CALCO_VISUAL_QA"] == "1" else { return }
        #if os(macOS)
            // XCUIScreenshotProviding does not bypass occlusion: an unrelated front
            // window would be captured. Bound the WHOLE attempt to 5s. Pre-capture
            // require public frontmost/state plus a real, positive-frame app window;
            // post-capture require ONLY public frontmost/state because screenshot()
            // can transiently invalidate app.windows queries. Window isHittable is
            // event-synthesis readiness, not occlusion, so it is not a gate either.
            // These gates do NOT prove pixel content: final images need manual check.
            // No writes, TCC, window-closing, NSScreen guessing, or nested long waits.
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
                // The 1s XCTest expectation can miss an already-true predicate on
                // its first poll boundary. Evaluate synchronously first, then use
                // the same predicate in a bounded fallback — no widening or skip.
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
                // app.screenshot() can transiently invalidate app.windows queries.
                // Post-capture acceptance requires only public app frontmost/state.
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
                // Compact geometry/state diagnostic only: no window values/text,
                // credentials, images, or secret content.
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
            let attachment = XCTAttachment(screenshot: app.screenshot())
        #endif
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Opt-in Diary summary capture. `waitForSummary` reads AX values even when
    /// the summary is scrolled off, so visual QA first returns to the real top
    /// date control via the existing bounded hittable reveal, then requires the
    /// summary card to be geometrically inside the app viewport. The fetch
    /// counter is a 1x1 clear Text and `diary.summary.calories` is a non-hittable
    /// AX Group, so neither is ever used as a hittability sentinel.
    /// Default runs are an unconditional no-op — no scrolling, no attachment.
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

    /// SwiftUI can expose several identical AX `Other` aliases for one rendered
    /// overview row. Require every alias of the identifier to agree on both the
    /// label and the canonical frame, then use that single label — never a
    /// positional `first`/`firstMatch` pick.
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

    /// Opt-in dedicated-report capture. The report is a freshly pushed ScrollView,
    /// but bound its top coverage banner to the visible viewport so the image
    /// cannot show a stale low-scroll position. Default runs are a no-op.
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

    /// Semantic, typed fixture fields — never AX labels or grouped strings.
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
        /// Additive typed read of the existing `goal_calories` fixture field.
        /// It never replaces the canonical full-state comparison.
        let typedGoalCalories: Int?
        /// Opt-in diagnostic: present only after a reset with
        /// `track_nutrition_reads`. Never defaulted to an empty array.
        let nutritionDetailsRequestedDates: [String]?
        let mealCount: Int?
        let mealCreateCount: Int?
        let mealUpdateCount: Int?
        let mealDeleteCount: Int?
        /// Opt-in pull-refresh diagnostics: absent unless the fixture advertises
        /// `logs_get_hold` and the test arms the next today LOG GET.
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

    // MARK: - Lifecycle

    override func setUpWithError() throws {
        continueAfterFailure = false
        #if os(iOS)
            // Opt-in visual-QA orientation only. Unset means the simulator's
            // existing orientation is never touched; an unknown value is a hard
            // setup failure, never a silent fallback. Applied before the fixture
            // check and therefore before any app launch in the test body.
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

    // MARK: - Tests

    /// 1. Initial native render: marker + exact semantic summary values, macro
    /// targets, a fetch counter baseline (>= 1, not exactly 1), and the stable
    /// control identifiers.
    func testNativeDiaryInitialRenderExactSummaryAndControls() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")

        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.nativeMarker].exists,
            "The native screen marker is missing; the QA host is not active.",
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

        let baselineCount = try XCTUnwrap(fetchCount(), "The fetch counter marker is missing.")
        XCTAssertGreaterThanOrEqual(baselineCount, 1, "No initial fetch was counted.")

        for identifier in [
            Identifier.nativeMarker,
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
            Identifier.fetchCount,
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
            // Expanded contract on iOS only: a real UIRefreshControl drag parks the
            // authoritative today LOG GET on the fixture gate. The test name stays
            // unchanged to preserve the 21-selector runner contract.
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
            let preRefreshFetch = try XCTUnwrap(fetchCount(),
                                                "The authoritative fetch counter was not visible.")
            let calendarBefore = app.descendants(matching: .any)[Identifier.calendar].label
            XCTAssertTrue(isTodaySelected(), "Today was not selected before pull refresh.")
            XCTAssertTrue(waitForDiaryCounterVisible(),
                          "The summary/counter band was not visible before pull refresh.")
            XCTAssertTrue(app.descendants(matching: .any)[Identifier.calendar].isHittable,
                          "The top date control was not visible before pull refresh.")

            let arm = try mockRequest(
                method: "POST", path: "/__qa/logs-get/arm",
                json: ["log_date": refreshBaseline.today],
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
            defer {
                cancelLock.lock(); observerCancelled = true; cancelLock.unlock()
                if ownedLogsGetHold {
                    try? mockRequest(method: "POST", path: "/__qa/logs-get/release")
                    ownedLogsGetHold = false
                }
            }
            // NETWORK-ONLY observer starts before the gesture. XCTest gesture
            // synthesis keeps the test thread in app-idle waits longer than the
            // 15s fixture hold, so a same-thread fixture read is not a valid
            // pending proof. This poller never touches UI or XCTest APIs.
            DispatchQueue(label: "calco.refresh.fixture.observer").async {
                let deadline = Date().addingTimeInterval(14)
                while Date() < deadline {
                    cancelLock.lock(); let stop = observerCancelled; cancelLock.unlock()
                    if stop {
                        break
                    }
                    if let state = self.fixtureStateBackground(), parked(state) {
                        heldLock.lock(); observedHeld = state; heldLock.unlock()
                        proof.signal()
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                proof.signal()
            }

            // Anchor the public press-drag to the actually rendered, non-interactive
            // summary identifier's centre inside the real Diary scroll view, and
            // end at the live bottom safe area derived from the visible tab bar's
            // AX frame (never a hardcoded device height). Hold at the end so the
            // native refresh control can commit before release.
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
            // Only trust a tab-frame bottom when it is genuinely BELOW the anchor;
            // split-view/popover aliases can report a top or narrow frame. Native
            // pull needs a bounded point travel (~80pt), not a fraction of a tall
            // iPad screen; 120pt is conservative and device-scale invariant.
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
            // An uncommitted authoritative GET proves the adapter cannot complete
            // its authoritative fetch while held; do not run AX fetch/queries here.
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
                // The external runner captures the native pending pixels with
                // public `simctl io screenshot` while held, rechecks in-flight, and
                // releases. No XCTAttachment is fabricated from an expired state.
                XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short, condition: {
                    self.fixtureStateBackground()?.logsGetInFlight == 0
                }), "The external runner did not release the held logs GET.")
                if ownedLogsGetHold {
                    try? mockRequest(method: "POST", path: "/__qa/logs-get/release")
                    ownedLogsGetHold = false
                }
            } else {
                let release = try mockRequest(method: "POST", path: "/__qa/logs-get/release")
                XCTAssertEqual(release.status, 200, "The logs GET gate could not be released.")
                ownedLogsGetHold = false
            }
            XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label,
                           calendarBefore, "Pull refresh changed the selected day.")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.fetchCount() == preRefreshFetch + 1
            }, "The authoritative fetch did not complete exactly once after release.")
            let settled = try fixtureState()
            XCTAssertEqual(try XCTUnwrap(fetchCount()), preRefreshFetch + 1,
                           "The final fetch count is not exactly one above baseline.")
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
                           "Pull refresh changed logs after release.")
            XCTAssertTrue(app.descendants(matching: .any)[Identifier.calendar].isHittable,
                          "The stable top date control was not visible after refresh.")
        #endif
    }

    /// 5. Explicit submit of the two-item Breakfast review parks the batch POST
    /// on an opt-in fixture gate. The busy barrier is the fixture's in-flight
    /// counter plus disabled buttons — never a duration. Releasing the gate
    /// commits exactly two 100 kcal logs into Today and reconciles the summary.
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

    /// 6. One fail-once batch returns the API-mapped transient error and keeps
    /// the review (and both buttons) usable. No second POST happens without an
    /// explicit second tap; that second tap commits the same captured payload.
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

        // Assert immediately after the error state: no arbitrary wait window,
        // and no automatic second POST before the explicit retry below.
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

    /// 11. Settings goal writeback in the store-backed host. The fixture default
    /// stays 2000; only the typed calorie value becomes 2230, the exact value
    /// validated by macros 150/250/70. Today updates with no GET, no notice and
    /// no log write; the historical day keeps 2000, and returning to Today
    /// fetches the server's saved 2230 exactly once.
    func testNativeDiarySettingsGoalWritebackUpdatesTodayWithoutFetch() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.nativeMarker].exists,
            "The native screen marker is missing; the QA host is not active.",
        )
        let baselineCount = try XCTUnwrap(fetchCount(), "The fetch counter marker is missing.")
        XCTAssertGreaterThanOrEqual(baselineCount, 1, "No initial fetch was counted.")
        let stateBefore = try fixtureState()
        XCTAssertEqual(stateBefore.typedGoalCalories, 2000, "The fixture default goal must stay 2000.")

        // Large text can push the real Edit Goals control below the viewport.
        // Reveal it with the bounded diary scroll helper (upward content scroll
        // using the summary marker), then keep the original hittable tap gate.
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

        // Dismiss the settings surface itself, then require the Diary summary
        // (and its counter) to be visible before reading any counter value.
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
        let afterSaveCount = try requireVisibleFetchCount(
            "The fetch counter was not readable after the goal save.",
        )
        XCTAssertEqual(afterSaveCount, baselineCount, "The local goal save must not fetch.")
        let stateAfterSave = try fixtureState()
        XCTAssertEqual(stateAfterSave.typedGoalCalories, 2230)
        XCTAssertEqual(stateAfterSave.logCount, stateBefore.logCount, "Goal save appended logs.")
        XCTAssertEqual(
            stateAfterSave.logPostAttempts, stateBefore.logPostAttempts,
            "Goal save posted logs.",
        )

        // Historical day keeps its own 2000 goal; one real read is added.
        let beforePrevious = try requireVisibleFetchCount(
            "The fetch counter was not readable before Previous Day.",
        )
        XCTAssertTrue(revealDiaryTopControl(Identifier.previousDay),
                      "Previous Day was not revealed by bounded diary scrolling.")
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForFetchCount(greaterThan: beforePrevious),
            "Previous Day did not complete a real fetch.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not keep its 2000 goal.",
        )
        captureVisual("diary-history-goal-2000")
        // Separate baseline captured AFTER the previous-day read, so the next
        // day's single read is measured exactly (+1), not against the launch.
        let counterAfterPrevious = try requireVisibleFetchCount(
            "The fetch counter was not readable on the historical day.",
        )
        XCTAssertTrue(tap(Identifier.nextDay), "Next Day is not reachable.")
        XCTAssertTrue(
            waitForFetchCount(greaterThan: counterAfterPrevious),
            "Next Day did not complete a real fetch.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2230, goal: 2230),
            "Returning to Today did not show the saved 2230 goal.",
        )
        captureVisual("diary-today-goal-2230")
        let counterAfterNext = try requireVisibleFetchCount(
            "The fetch counter was not readable after Next Day.",
        )
        XCTAssertEqual(counterAfterNext, counterAfterPrevious + 1, "Next Day added more than one read.")
    }

    /// 12. Settings preference writeback in the store-backed host. Preferences
    /// are global/date-free: disabling two slots while a historical day is
    /// visible keeps that day's logged rows (native parity) with no refetch,
    /// while the disabled *empty* sections stay hidden on Today after exactly
    /// one legitimate GET. Persistence is proved by reopening Settings (a real
    /// GET), never by a QA state field.
    func testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections() throws {
        try resetFixture()
        let initial = try fixtureState()
        XCTAssertEqual(initial.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(initial.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.nativeMarker].exists,
            "The native screen marker is missing; the QA host is not active.",
        )

        // Historical day with the fixture's exact 800/1200/2000 summary.
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not settle at 800/1200/2000.",
        )

        // Macro mode is a global UI setting; switch to Percent here and require
        // it to survive both the save and the later date change.
        let macroMenu = app.descendants(matching: .any)[Identifier.macroMode]
        XCTAssertTrue(macroMenu.waitForExistence(timeout: Timeout.normal), "Macro menu is missing.")
        macroMenu.tap()
        XCTAssertTrue(selectMenuOption("Percent"), "The Percent option was not selectable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { self.assertMacroModePercent() },
            "Macro mode did not switch to Percent.",
        )

        // Capture the visible counter BEFORE opening settings. A nil read is a
        // hard failure, never a fabricated sentinel.
        guard let baselineCount = fetchCount(), baselineCount >= 0 else {
            XCTFail("The diary fetch counter was not readable before Settings.")
            return
        }

        // Open the real settings surface through the diary's Manage Slots route.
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

        // Disable breakfast and lunch; leave dinner, snack and late-night on.
        setSlotToggle(Identifier.settingsBreakfast, on: false)
        setSlotToggle(Identifier.settingsLunch, on: false)
        setSlotToggle(Identifier.settingsDinner, on: true)
        setSlotToggle(Identifier.settingsSnack, on: true)
        setSlotToggle(Identifier.settingsLateNightSnack, on: true)
        captureVisual("settings-meal-slots")

        // Save preferences independently of goal validation: the 2000 goal is
        // untouched and no macro field is edited.
        let save = app.buttons[Identifier.settingsSlotsSave]
        XCTAssertTrue(save.waitForExistence(timeout: Timeout.normal), "settings.slots.save is missing.")
        XCTAssertTrue(save.isEnabled, "Save is disabled for a valid preference draft.")
        save.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.settingsSlotsSaved]
                .waitForExistence(timeout: Timeout.long),
            "The preferences save barrier never settled.",
        )

        // Return through the real Diary tab (there is no fabricated Cancel).
        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
            },
            "settings.sheet was not dismissed.",
        )

        // History is unchanged: same summary/date, all eight log rows, and the
        // logged breakfast section still renders with its Add Food control.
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
        let afterSaveCount = try requireVisibleFetchCount(
            "The fetch counter was not readable after the save.",
        )
        XCTAssertEqual(afterSaveCount, baselineCount, "The save must not issue a diary GET.")
        XCTAssertEqual(
            collectHistoricalLogIDs(), Set(Identifier.historicalLogIDs),
            "The historical log rows were not all retained.",
        )
        // Start at the summary after collecting all rows, then visit both
        // disabled-but-logged slots in their rendered order. Latest buttons
        // belong only to empty sections; retained log rows prove these sections.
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

        // Navigate to Today: one legitimate GET, measured as an exact +1.
        XCTAssertTrue(revealDiaryTopControl(Identifier.nextDay), "Next Day could not be revealed.")
        XCTAssertTrue(tap(Identifier.nextDay), "Next Day is not reachable.")
        XCTAssertTrue(
            waitForFetchCount(greaterThan: afterSaveCount),
            "Today did not complete a real fetch.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 0, remaining: 2000, goal: 2000),
            "Today did not settle at 0/2000/2000.",
        )
        let todayCount = try requireVisibleFetchCount("Today's fetch counter was not readable.")
        XCTAssertEqual(todayCount, afterSaveCount + 1, "Today added more than one read.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) { self.assertMacroModePercent() },
            "Macro mode did not survive on Today.",
        )
        XCTAssertFalse(
            app.descendants(matching: .any)[Identifier.mutationNotice].exists,
            "A date change must not show a mutation notice.",
        )
        // Disabled *empty* sections are not rendered; an enabled section still
        // is. The bounded absence check runs on the loaded viewport.
        XCTAssertTrue(
            assertDisabledEmptySectionsAbsentOnToday(),
            "A disabled empty breakfast/lunch section was rendered on Today.",
        )
        captureVisual("diary-today-slots-hidden")

        // Persistence is proved by reopening Settings (a real GET), not by a
        // QA state field.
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

        // Returning to Diary performs no additional diary GET.
        XCTAssertTrue(tap(Identifier.diaryTab), "The Diary destination is not reachable.")
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                !self.app.descendants(matching: .any)[Identifier.settingsSheet].exists
            },
            "settings.sheet was not dismissed after the persistence check.",
        )
        let afterReturn = try requireVisibleFetchCount("The counter was not readable after return.")
        XCTAssertEqual(afterReturn, todayCount, "Returning from Settings fetched the diary.")

        // No log write and no fake cache row: the fixture log set is byte-equal.
        let final = try fixtureState()
        XCTAssertEqual(final.logCount, initial.logCount)
        XCTAssertEqual(final.logPostAttempts, initial.logPostAttempts)
        XCTAssertEqual(final.logs.map(\.id), initial.logs.map(\.id))
    }

    // MARK: - App launch / sign-in

    /// Derives the historical day from the fixture's stable `today` field when
    /// it is published, so a reset at local midnight cannot race the wall clock.
    /// Older fixtures that omit the field keep the previous wall-date fallback.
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

    /// Brings the diary summary counter back into view with bounded swipes and
    /// an explicit AX existence check — no sleep, no time-based polling. Used
    /// only by journey 8, immediately before its pre/post-write reads.
    private func waitForDiaryCounterVisible() -> Bool {
        let marker = app.descendants(matching: .any)[Identifier.fetchCount]
        if marker.exists, marker.frame.width > 0, marker.frame.height > 0 {
            return true
        }
        guard let container = scrollContainer(marker: Identifier.calories) else {
            return marker.waitForExistence(timeout: Timeout.normal)
        }
        for _ in 0 ..< 8 {
            container.swipeDown()
            if marker.exists, marker.frame.width > 0, marker.frame.height > 0 {
                return true
            }
        }
        return marker.waitForExistence(timeout: Timeout.normal)
    }

    /// 8. Historical-day Add Food routes the captured date through the legacy
    /// logging seam into the existing Search recents quick-add control. One
    /// chip tap is one POST on that captured day; returning to Diary shows the
    /// new row and exactly one authoritative read after the write (Search's
    /// diaryChanged delegate must not trigger a second refresh).
    func testNativeDiaryAddFoodQuickAddReturnsToHistoricalDayWithOneWriteAndRead() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")

        let beforePrevious = fetchCount() ?? -1
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForFetchCount(greaterThan: beforePrevious),
            "Previous Day did not complete a real fetch.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not settle at 800 logged / 1200 remaining.",
        )

        // Capture the pre-write counter HERE, while the Diary summary is still
        // on screen. It is absent once Add Food scrolls/navigates to Search, so
        // a later `fetchCount() ?? -1` would fabricate a baseline of -1.
        guard waitForDiaryCounterVisible(),
              let prewriteCount = fetchCount()
        else {
            XCTFail("The diary fetch counter was not readable before Add Food")
            return
        }
        XCTAssertGreaterThanOrEqual(prewriteCount, 1, "No settled fetch before the write")
        XCTAssertGreaterThan(prewriteCount, beforePrevious, "The historical fetch had not settled")

        let historicalDate = historicalDayDate(fromFixtureToday: baseline.today)
        let historicalDay = Self.isoDay(historicalDate)

        // Add Food pushes the shared Search screen with the captured historical
        // date and Breakfast slot, not the live tab's navigation state.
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
        // Mirrors the app's own `LocalDiaryDate.diaryDisplayTitle()` used by
        // `FoodSearch.Content.contextSubtitle`: a gregorian calendar formatted
        // with wide weekday, wide month, default day and the current locale.
        // That contract renders e.g. "Wednesday, 25 November · Breakfast";
        // a fixed `EEEE, MMMM d` formatter reverses day/month for this locale.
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

        // Return through the system Back affordance, selected by its semantic
        // label rather than an AX index/order assumption.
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
        XCTAssertTrue(
            waitForDiaryCounterVisible(),
            "The diary fetch counter was not readable after returning from Search",
        )
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.long) {
                guard let count = self.fetchCount() else { return false }
                return count == prewriteCount + 1
            },
            "The post-write read did not settle at exactly one above the pre-write count",
        )
        guard let postwriteCount = fetchCount() else {
            XCTFail("The diary fetch counter vanished after the write")
            return
        }
        XCTAssertEqual(
            postwriteCount, prewriteCount + 1,
            "The store-backed owner must issue exactly one read after the write.",
        )
    }

    /// 9. Store-backed editor saves a row created by the accepted historical
    /// quick-add path. The fresh row is absent from the stale legacy VM but is
    /// resolved from the TCA owner; the authoritative PUT is applied with the
    /// same server ID and one visible read, and the notice carries that row's
    /// own title. The counter delta is measured from the visible pre-save read.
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

        // Capture the visible counter after the quick-add read settled, while
        // the summary is still on screen and BEFORE the editor opens.
        guard waitForDiaryCounterVisible(), let preSaveCount = fetchCount() else {
            XCTFail("The diary fetch counter was not readable before the editor")
            return
        }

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

        // Native nav-bar Save and the bottom action-bar Save share the
        // identifier; require one visible, enabled Button leaf with a Save
        // label and tap that exact leaf through the existing unique-leaf
        // helper (which fails if two real interactive leaves exist).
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

        // The same server ID now carries 200 kcal: 8 historical rows x 100 +
        // 200 = 1000 logged, 1000 remaining. No second POST is expected.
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

        // Bring the summary/notice band back into the rendered AX tree before
        // reading either the notice or the counter.
        XCTAssertTrue(
            waitForDiaryCounterVisible(),
            "The summary/notice band did not return into view after Save.",
        )
        assertNotice(message: "Food saved", title: "Native QA Apple")

        // The counter view is scrolled back into view and read with a hard
        // guard — no sentinel fallback — then compared to the pre-save read.
        guard waitForDiaryCounterVisible(), let postSaveCount = fetchCount() else {
            XCTFail("The diary fetch counter was not readable after the save")
            return
        }
        XCTAssertEqual(
            postSaveCount, preSaveCount + 1,
            "The store-backed editor must issue exactly one visible read after Save.",
        )
    }

    /// 10. Store-backed editor deletes an existing historical row. The actual
    /// destructive confirmation is used, the tombstone survives the follow-up
    /// read, and exactly one read is counted from the visible pre-editor value.
    func testNativeDiaryEditorDeleteHistoricalRowAppliesOnce() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn(), "The QA-gated native diary did not load.")
        let seed = try fixtureState()
        XCTAssertEqual(seed.logCount, 8, "Unexpected fixture log baseline.")
        XCTAssertEqual(seed.logPostAttempts, 0, "The fixture already saw a log write.")

        guard let beforePrevious = fetchCount() else {
            XCTFail("The initial fetch counter is missing.")
            return
        }
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForFetchCount(greaterThan: beforePrevious),
            "Previous Day did not complete a real fetch.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not settle at 800 / 1200 / 2000.",
        )

        guard waitForDiaryCounterVisible(), let preDeleteCount = fetchCount() else {
            XCTFail("The diary fetch counter was not readable before the editor")
            return
        }

        let rowID = "diary.log.hist-log-001"
        guard scrollToElement(
            rowID, marker: Identifier.calories, direction: .upward,
        ) != nil else {
            XCTFail("The historical row hist-log-001 is not visible.")
            return
        }
        app.descendants(matching: .any)[rowID].tap()

        // Editor-open barrier: the amount field is present with the historical
        // row's unchanged 100 before any scroll. Never mutate it for Delete.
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

        // Capture the UNIQUE editor CollectionView while its amount/header
        // marker is still on screen — never the diary summary's scroll
        // container and never a global "first pane" fallback.
        guard let editorList = editorCollectionView() else {
            XCTFail("The editor CollectionView is not uniquely reachable; cannot reveal Delete.")
            return
        }
        // Bounded reveal INSIDE the captured editor list only.
        guard let delete = revealEditorDeleteButton(in: editorList) else {
            XCTFail("The typed editor Delete button did not become present and hittable.")
            return
        }
        XCTAssertEqual(
            delete.label, "Delete Food",
            "The editor Delete button label is not the exact English Delete Food string.",
        )
        delete.tap()

        // The confirmation Sheet exposes two NESTED Buttons sharing the
        // `diary.editor.delete.confirm` id and "Delete" label. Select the
        // UNIQUE innermost leaf (no descendant Button with the same id) inside
        // the actual sheet — never a blind firstMatch/index pick, and never the
        // pre-confirmation Delete Food button or the Cancel action.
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
            waitForDiaryCounterVisible(),
            "The summary/notice band did not return into view after Delete.",
        )
        assertNotice(message: "Food deleted", title: "Historical Oats")

        guard waitForDiaryCounterVisible(), let postDeleteCount = fetchCount() else {
            XCTFail("The diary fetch counter was not readable after the delete")
            return
        }
        XCTAssertEqual(
            postDeleteCount, preDeleteCount + 1,
            "The store-backed editor must issue exactly one visible read after Delete.",
        )
    }

    /// Reuses the accepted historical quick-add journey to create one fresh
    /// row and return to the diary. Kept as a helper so tests 9 and 8 share the
    /// same canonical AX path without changing test 8's body.
    private func quickAddHistoricalBreakfastApple(baseline: FixtureState) throws -> FixtureLog {
        guard let beforePrevious = fetchCount() else {
            throw HarnessError(description: "The initial fetch counter is missing.")
        }
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(
            waitForFetchCount(greaterThan: beforePrevious),
            "Previous Day did not complete a real fetch.",
        )
        XCTAssertTrue(
            waitForSummary(logged: 800, remaining: 1200, goal: 2000),
            "The historical day did not settle at 800 / 1200 / 2000.",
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

    /// One native replacement path for every numeric text field. iOS clears by
    /// the ACTUAL rendered value length (localized separators/signs included)
    /// and requires the empty/placeholder state before typing; macOS uses
    /// hardware ⌘A. Callers keep their exact persisted-value assertions.
    private func replaceFieldText(_ field: XCUIElement, with value: String) -> Bool {
        #if os(iOS)
            field.tap()
            guard let rendered = field.value as? String else { return false }
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,
                                  count: rendered.count))
            let cleared = field.value as? String ?? ""
            guard cleared.isEmpty || cleared == field.placeholderValue else { return false }
        #else
            field.click()
            field.typeKey("a", modifierFlags: .command)
        #endif
        field.typeText(value)
        return (field.value as? String ?? "") == value
    }

    /// Replaces the numeric editor amount via the field's AX label using the
    /// shared native clear-and-type path.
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

    /// Captures the UNIQUE editor CollectionView by its editor-specific marker
    /// while that marker is still on screen — never the diary summary's scroll
    /// container and never a global "first pane" fallback. A non-unique or
    /// absent marker yields nil so the caller fails fast.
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

    /// Reveals the editor's Delete Food row by swiping INSIDE the captured
    /// editor list only, bounded to 8 swipes, until the typed Delete button is
    /// both present and hittable. The diary summary scroll container is never
    /// touched; no arbitrary "any container" fallback is used.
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

    /// Selects the UNIQUE innermost destructive confirm Button of the actual
    /// confirmation Sheet. SwiftUI renders two nested Buttons sharing the
    /// `diary.editor.delete.confirm` id and "Delete" label; only the leaf with
    /// no same-id descendant Button is the actionable one. The sheet container
    /// is waited for first; candidates are filtered structurally by descendants
    /// (never by AX order/index), and `.first` is used only after a count==1
    /// uniqueness guard. No role/order inference and no tap of the Cancel or
    /// pre-confirmation Delete Food button (both have different identifiers).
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

    /// Asserts a mutation notice against the ACTUAL exported AX hierarchy: the
    /// message is the unique typed StaticText carrying `diary.mutationNotice`
    /// (the Image sibling shares the ID, so an untyped `.any` query is
    /// ambiguous), and the title is the parent Other's AX value, selected by a
    /// containing/matching query — never a broad title match that could hit a
    /// log row. Polling happens only in waitUntil; every check is an XCT assert.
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
        // iOS raises the system "Save Password?" sheet AFTER credential submit.
        // The shared helper only dismisses it before login, so do the bounded
        // semantic Not Now query here (never Save) before any Diary interaction.
        CalCoE2E.dismissSavePasswordPromptWhenPresent(in: app, timeout: Timeout.short)
        guard CalCoE2E.waitForLoadedDiary(in: app, timeout: Timeout.long) else {
            XCTFail(
                "Fixture sign-in did not reach the diary. \(app.debugDescription)",
            )
            return false
        }
        // A late-arriving sheet can overlay the loaded Diary; dismiss it with
        // the shared immediate query, then require its absence as a hard gate.
        CalCoE2E.dismissSavePasswordPrompt(in: app)
        guard app.descendants(matching: .any)[Identifier.nativeMarker]
            .waitForExistence(timeout: Timeout.normal)
        else {
            XCTFail("The native diary marker is absent on the production UX.")
            return false
        }
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.buttons["Not Now"].exists
            },
            "The Save Password sheet still covers the Diary after Not Now.",
        )
        guard waitForFetchCount(atLeast: 1) else {
            XCTFail("The diary never completed its initial fixture fetch.")
            return false
        }
        return true
    }

    /// The fixture password is a published nonsecret value. Direct typing keeps
    /// this harness free of the simulator paste-permission skip path.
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
            // macOS has no touch events: activate the app and use the native click
            // so the hardware keyboard targets this field, then prove the value.
            app.activate()
            username.click()
        #endif
        // The login form may be prefilled with the saved username. Clear it so
        // the fixture account is exactly what gets submitted.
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
        // The form may be prefilled with the saved password. Clear it before
        // typing the fixture credential.
        password.typeKey("a", modifierFlags: .command)
        password.typeKey(XCUIKeyboardKey.delete.rawValue, modifierFlags: [])
        // iPadOS can use a hardware/keyboard-less external input path where no
        // on-screen keyboard is ever exposed. Do not gate on its appearance:
        // the exact username value above, the non-empty secure field below, and
        // the loaded-diary postcondition in launchSignedIn prove the login.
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
            // macOS uses a hardware keyboard: prove the real screen postcondition
            // instead of an on-screen keyboard that can never exist there.
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
                !self.app.textFields["auth.login.username"].isHittable
                    || self.app.descendants(matching: .any)[Identifier.nativeMarker].exists
            }, "Hardware-keyboard fixture login did not leave the login form.")
        #endif
    }

    // MARK: - Stable AX readers

    private func tap(_ identifier: String) -> Bool {
        let matches = app.descendants(matching: .any).matching(identifier: identifier)
            .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        // SwiftUI can expose a parent and a nested leaf with the same identifier.
        // Prefer the innermost actionable leaf; fall back to the first hittable
        // match only when no single leaf is present.
        let leaves = matches.filter { element in
            element.descendants(matching: .any).matching(identifier: identifier).count == 0
        }
        let pool = leaves.isEmpty ? matches : leaves
        guard let element = pool.first else { return false }
        element.tap()
        return true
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
            // SwiftUI on macOS can expose the rendered string as AX `value`
            // with an empty `label`; use the same label-or-value pattern as
            // the remaining node and macro readers.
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

    /// Strip locale grouping separators, then parse the exact integer value.
    /// Only digits and grouping separators are accepted; decimals and values
    /// with surrounding words are rejected so exact boundaries are retained.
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

    private func fetchCount() -> Int? {
        let marker = app.descendants(matching: .any)[Identifier.fetchCount]
        guard marker.exists else { return nil }
        let raw = ((marker.value as? String) ?? marker.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(raw)
    }

    private func waitForFetchCount(atLeast minimum: Int) -> Bool {
        CalCoE2E.waitUntil(timeout: Timeout.long) { (self.fetchCount() ?? -1) >= minimum }
    }

    private func waitForFetchCount(greaterThan previous: Int) -> Bool {
        CalCoE2E.waitUntil(timeout: Timeout.long) { (self.fetchCount() ?? -1) > previous }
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

    // MARK: - Write helpers (explicit barriers, typed fixture state)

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

    /// The busy barrier is explicit state, never a sleep or duration guess.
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
        // SwiftUI propagates the error ID to both an Image and a StaticText.
        // Query the text type only and require exactly one match before read.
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
        // Baseline fixture IDs: len(state.logs)+index+1 is evaluated after each
        // append, so two items on an 8-log seed are batch-log-9 and batch-log-11.
        let expectedIDs = ["batch-log-9", "batch-log-11"]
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

    // MARK: - Bounded scroll (no combined-text equality over the whole screen)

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

    /// Replaces a settings goal field with an exact typed value after bounded
    /// reveal, using the shared native clear-and-type path.
    private func replaceGoalField(_ identifier: String, with value: String) -> Bool {
        // The goal field can exist but be clipped by an enlarged settings form.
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

    /// Counter reads come only from the visible Diary summary marker. A hidden
    /// surface is never reported as a fabricated sentinel.
    private func requireVisibleFetchCount(_ message: String) throws -> Int {
        guard waitForDiaryCounterVisible(), let count = fetchCount(), count >= 0 else {
            throw HarnessError(description: message)
        }
        return count
    }

    // MARK: - Settings meal-slot helpers (12th test only)

    /// An off-screen AX node may still have a nonzero frame. Scroll only until
    /// the actual top-of-diary control is hittable; never overscroll a visible
    /// control and accidentally trigger pull-to-refresh.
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

    /// The settings Form is a collection/table/scroll view carrying both the
    /// goal fields and the meal-slot rows. Bounded scrolls stay inside it.
    private func settingsForm() -> XCUIElement? {
        let candidates = app.collectionViews.allElementsBoundByIndex
            + app.tables.allElementsBoundByIndex
            + app.scrollViews.allElementsBoundByIndex
        return candidates.first { container in
            container.descendants(matching: .any)[Identifier.settingsCalories].exists
                || container.descendants(matching: .any)[Identifier.settingsBreakfast].exists
        }
    }

    /// SwiftUI can expose both the Form row and an inherited child under the
    /// same identifier. The row is the element carrying a boolean value; a
    /// scoped identifier predicate keeps this out of label-based heuristics.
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

    /// The floating tab-bar material can cover a row that AX still reports
    /// hittable. Derive its top from public tab-bar/tab-button AX frames and
    /// ignore whole-screen aliases; fall back to a conservative bottom reserve.
    /// iPad exposes each floating tab as several AX aliases with the same
    /// identifier and physical frame but different element types. Canonicalize
    /// by (frame, label), then prefer the semantic Button leaf in that one
    /// physical group. Never query `.frame` on an ambiguous single-match query.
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

    /// The row and the Switch can share an identifier. Read and tap the single
    /// innermost Switch leaf so value and interaction refer to the same control.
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

    private func slotToggleIsOn(_ identifier: String) -> Bool? {
        guard let toggle = uniqueSettingsSwitch(identifier) else { return nil }
        return slotToggleValue(toggle)
    }

    private func setSlotToggle(_ identifier: String, on desired: Bool) {
        guard let toggle = uniqueSettingsSwitch(identifier) else {
            XCTFail("The unique native switch \(identifier) is not reachable.")
            return
        }
        XCTAssertTrue(toggle.isEnabled, "The settings switch \(identifier) is disabled.")
        guard let current = slotToggleValue(toggle) else {
            XCTFail("The settings switch \(identifier) has no readable boolean value.")
            return
        }
        if current != desired {
            // The AX Switch identifier spans the whole Form row; pixel evidence
            // shows the native track centred ~34pt in from its trailing edge.
            // Derive the point from THIS row's real frame (never a normalized
            // 0.9 that drifts on wider devices), and clamp for a genuinely
            // small native Switch (inset <= half the row width).
            let frame = toggle.frame
            guard frame.width > 0, frame.height > 0 else {
                XCTFail("The native switch \(identifier) has no rendered frame.")
                return
            }
            let children = toggle.descendants(matching: .any)
                .matching(identifier: identifier).allElementsBoundByIndex.filter {
                    $0.exists && $0.frame.width > 0 && $0.frame.height > 0
                        && $0.frame.width < frame.width * 0.8
                }
            let target = children.count == 1 ? children[0] : toggle
            let targetFrame = target.frame
            let horizontalOffset: CGFloat
            if children.count == 1 {
                horizontalOffset = 0.5
            } else {
                let inset = min(34, frame.width / 2)
                horizontalOffset = max(0, min(1, (frame.width - inset) / frame.width))
            }
            let point = children.count == 1
                ? CGPoint(x: targetFrame.midX, y: targetFrame.midY)
                : CGPoint(x: frame.maxX - min(34, frame.width / 2), y: frame.midY)
            let barTop = settingsBarTop()
            guard app.frame.contains(point), point.y <= barTop - 8, target.isHittable else {
                XCTFail("The native switch point for \(identifier) is not reachable above the tab bar: "
                    + "point=\(point), barTop=\(barTop).")
                return
            }
            target.coordinate(withNormalizedOffset: CGVector(dx: horizontalOffset, dy: 0.5)).tap()
        }
        XCTAssertTrue(
            CalCoE2E.waitUntil(timeout: Timeout.normal) {
                self.slotToggleIsOn(identifier) == desired
            },
            "The settings row \(identifier) did not reach \(desired).",
        )
    }

    /// Percent is a global UI setting; both the menu label and the macro rows
    /// must agree, on either date.
    private func assertMacroModePercent() -> Bool {
        _ = waitForDiaryCounterVisible()
        let menu = app.descendants(matching: .any)[Identifier.macroMode]
        guard menu.exists, menu.label.localizedCaseInsensitiveContains("Percent") else {
            return false
        }
        for identifier in [Identifier.protein, Identifier.carbs, Identifier.fat] {
            guard let label = readMacroLabel(identifier), label.contains("%") else { return false }
        }
        return true
    }

    /// Inspect successive materialized viewports from the summary to the last
    /// slot. Every enabled slot must be reachable, and neither disabled slot
    /// may expose its Add Food or latest control anywhere along that traversal.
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

    // MARK: - Loopback fixture helpers (small, scoped clones)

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

    /// Mandatory capabilities: a missing opt-in is a hard failure, never a skip.
    /// The current fixture advertises both names, so no capability is inferred
    /// from a response shape.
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

    /// Mandatory for the native pull-refresh proof: a missing opt-in is a hard
    /// failure, never a skip or a fake "one GET" pass.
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

    /// Default arguments reproduce the historical reset body exactly; write
    /// tests opt in explicitly. `ownedBatchHold` is armed only for a held test.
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
        // The preexisting three fields keep their original JSONSerialization
        // source; the additive fields are decoded only when advertised.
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

    /// Network-only fixture read for a background observer. No XCTest APIs and
    /// no UI queries are used off the main thread.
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

    // MARK: - External mutation fanout journeys (13–15)

    private struct FanoutBaseline {
        let state: FixtureState
        let day: String
        let calendarLabel: String
        let fetches: Int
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

        // The existing fixture previews 200 kcal, but its generic POST handler
        // authoritatively persists 100 kcal for this default 100 g quantity.
        // Do not conflate the preview with the returned server log nutrition.
        let nutrients = [("Calories", "200.00", "kcal"), ("Protein", "2.00", "g"),
                         ("Carbohydrates", "40.00", "g"), ("Fat", "1.00", "g")]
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
        // Successful logging dismisses only the task sheet. Close belongs to
        // the Meals list root, so first leave the recipe via its semantic Back.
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

    /// Library's current UI manages food metadata; it has no logging entry.
    /// A genuine manual create must therefore leave the Diary owner untouched.
    /// This is not GUI evidence for the separate Library logging callback.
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
            field.tap()
            let oldValue = try XCTUnwrap(field.value as? String)
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: oldValue.count) + value)
            XCTAssertEqual(field.value as? String, value, "Manual Library nutrient \(code) was not retained.")
            try dismissFanoutLibraryKeyboard()
        }
        XCTAssertEqual(try fixtureState().canonical, baseline.state.canonical,
                       "Editing metadata must not persist anything before Save.")
        XCTAssertEqual(try fanoutLibraryCounters(), counters, "The unsaved editor wrote custom-food metadata.")
        try tapFanoutButton("library.editor.save")
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.row."))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            rows.count == 1 && rows.element.exists
                && rows.element.label.contains("Historical metadata food")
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

    /// Establish a nondefault global macro mode and persisted slot preference
    /// before measuring the mutation. No Settings save is a log write.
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
        let fetches = try requireVisibleFetchCount("Missing pre-mutation Diary fetch count.")
        let state = try fixtureState()
        XCTAssertEqual(state.logCount, 8)
        XCTAssertEqual(state.logs.count, 8)
        XCTAssertEqual(state.logPostAttempts, 0)
        XCTAssertEqual(state.typedGoalCalories, 2000)
        let day = Self.isoDay(historicalDayDate(fromFixtureToday: state.today))
        XCTAssertTrue(state.logs.allSatisfy { $0.date == day })
        let calendarLabel = app.descendants(matching: .any)[Identifier.calendar].label
        XCTAssertFalse(calendarLabel.isEmpty)
        XCTAssertFalse(isTodaySelected())
        return FanoutBaseline(state: state, day: day, calendarLabel: calendarLabel, fetches: fetches)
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
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.nativeMarker]
            .waitForExistence(timeout: Timeout.long))
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar))
        XCTAssertTrue(waitForSummary(logged: 800 + addedCalories,
                                     remaining: 1200 - addedCalories, goal: 2000))
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, baseline.calendarLabel)
        XCTAssertTrue(assertMacroModePercent(), "The mutation reset Percent macro mode.")
        let count = try requireVisibleFetchCount("Missing post-mutation Diary fetch count.")
        XCTAssertEqual(count, baseline.fetches + 1, "External mutation must refresh Diary exactly once.")
        let after = try fixtureState()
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
                                          expectedFetches: baseline.fetches + 1, state: after)
    }

    private func assertHistoricalMetadataUnchanged(_ baseline: FanoutBaseline) throws {
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.nativeMarker]
            .waitForExistence(timeout: Timeout.long), "Metadata Save did not return to the QA Diary.")
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar), "Historical calendar is unreachable.")
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000),
                      "Metadata Save changed the historical 800/1200/2000 summary.")
        XCTAssertEqual(app.descendants(matching: .any)[Identifier.calendar].label, baseline.calendarLabel,
                       "Metadata Save changed the selected historical date.")
        XCTAssertTrue(assertMacroModePercent(), "Metadata Save reset Percent mode.")
        XCTAssertEqual(try requireVisibleFetchCount("Missing metadata return fetch count."), baseline.fetches,
                       "A metadata-only Save must not refresh Diary.")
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
                                          expectedFetches: baseline.fetches, state: after)
    }

    private func assertFanoutSettingsPreserved(
        _ baseline: FanoutBaseline, addedCalories: Int, expectedFetches: Int, state: FixtureState,
    ) throws {
        XCTAssertTrue(revealDiaryTopControl(Identifier.manageSlots))
        XCTAssertTrue(tap(Identifier.manageSlots))
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.settingsSheet]
            .waitForExistence(timeout: Timeout.normal))
        // Settings retains its previous scroll position near meal slots. Each
        // goal must be materialized before reading its exact value; nil is not
        // an acceptable substitute for a preserved goal.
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
        XCTAssertEqual(try requireVisibleFetchCount("Missing final Diary fetch count."), expectedFetches,
                       "Inspecting persisted Settings changed the expected Diary fetch count.")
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

    /// The fixture's code `g` is displayed as the exact name `Gram`. Both
    /// FoodDetailView and shared FoodLogForm render Text(unit.name), tagged by
    /// unit.code. Select the real menu option, then verify its semantic token;
    /// the authoritative POST unit is still asserted as exactly `g` separately.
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
                // iPad can expose the Done accessory with a real on-screen frame yet
                // not hittable behind the popover dismiss region. Use it when it is
                // genuinely actionable; otherwise leave focus alone. Callers prove
                // exact field values and the Save/counter postconditions, so this
                // helper is not a domain gate.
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
            // macOS has a hardware keyboard and no keyboard-toolbar Done accessory.
            // Assert the platform truth; callers still prove exact field values.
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

    // MARK: - Opt-in latest-slot 401 diagnostics (new case only)

    /// Strict decoder for the opt-in diagnostic fields. Every field is
    /// required: an older or non-opted-in fixture must fail, never default.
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
        /// Full fixture state with EXACTLY the three new diagnostic fields
        /// removed. Scoped to this new case only; the historical
        /// `fixtureState().canonical` comparator is untouched.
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

    /// Required capability is a hard failure: no XCTSkip, no optional-false
    /// fallback. The capability is advertised statically by the fixture.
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
        // Pull-refresh read diagnostics are not domain state; legitimate GETs
        // change them between samples.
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

    /// Default macro mode is Grams with the fixture's exact 150/250/70 targets.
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

    /// Default goal and all five enabled slots through the real Settings
    /// surface, dismissed without saving anything.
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
        // Bounded-reveal EACH goal immediately before its exact value read;
        // no offscreen assumption is permitted for any field.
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
            app.descendants(matching: .any)[Identifier.nativeMarker]
                .waitForExistence(timeout: Timeout.normal),
            "The native Diary did not return after Settings.",
        )
    }

    /// 16. An empty-Today, user-initiated Latest Breakfast read returns 401,
    /// consumes the armed fault exactly once without retry, then an explicit
    /// same-account real UI relogin restores the diary. Domain, goal,
    /// preferences, and the eight historical logs stay unchanged; the only
    /// delta is the opt-in diagnostic counters.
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
            app.descendants(matching: .any)[Identifier.nativeMarker].exists,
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
        XCTAssertFalse(app.descendants(matching: .any)[Identifier.nativeMarker].exists,
                       "The native diary survived the expired session.")

        // Existing keyboard-aware sequence: prefers auth.login.keyboard.submit
        // when present, otherwise the durable auth.login.submit button.
        try signInFixture()
        CalCoE2E.dismissSavePasswordPromptWhenPresent(in: app, timeout: Timeout.short)
        XCTAssertTrue(CalCoE2E.waitForLoadedDiary(in: app, timeout: Timeout.long),
                      "Same-account relogin did not reach the diary.")
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.nativeMarker]
                .waitForExistence(timeout: Timeout.normal),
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

    // MARK: - Library creation, assistant review, discoverability, secret safety

    /// A library food and both assistant drafts are previews until the user
    /// confirms: accepting a draft writes neither a food nor a log, and only
    /// the explicit Save / Log food control issues the single authoritative POST.
    func testLibraryManualAndAssistantCreationRequireExplicitConfirm() throws {
        // Disabled gate first: no draft-send control may be exposed.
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

        // Manual creation: nothing is written before Save.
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
        // Old create UX required the four nutrients; a name alone was rejected.
        // Enter real values through the stable required-row field identifiers.
        for (code, value) in [("ENERGY_KCAL", "100"), ("PROTEIN_G", "4"),
                              ("CARBS_G", "10"), ("FAT_G", "2")]
        {
            let field = try revealFanoutControl("library.nutrient.\(code).field",
                                                marker: "library.editor.name")
            field.tap()
            let existing = field.value as? String ?? ""
            if !existing.isEmpty {
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,
                                      count: existing.count))
            }
            field.typeText(value)
            XCTAssertEqual(field.value as? String, value,
                           "The required \(code) amount was not retained.")
            try dismissFanoutLibraryKeyboard()
        }
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try tapFanoutButton("library.editor.save")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            (try? self.mockCounts())?.foodCreates ?? -1 >= beforeManual.foodCreates + 1
        }, "Manual Save did not issue a food POST.")
        // Keep the exact one-POST proof and report the actual counter if it
        // overshot (e.g. duplicated submission) rather than hiding it in a
        // timed-out equality poll.
        XCTAssertEqual(try mockCounts().foodCreates, beforeManual.foodCreates + 1,
                       "Manual Save did not issue exactly one food POST.")
        XCTAssertEqual(try mockCounts().logAttempts, beforeManual.logAttempts,
                       "A food save must not write a log.")

        // Enabled assistant: draft preview is read-only until explicit review.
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

    /// Explicit FoodDetail logging: open a positive Search result from a
    /// historical Diary Add Food, edit amount/unit, require no write before the
    /// Log button, then prove exactly one POST with the captured date/slot and
    /// the reconciled Diary summary after returning.
    func testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try fixtureState()
        XCTAssertEqual(baseline.logPostAttempts, 0, "The fixture already saw a log write.")
        XCTAssertTrue(tap(Identifier.previousDay), "Previous Day is not reachable.")
        XCTAssertTrue(waitForSummary(logged: 800, remaining: 1200, goal: 2000),
                      "The historical day did not settle at 800 / 1200 / 2000.")
        let historicalDay = Self.isoDay(historicalDayDate(fromFixtureToday: baseline.today))
        XCTAssertTrue(waitForDiaryCounterVisible(),
                      "The pre-write fetch counter was not visible on the historical Diary.")
        guard let prewriteCount = fetchCount() else {
            XCTFail("The pre-write fetch counter was not readable.")
            return
        }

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
        // Upper portion inputs (amount, unit, meal slot) are visible before the
        // CTA reveal scroll moves the viewport down. Require the typed amount
        // field itself to intersect the app viewport (geometry, not hittable).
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
        // Lower viewport: live nutrition preview and the Log confirmation CTA.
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

        // Add Food pushed Search, then the result pushed FoodDetail. The
        // `.logged` delegate only invalidates the Diary; it does not pop. The
        // first Back must therefore land on the still-visible Search screen.
        try tapSemanticBack(labels: ["Back", "Search", "Diary"])
        XCTAssertTrue(app.textFields["search.field"]
            .waitForExistence(timeout: Timeout.long),
            "The first Back did not return to the visible Search screen.")
        XCTAssertTrue(app.textFields["search.field"].isHittable,
                      "Search is not genuinely on top after the first Back.")
        XCTAssertFalse(app.descendants(matching: .any)[Identifier.nativeMarker].isHittable,
                       "A hidden Diary was reported while Search was still on top.")
        try tapSemanticBack()

        let returnedMarker = app.descendants(matching: .any)[Identifier.nativeMarker]
        XCTAssertTrue(returnedMarker.waitForExistence(timeout: Timeout.long),
                      "The second Back did not return to the native Diary.")
        XCTAssertTrue(revealDiaryTopControl(Identifier.calendar),
                      "The returned historical calendar is unreachable.")
        XCTAssertTrue(app.descendants(matching: .any)[Identifier.calendar].isHittable,
                      "The returned calendar is not genuinely hittable.")
        XCTAssertFalse(isTodaySelected(), "Log changed the selected day to Today.")
        XCTAssertTrue(waitForSummary(logged: 950, remaining: 1050, goal: 2000),
                      "The Diary did not reconcile the 150 kcal log.")
        XCTAssertTrue(waitForDiaryCounterVisible(),
                      "The post-write fetch counter was not visible on the Diary.")
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            self.fetchCount() == prewriteCount + 1
        }, "The authoritative refresh did not add exactly one fetch.")
        XCTAssertEqual(try XCTUnwrap(fetchCount()), prewriteCount + 1,
                       "The final fetch count is not exactly one above the pre-write count.")
        captureDiarySummaryVisual("diary-after-food-detail-log")
    }

    /// Library Hub → Meals recipe editor: create with an ingredient picked from
    /// the real product search, edit metadata and delete through the destructive
    /// confirmation. Only recipe metadata changes; logs and the Diary are intact.
    func testMealsRecipeCreateIngredientEditDeleteMetadataOnly() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let before = try fixtureState()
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
        // The name field still owns the keyboard. Dismiss it natively BEFORE
        // focusing the total field — the total sits under the active keyboard.
        #if os(iOS)
            try tapFanoutButton("meals.editor.keyboard.done")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.keyboards.firstMatch.exists
            }, "The meals name Done control did not dismiss the keyboard.")
        #endif
        XCTAssertFalse(app.keyboards.firstMatch.exists,
                       "An on-screen keyboard is still covering the recipe name field.")
        let total = try revealFanoutControl(
            "meals.editor.total.amount", marker: "meals.editor.name",
        )
        XCTAssertTrue(total.isHittable,
                      "The recipe total amount field is not hittable after keyboard dismissal.")
        total.tap()
        let oldTotal = try XCTUnwrap(total.value as? String)
        total.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,
                              count: oldTotal.count) + "1")
        XCTAssertEqual(total.value as? String, "1", "The recipe total was not retained.")
        // The decimalPad has no Return key; use the product's native editor Done
        // (iOS only), then require the keyboard to be gone before revealing the
        // real Add Component CTA by bounded scroll — no coordinate hack.
        #if os(iOS)
            try tapFanoutButton("meals.editor.keyboard.done")
            XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                !self.app.keyboards.firstMatch.exists
            }, "The meals editor Done control did not dismiss the keyboard.")
        #endif
        XCTAssertFalse(app.keyboards.firstMatch.exists,
                       "An on-screen keyboard is still covering the recipe editor.")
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
        quantity.tap()
        // The component row ships with a native "100" value. A double tap does
        // not select it, so clear by the exact existing length and require the
        // empty/placeholder state before typing the replacement.
        let oldQuantity = try XCTUnwrap(quantity.value as? String)
        quantity.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,
                                 count: oldQuantity.count))
        XCTAssertEqual(quantity.value as? String ?? "", quantity.placeholderValue ?? "",
                       "The ingredient quantity was not cleared before replacement.")
        quantity.typeText("100")
        XCTAssertEqual(quantity.value as? String, "100", "The ingredient quantity was not retained.")
        XCTAssertFalse(app.descendants(matching: .any)["meals.editor.ingredientPicker"].exists,
                       "Selecting the ingredient did not close the picker.")
        // Selecting a product focuses this component's quantity field; the same
        // native editor Done control dismisses its decimalPad before the CTA.
        #if os(iOS)
            if app.keyboards.firstMatch.exists {
                try tapFanoutButton("meals.editor.keyboard.done")
                XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.short) {
                    !self.app.keyboards.firstMatch.exists
                }, "The meals quantity Done control did not dismiss the keyboard.")
            }
        #endif
        XCTAssertFalse(app.keyboards.firstMatch.exists,
                       "An on-screen keyboard is still covering the recipe editor before Save.")
        captureVisual("meals-recipe-editor")
        try tapFanoutButton("meals.editor.save")
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.long), "Saving did not open the recipe detail.")
        let afterCreate = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterCreate.mealCreateCount), (before.mealCreateCount ?? 0) + 1,
                       "Create did not issue exactly one meal POST.")
        XCTAssertEqual(try XCTUnwrap(afterCreate.mealCount), (before.mealCount ?? 0) + 1,
                       "Create did not persist exactly one meal.")
        captureVisual("meals-recipe-detail")

        try tapFanoutButton("meals.detail.edit")
        XCTAssertTrue(app.textFields["meals.editor.name"]
            .waitForExistence(timeout: Timeout.long), "The edit editor did not open.")
        let editName = app.textFields["meals.editor.name"]
        editName.tap()
        let oldRecipeName = try XCTUnwrap(editName.value as? String)
        editName.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,
                                 count: oldRecipeName.count))
        XCTAssertEqual(editName.value as? String ?? "", editName.placeholderValue ?? "",
                       "The recipe name was not cleared before editing.")
        editName.typeText("Native QA Recipe Edited")
        XCTAssertEqual(editName.value as? String, "Native QA Recipe Edited",
                       "The edited recipe name was not retained.")
        try tapFanoutButton("meals.editor.save")
        XCTAssertTrue(app.descendants(matching: .any)["meals.detail"]
            .waitForExistence(timeout: Timeout.long), "Edit save did not return to the detail.")
        let afterEdit = try fixtureState()
        XCTAssertEqual(try XCTUnwrap(afterEdit.mealUpdateCount), (before.mealUpdateCount ?? 0) + 1,
                       "Edit did not issue exactly one meal PUT.")
        XCTAssertEqual(afterEdit.mealCount, afterCreate.mealCount, "Edit changed the meal count.")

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
        XCTAssertEqual(afterDelete.logPostAttempts, before.logPostAttempts,
                       "Recipe metadata wrote a log.")
        XCTAssertEqual(afterDelete.logCount, before.logCount,
                       "Recipe metadata changed the log set.")
        let addControl = app.buttons["meals.list.add"]
        XCTAssertTrue(addControl.waitForExistence(timeout: Timeout.normal)
            && addControl.isHittable && addControl.isEnabled,
            "The Meals root Add control is not reachable after delete.")
        captureVisual("meals-library-root")

        // LibraryHub embeds MealFlow.Content with showsClose=false, so there
        // is no `meals.close` button. Leave the nested flow through its real
        // Back bar and require exactly one hittable candidate — runtime proof
        // that no duplicate bar was silently picked by index.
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

    /// The saved name must be published by the loaded detail, not merely left in
    /// the pre-Save editor field. Prefer the navigation title; fall back to the
    /// rendered detail text. Either way require exactly one distinct visible
    /// representation — never a positional first match.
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

    /// Scoped to the real `library.detail.nutrients` section: the table emits
    /// combined AX rows with no per-code identifier, so assert the exact
    /// formatted amounts through distinct visible labels with numeric boundaries
    /// (never a fabricated row selector or an index guess).
    private func assertLibraryDetailNutrition() {
        // SwiftUI repeats this identifier on the header and every column cell,
        // so there is no single container node. Derive the physical section
        // bounds from the union of all VISIBLE leaves carrying that identifier.
        let nutrientNodes = app.staticTexts.matching(identifier: "library.detail.nutrients")
            .allElementsBoundByIndex.filter { node in
                guard node.exists, node.frame.width > 0, node.frame.height > 0 else { return false }
                return node.frame.intersection(app.frame).width > 0
            }
        XCTAssertFalse(nutrientNodes.isEmpty,
                       "No visible library.detail.nutrients leaves were rendered.")
        struct AXText {
            let element: XCUIElement
            let text: String
            let frame: CGRect
        }
        func axText(_ element: XCUIElement) -> String {
            // SwiftUI renders as AX label on iOS and AX value on macOS.
            let raw = element.label.isEmpty ? (element.value as? String ?? "") : element.label
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func visibleTexts() -> [AXText] {
            // A whole-app descendant snapshot goes stale while SwiftUI updates
            // the detail (index 135 vanished mid-iteration). StaticText leaves
            // are the only rendered nutrient cells, so scope the query there.
            app.staticTexts.allElementsBoundByIndex.compactMap { element in
                guard element.exists else { return nil }
                let frame = element.frame
                guard frame.width > 0, frame.height > 0 else { return nil }
                let shown = frame.intersection(app.frame)
                guard shown.width > 0, shown.height > 0 else { return nil }
                let text = axText(element)
                return text.isEmpty ? nil : AXText(element: element, text: text, frame: frame)
            }
        }
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        func canonicalFrames(_ items: [AXText]) -> [CGRect] {
            var frames: [CGRect] = []
            for item in items {
                let duplicate = frames.contains { existing in
                    abs(existing.origin.x - item.frame.origin.x) < 1
                        && abs(existing.origin.y - item.frame.origin.y) < 1
                        && abs(existing.width - item.frame.width) < 1
                        && abs(existing.height - item.frame.height) < 1
                }
                guard !duplicate else { continue }
                frames.append(item.frame)
            }
            return frames
        }
        func leafRows(_ items: [AXText]) -> [AXText] {
            // StaticText query results are leaves already; do not re-walk the
            // whole AX hierarchy here (that snapshot goes stale mid-read).
            items
        }
        func verticallyAligned(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            abs(lhs.midY - rhs.midY) <= max(8, min(lhs.height, rhs.height) * 0.6)
        }
        func verticalOverlap(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
            min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY) > 0
        }

        let rows = visibleTexts()
        var provenRowFrames: [CGRect] = []
        // Names come from `logNutritionLabel` (meals.nutrient.* catalog):
        // Calories / Protein / Carbohydrates / Fat. Each tuple must be proven
        // on ONE row — a global bag of numbers and units would allow swaps.
        let expected: [(name: String, amount: String, unit: String)] = [
            ("Calories", "175.00", "kcal"),
            ("Protein", "10.00", "g"),
            ("Carbohydrates", "20.00", "g"),
            ("Fat", "5.00", "g"),
        ]
        for expectedRow in expected {
            let namePattern = "(?<![A-Za-z])" + expectedRow.name + "(?![A-Za-z])"
            let amountPattern = "(?<![0-9])"
                + expectedRow.amount.replacingOccurrences(of: ".", with: "\\.")
                + "(?![0-9])"
            let unitPattern = "(?<![A-Za-z0-9])" + expectedRow.unit + "(?![A-Za-z0-9])"

            let combined = leafRows(rows.filter {
                matches($0.text, namePattern)
                    && matches($0.text, amountPattern)
                    && matches($0.text, unitPattern)
            })
            if !combined.isEmpty {
                let rowFrames = canonicalFrames(combined)
                XCTAssertEqual(rowFrames.count, 1,
                               "Expected exactly one visible row \(expectedRow.name) "
                                   + "\(expectedRow.amount) \(expectedRow.unit).")
                provenRowFrames.append(rowFrames[0])
                continue
            }

            // Separate column leaves: the name and amount must each be unique,
            // then select the unit candidate by proven row geometry (several
            // gram leaves legitimately exist on the screen). Only aligned unit
            // leaves may enter the canonical uniqueness check.
            let names = leafRows(rows.filter { matches($0.text, namePattern) })
            let amounts = leafRows(rows.filter { matches($0.text, amountPattern) })
            XCTAssertEqual(canonicalFrames(names).count, 1, "Missing unique \(expectedRow.name) name leaf.")
            XCTAssertEqual(canonicalFrames(amounts).count, 1, "Missing unique \(expectedRow.amount) amount leaf.")
            guard let nameLeaf = names.first, let amountLeaf = amounts.first else { continue }
            XCTAssertTrue(verticallyAligned(nameLeaf.frame, amountLeaf.frame),
                          "\(expectedRow.name) name and amount are not on one rendered row.")
            let alignedUnits = leafRows(rows.filter { candidate in
                matches(candidate.text, unitPattern)
                    && verticallyAligned(candidate.frame, nameLeaf.frame)
                    && verticallyAligned(candidate.frame, amountLeaf.frame)
            })
            XCTAssertEqual(canonicalFrames(alignedUnits).count, 1,
                           "Missing unique row-aligned \(expectedRow.unit) unit leaf for \(expectedRow.name).")
            guard let unitLeaf = alignedUnits.first else { continue }
            // SwiftUI flattens these GridRow leaves instead of exposing one AX
            // ancestor, so prove the rendered row by geometry: shared vertical
            // band, left-to-right column order and bounded column gaps.
            XCTAssertTrue(verticalOverlap(nameLeaf.frame, amountLeaf.frame)
                && verticalOverlap(amountLeaf.frame, unitLeaf.frame),
                "\(expectedRow.name) name/amount/unit do not share one visible row band.")
            XCTAssertTrue(nameLeaf.frame.minX < amountLeaf.frame.minX
                && amountLeaf.frame.minX < unitLeaf.frame.minX
                && amountLeaf.frame.maxX <= unitLeaf.frame.minX + 1,
                "\(expectedRow.name) columns are not ordered name -> amount -> unit.")
            // SwiftUI places a flexible spacer between the name and trailing
            // columns. Bound it by the ACTUAL rendered nutrient section frame
            // (which adapts to iPad/split layouts), not a fraction of the app
            // window or a fixed point cap.
            let frames = nutrientNodes.map(\.frame)
            let presentationFrame = CGRect(
                x: frames.map(\.minX).min() ?? 0,
                y: frames.map(\.minY).min() ?? 0,
                width: (frames.map(\.maxX).max() ?? 0) - (frames.map(\.minX).min() ?? 0),
                height: (frames.map(\.maxY).max() ?? 0) - (frames.map(\.minY).min() ?? 0),
            )
            guard presentationFrame.width > 0, presentationFrame.height > 0 else {
                XCTFail("The nutrient section has no rendered frame.")
                return
            }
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

    /// Native SwiftUI confirmation dialogs may not expose the host identifier.
    /// On compact iOS the confirmation renders as a popover, not a sheet/alert,
    /// so include every public presented container. Prefer stable action/cancel
    /// identifiers, then exactly one catalog-labelled semantic button; ambiguity
    /// is a hard failure, never a positional pick.
    private func libraryDeleteFrameKey(_ frame: CGRect) -> String {
        "\(Int(frame.origin.x)),\(Int(frame.origin.y)),\(Int(frame.width)),\(Int(frame.height))"
    }

    /// The same physical confirmation is often exposed by BOTH a Sheet and a
    /// Popover with different outer bounds. Group cross-type aliases by their
    /// shared visible title frame AND shared physical confirm-button frame;
    /// two genuinely different confirmations stay in two groups and fail.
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
        // Collapse exact aliases of one container (same frame/type/identifier).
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
        // Deterministically select the most specific canonical container in the
        // one physical group: smallest visible area, then a stable AX key.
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
        // Prefer the innermost same-identifier leaf, then collapse any remaining
        // aliases by role/identifier/label/canonical frame within THIS container.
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

    /// Cancel remains a real dismissal. Compact SwiftUI confirmation popovers can
    /// omit a rendered Cancel button (outside-tap/Escape dismisses instead), so
    /// use the public Escape key only when no unique accessible Cancel exists,
    /// then require the confirmation to be gone — never a skipped proof.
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
            field.tap()
            let oldValue = try XCTUnwrap(field.value as? String)
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,
                                  count: oldValue.count) + value)
            XCTAssertEqual(field.value as? String, value,
                           "The required \(code) amount was not retained.")
            try dismissFanoutLibraryKeyboard()
        }
        _ = try revealFanoutControl("library.editor.save", marker: "library.editor.name")
        try tapFanoutButton("library.editor.save")
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "library.row."))
        XCTAssertTrue(CalCoE2E.waitUntil(timeout: Timeout.long) {
            rows.count == 1 && rows.element.exists
                && rows.element.label.contains("CRUD QA Food")
        }, "Exactly one named saved food row did not return to Library.\n\(app.debugDescription)")
        let afterCreate = try mockCounts()
        let afterCreateCounters = try fanoutLibraryCounters()
        XCTAssertEqual(afterCreate.foodCreates, before.foodCreates + 1,
                       "Create did not issue exactly one food POST.")
        XCTAssertEqual(afterCreateCounters.creates, beforeCounters.creates + 1,
                       "Create did not increment the custom-food create counter.")
        let row = rows.firstMatch
        XCTAssertTrue(row.isHittable, "The saved food row is not hittable.")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["library.detail"]
            .waitForExistence(timeout: Timeout.long), "The food detail did not open.")
        captureVisual("library-food-detail")

        try tapFanoutButton("library.detail.edit")
        XCTAssertTrue(app.textFields["library.editor.name"]
            .waitForExistence(timeout: Timeout.long), "The edit editor did not open.")
        let editName = app.textFields["library.editor.name"]
        editName.tap()
        let oldName = try XCTUnwrap(editName.value as? String)
        editName.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,
                                 count: oldName.count))
        // SwiftUI reports the placeholder ("Name") as the empty text field's
        // AX value, not an empty string.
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

        // Production `Library.foodSaved` clears the detail and refreshes
        // the list, so the real post-Save surface is the renamed row on Foods.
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
        // Read the PUT counters only after the UI publication barrier settles.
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

        // First delete request only opens the real confirmation: no transport.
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

        // Reopen and confirm the second request: exactly one DELETE.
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

        // Prove the UI parent published the deletion, not just the fixture DELETE
        // counter: the stale detail must be off top and the real Foods root with
        // its Add control and empty state must be live before leaving the tab.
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

    /// The native calendar card control opens the graphical date-picker sheet.
    /// Cancel and Done on the unchanged day must both leave the exact same
    /// Today diary with zero writes. No day-label guessing or month navigation:
    /// the app's own calendar label is captured and compared verbatim.
    func testDiaryCalendarPickerCancelAndDoneUnchangedDayWriteNothing() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        XCTAssertTrue(
            app.descendants(matching: .any)[Identifier.nativeMarker].exists,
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
            app.descendants(matching: .any)[Identifier.nativeMarker].exists,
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
            app.descendants(matching: .any)[Identifier.nativeMarker].exists,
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

    /// The historical Diary's real `diary.nutrition` card control opens the
    /// dedicated Nutrition details report (not the food-detail nutrient
    /// figures). The fixture publishes a complete 800 kcal overview row and a
    /// partial 8 g protein row with "Known minimum" semantics; it has no
    /// unknown-amount or zero-amount nutrient, so those semantics are not
    /// asserted here. Back must restore the exact same historical day. The
    /// opt-in fixture diagnostic proves the app actually requested the report
    /// for the captured historical day (no GUI-date inference).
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

        // Real Diary card control — no fabricated route or direct API read.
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
        // The opt-in diagnostic records the app's real parsed `date` query.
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
            app.descendants(matching: .any)[Identifier.nativeMarker]
                .waitForExistence(timeout: Timeout.long),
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

    /// Barcode leading zeros, the reviewed not-found path, nutrition figures,
    /// and the recents quick-add are all real Search/Food-detail UX flows. No
    /// removed batch control may reappear; one chip is one log POST.
    func testSearchBarcodeNutritionAndRecentsJourney() throws {
        try resetFixture()
        XCTAssertTrue(try launchSignedIn())
        let baseline = try mockCounts()
        // Barcode is a full Search-tab scope; the Diary push uses contextualScopes.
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

        // Return to the product search and open authoritative nutrition detail.
        XCTAssertTrue(tapTab("Diary"))
        try revealFanoutControl(Identifier.addFoodBreakfast, marker: Identifier.calories).tap()
        let field = app.textFields["search.field"]
        field.tap()
        field.typeText("apple")
        let result = app.buttons["search.result.qa-apple"]
        XCTAssertTrue(result.waitForExistence(timeout: Timeout.long))
        captureVisual("search-results")
        result.tap()
        // Food detail's real loaded-state control (not the old nonexistent
        // "foodDetail.foodName" marker). Require the form to actually load.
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

        // One recents quantity chip is exactly one individual log intent.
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

    /// The one-time secret scene and clipboard control are real Settings UI.
    /// Dirty-editor and dirty-settings discards are verified through the real
    /// confirmation sheets, never by leaving a draft behind.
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

        // Dirty Settings draft: Back must ask, Cancel must keep the draft.
        XCTAssertTrue(tapTab("Diary"))
        XCTAssertTrue(tap(Identifier.editGoals))
        // Settings Form may be scrolled to the API-keys section on return;
        // reveal the real goal field through the existing bounded helper.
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
        // The alert exposes a nested duplicate AX leaf for the same Cancel
        // control; select the one unique hittable/enabled leaf with the
        // existing strong helper (no firstMatch, no assertion drop).
        try tapFanoutButton("settings.discard.cancel")
        XCTAssertTrue(app.textFields[Identifier.settingsCalories].exists,
                      "Cancel discarded the dirty draft.")
        XCTAssertEqual(app.textFields[Identifier.settingsCalories].value as? String, "2299",
                       "Cancel did not retain the dirty draft.")
    }

    // MARK: - Additional compact helpers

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

    /// Tabs are real shell controls. Prefer the typed identifier when present;
    /// otherwise use the shipped English tab label (never an AX index).
    /// Semantic Back/Diary affordance, selected by label with a uniqueness
    /// guard — never an AX index or an order assumption.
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
}
