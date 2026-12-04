# iOS Overhaul Plan

Status: Phases 0–6 done (including Phase 2.6 A–C). Covers
`frontend-ios/` UX, UI and code quality.

This plan comes from reading the source on `feature/native-calco-ios`
(at `6c32bd8b`). Nobody has run the app against it yet, so Phase 0 confirms
the findings on a simulator before anything changes.

## Decisions

| Question | Decision |
| --- | --- |
| Search tab | Keep it as a full root tab. Search is not turned into a quick sheet. |
| Offline logging | Not supported for now. Remove the pending-submission queue, replay and conflict handling. A log is a plain request with an inline retry. |
| macOS app | Remove it. The client targets iOS and iPadOS only. |
| Low-value code and tests | Remove anything that isn't pulling its weight: dead code, debug logging, workaround docs and tests that only protect removed behaviour. |

## Findings

### UX

1. **Logging takes too many steps.** Diary → Add Food pushes Search, and a
   result pushes FoodShow. FoodShow is a long `Form` with the Log button at
   the bottom, under the full nutrition table (`Page/Food/FoodShow.swift`).
   After a successful log you stay on that page with a small green line and
   have to press Back twice to get to the Diary. This goes against
   `docs/ios-design.md`: logging a portion should be a bounded sheet with a
   Log action that stays visible.
2. **No camera barcode scanning.** Barcode is a text-entry search scope that
   only accepts typed digits.
3. **The Diary is tap-only.** It has no swipe actions, context menus, day
   swiping or haptic feedback. The summary card has three scattered text links
   (Edit goals, Manage slots, Nutrition), and the grams/percent toggle is
   hidden in a menu. Loading replaces the whole screen with a spinner.
4. **Search uses custom controls.** The search field and the four-way
   segmented scope picker are hand-built instead of using `.searchable`. Each
   recent row has a horizontal strip of quantity buttons.
5. **States look different on every screen.** Each screen builds its own
   loading, error, empty and notice views, and many errors are plain red text.
   Settings puts goals, meal slots and account into one long form with a
   separate Save for each part. Library Meals swaps out the whole navigation
   stack and draws its own Back button (`App/LibraryHub.swift`). Some strings
   are hardcoded English.
6. **The pending banner sits above `TabView`** (`App/WindowRoot.swift`), so
   it pushes every tab down. It goes away with the offline queue.

### Code

- About 35.8k lines of Swift. That is about as large as the entire Elm web
  frontend (37.9k), and there are another 21k lines of tests on top.
- Navigation state is kept twice in `WindowRoot`: a `destinationStack`, plus
  one optional state per screen (`foodDetail`, `logEditor`, `meals`, …).
  Keeping them in sync needs 882 `generation` and 232 `presentationID`
  references, and helpers like `isDirtyMealsEditorMounted` and
  `pathChangeDismantlesMeals`. (fixed in Phase 2)
- One `FoodSearch.State` serves both the Search tab and Diary Add Food, and
  `bindSearchEntryContext` has to keep rebinding its date and slot. (fixed in Phase 2)
- Dead code:
  - `App/Navigation.swift` (`NavigationState`, `PaneLayout`, `VisiblePane`)
    is only used by tests.
  - The `WindowPresentation` cases `logFood`, `quickAdd`, `barcode`,
    `assistant` and `settings` are never presented.
  - The same settings field has three aliases: `pendingSettingsDiscard`,
    `pendingSettingsTabDiscard` and `pendingSettingsTabIntent`.
- 60 debug `Logger.notice` calls, including in the `DiarySettings` slot
  binding.
- Very large files: `WindowRoot` (1845 lines), `DiarySettings` (1621),
  `MealForm` (1510), `FoodShow` (1470), `FoodSearch` (1411) and
  `SettingsApiKeys` (1347).
- 48 `#if os(...)` branches, mostly for macOS.
- `README.md` was condensed; historical acceptance logs in `HANDOFF.md` and
  `WORKAROUNDS.md` were removed.

## Phases

Each phase leaves the app building and the unit tests green, and is its own
commit (or small series of commits).

### Phase 0: Baseline

- Run the app against the loopback fixture. Screenshot every screen on iPhone
  mini, iPhone Pro and iPad, in light and dark mode and at an accessibility
  text size.
- Record tap counts for: log a recent food, log a new catalog food,
  edit/delete an entry, repeat a previous breakfast, and change goals.
- Save the results under `docs/images/ios-baseline/` to compare against later.

### Phase 1: Remove what doesn't add value

- **macOS:** remove the macOS destination and settings from the Xcode
  project, the `#if os(macOS)` branches, the macOS justfile recipes, the
  macOS paths in the `dev_simulator.py` script and their tests, and macOS
  wording in the docs.
- **Offline logging:**
  - Delete `LogSubmissionStore`, `PendingLogSubmission`, journal persistence,
    replay and conflict handling.
  - Delete the pending banner, the FoodShow recovery section, the
    "resolve pending" alerts and their tests.
  - A log is now one request. On failure it shows an inline error with Retry
    and keeps the entered quantity and notes. It never replays automatically.
- **Dead code:**
  - Delete `App/Navigation.swift` and its tests.
  - Delete the unused `WindowPresentation` cases.
  - Collapse the settings alias properties into one.
  - Delete the debug `Logger.notice` calls.
- **Docs:** shrink `README.md` to setup, build, test and run. Delete
  `HANDOFF.md` and `WORKAROUNDS.md`, and keep any still-relevant tool
  workaround as a short note in the README.
- **Tests:** delete tests that only assert removed behaviour or framework
  plumbing (see `docs/testing.md` for the bar). Trim
  `CalCoCriticalJourneysUITests.swift` to the core journeys (sign-in, log,
  edit/delete, repeat, goals, meals CRUD) and rewrite those in Phase 3–5 to
  match the new flows.
- Clean the 78 GB `frontend-ios/build/` directory and send future build
  output to one Derived Data location.

### Phase 2: Navigation and state architecture

- Each tab owns a TCA `StackState` path. Sheets use `@Presents`. Child state
  lives inside its stack element or presentation, which replaces the
  parallel optional-child slots in `WindowRoot`.
- Dirty/in-flight guards live in the child (`interactiveDismissDisabled`
  plus a confirm-discard dialog) instead of the parent checking child state.
- The session-generation check stays at the session boundary (sign-out,
  expiry). Don't thread it through every child action.
- Separate search state for the Search tab and for Diary Add Food, each with
  a fixed date/slot context. This removes `bindSearchEntryContext`.
- Split `WindowRoot` into per-tab reducers. Split the large page files into
  smaller views and reducers, keeping the AGENTS.md naming rules
  (`Page/`, `Component/`, `View/`).
- Localize the remaining hardcoded strings.

Done:

- `DiaryTab`, `SearchTab`, `LibraryTab` and `SettingsTab` each own a `StackState` path. Tabs share `WindowSheet` via `@Presents`.
- `WindowRoot` composes the tabs and routes cross-tab events: diary mutation fanout, goal and preference writeback, day changes, and session expiry.
- Switching tabs keeps each tab's stack. Diary's Edit goals / Manage slots shortcut resets Settings to its root.
- The log editor owns its unsaved-changes Back action and discard dialog. Settings no longer prompts on tab switch; drafts survive.
- Diary Add Food has its own `FoodSearch` with a fixed date and slot. The Search tab uses Diary's selected date when entered.
- The Library hub is replaced by a Foods | Meals segmented picker.
- API-key clipboard contents are cleared on pop, on leaving Settings, and on sign-out or account switch.
- Removed `WindowDestination`, `WindowPresentation`, `WindowPathChange`, `LibraryHub`, `bindSearchEntryContext`, and the parent dirty/busy guards.
- `WindowRoot` went from 1554 to about 240 lines. Large page files were left as they are because they are cohesive.
- Remaining hardcoded strings were localized. `swift-collections`' `OrderedCollections` is linked directly; it was already pinned.

### Phase 2.5: Clean build output and parallel UI runs

Do this before Phase 3. It changes no app behaviour.

`just dev-frontend-ios mini` succeeds, but its output is noisy (checked on
`6fa382be`):

- About 20 Swift 6 concurrency warnings from the `@Reducer` path and sheet
  enums (`DiaryTab.Path`, `SearchTab.Path`, `LibraryTab`'s `MealsPath`,
  `SettingsTab.Path`, `WindowSheet`).
- 3 unused-value warnings.
- `error: the following command failed with exit code 0 but produced no further
  output`. Nothing actually failed: `xcodebuild -quiet` prints this for a
  compile task whose only output is warnings. It goes away once the warnings
  are gone.
- A note that the `Validate Release API base URL` script phase runs on every
  build.

**Warnings**

1. **Non-Sendable child state.** Five states are stored in enum reducers,
   which require `Sendable` cases: `FoodSearch.State`, `FoodShow.State`,
   `FoodLogEntry.State`, `NutritionDetails.State` and
   `SettingsApiKeys.State`. Make each one `Sendable` by fixing the field that
   blocks it, not with `@unchecked`. Their child states and `AlertState`
   actions may need `Sendable` too.
2. **`CaseScope` "converting non-Sendable function value".** This is a TCA
   macro bug ([TCA #3958](https://github.com/pointfreeco/swift-composable-architecture/issues/3958)):
   the generated `CaseScope` uses `AnyCasePath(embed:)` instead of `_$embed`.
   1.26.2 is the latest release and doesn't include the fix.
   - Try `SWIFT_APPROACHABLE_CONCURRENCY = YES` in `Config/Common.xcconfig`
     on a spike. Others report that it removes these warnings.
   - Keep it only if the unit tests and the UI journeys still pass.
     Otherwise leave the warnings and note them in the README until TCA
     releases the fix. Bump `AUDITED_PINS` and the pin together when it
     ships.
3. **Unused values.**
   - `productID` and `date` in `Page/FoodLog/FoodLogEntry.swift:267-268`:
     leftovers from Phase 2, so delete them.
   - `waiter` in `Component/Diary/DiaryRefreshWaiter.swift:48`: change it to
     `waiters[id] != nil`.
4. **Script phase.** Give `Validate Release API base URL` declared
   inputs/outputs (or run it only for Release) so it isn't always out of
   date.

Done when a clean `just dev-frontend-ios mini` build prints no warnings or
errors from app sources (the TCA warnings are allowed only if the spike in
item 2 is rejected).

**Parallel UI runs**

`UITests/CalCoCriticalJourneysUITests.swift:10` hardcodes
`http://127.0.0.1:3932`. Each test resets the fixture's state, so two devices
can't share one fixture. Today a UI pass on iPhone mini and then iPad takes
about 55 minutes. With one fixture per device and both devices running at the
same time, it takes about 28.

1. `Fixture.baseURL` reads `TEST_RUNNER_CALCO_FIXTURE_PORT` and falls back to
   3932. xcodebuild passes `TEST_RUNNER_*` variables to the test runner with
   the prefix removed, so the runner sees `CALCO_FIXTURE_PORT`. Reject a
   value that isn't a valid port instead of silently using 3932.
2. Add `frontend-ios/scripts/ui_test.py`, using the same Apple-tool
   environment as `dev_simulator.py`. The ad-hoc `uitest.sh` from the Phase 2
   run isn't in the repo.
   - Build once with `build-for-testing` (Test configuration, `CalCo-E2E`
     scheme).
   - For each device, start `NativeCompletionQAMockServer.py --port N` on its
     own port. Wait until `/__qa/state` answers, then run
     `test-without-building` with `TEST_RUNNER_CALCO_FIXTURE_PORT=N`.
   - Give each run its own `.xcresult`, and stop every fixture on exit or
     failure.
   - Exit non-zero if any run fails, and print each result-bundle path.
3. Add just recipes:
   - `test-frontend-ios-ui DEVICE...` takes labels from `DEVICE_LABELS` and
     gives them ports 3932, 3933 and so on.
   - `test-frontend-ios-ui-all` runs iPhone mini and iPad mini in parallel.
4. Add tests to `test_*.py` for port assignment, command construction (dry
   run) and fixture cleanup. Don't use real simulators or fixtures.
5. Update `docs/qa-runbook.md` and the README. The "one simulator at a time"
   rule becomes "one fixture per simulator".

Done when `test-frontend-ios-ui-all` runs both devices at the same time on
3932/3933 with no cross-test failures, and that run is recorded against the
revision it tested.

Commits: (a) warning fixes, (b) the Approachable Concurrency spike, if kept,
and (c) the port and parallel runner.

Done (`d66037e8`, `7c942720`, `47fef76b`):

- The five path states and the child states they hold are `Sendable`. No
  `@unchecked`, `nonisolated(unsafe)` or `@preconcurrency` was added.
- The script phase declares inputs and a per-configuration stamp, so it no
  longer runs on every build. Bad `CALCO_API_BASE_URL` overrides still fail
  Debug, Test and Release builds, including right after a passing Release
  build.
- Approachable Concurrency was rejected. It turns on
  `NonisolatedNonsendingByDefault`, which changes where async code runs. Only
  `SWIFT_UPCOMING_FEATURE_INFER_SENDABLE_FROM_CAPTURES` (SE-0418,
  compile-time only) is enabled, in `Config/Common.xcconfig`. It removes the
  TCA `CaseScope` warnings.
- A clean Debug build has 0 warnings (it had 50).
- `scripts/ui_test.py` and `just test-frontend-ios-ui[-all]` run each
  simulator against its own fixture. The UI tests read `CALCO_FIXTURE_PORT`
  and reject invalid values.
- Verified on `47fef76b`:
  - 221 unit tests and 76 script tests pass; SwiftFormat and SwiftLint are
    clean.
  - `test-frontend-ios-ui-all` ran iPhone 13 mini and iPad mini at the same
    time in 29.6 minutes. Each device passed 20 of 21 tests.
  - The two failures are the ones already known from Phase 2, on the same
    devices: `testSearchBarcodeNutritionAndRecentsJourney` on iPad mini and
    `testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes` on
    iPhone 13 mini.

Both failures fixed (`5d9a266f`, `15c52794`):

- iPad barcode: `.numberPad` shows as a floating keypad popover on iPad, and
  its dismiss region covered Look up, so the first tap only closed the
  keypad. The field now uses `.asciiCapableNumberPad`, which docks the
  keyboard and adds a Search key. The test asserts Look up is hittable while
  typing.
- iPhone historical log: an app-correct scroll position, not a bug. The
  Diary keeps its scroll position on return, so the top calendar was
  off-screen when the test checked it. The test now waits for the Diary,
  scrolls to the top, then runs the same checks.
- Verified on `15c52794`: `test-frontend-ios-ui-all` passed 21 of 21 on
  iPhone 13 mini and 21 of 21 on iPad mini (A17 Pro), run in parallel. 221
  unit tests, 0 warnings, and lint pass. Each new assertion fails when its fix
  is reverted.
- The iPad mini (A17 Pro) simulator's SpringBoard sometimes crashes in
  Apple's `XCTAutomationSupport` as the app is torn down after a run. Rerun
  any UI run whose tests overlap such a crash.
- Follow-ups: `BarcodeScan.Content` is never presented (dead view, still on
  `.numberPad`); remove it in Phase 3 or 4. See Phase 2.6 for the UI build
  cache and faster-run plan.

### Phase 2.6: Faster UI runs

Do this before Phase 3. It changes no app behaviour.

Baseline from the last 21/21 signoff in
`/private/tmp/calco-orch/p3fix/results/p3fix-signoff`:

- A full `test-frontend-ios-ui-all` run takes about 30 minutes.
- A clean build takes about 4 minutes. `ui_test.py` puts Derived Data in each
  result directory.
- Tests take 1477 seconds on iPhone 13 mini and 1554 seconds on iPad mini
  (A17 Pro). Both devices run in parallel.
- Each test launches the app and signs in through the login UI. A launch takes
  about 14 seconds, or about 5 minutes per device across the suite.
- Target: about 13–15 minutes for a full run and about 2 minutes for a run of
  1–2 tests.

Do A, then B, then C. Make one commit for each. B comes before C because it
changes the per-test timings that C uses to balance shards.

**A. Reuse one build folder**

- Build with a stable Derived Data path:
  `frontend-ios/build/ui-tests`.
- Keep it separate from the dev build at `frontend-ios/build/dev`. They have
  different configurations and package state, and concurrent builds would
  contend.
- Keep each run's result directory, each device's test Derived Data, and each
  `.xcresult` unique.
- Delete old `.xctestrun` files in the stable products directory before
  building. Still require exactly one `.xctestrun` after the build.
- Hold an exclusive `fcntl.flock` on
  `frontend-ios/build/.ui-tests.lock` from before the build until all
  simulator runs finish.
- `--clean` wipes only the UI-test cache, under the lock. Forward it from the
  just recipes.
- Update `prepare_run()` and xctestrun discovery tests in
  `scripts/test_ui_test.py`. Add tests that:
  - a dry run prints the cache path but does not create it;
  - a stale `.xctestrun` is never picked;
  - `--clean` touches only the UI-test cache;
  - concurrent invocations serialize on the lock, while device workers
    within one run stay parallel;
  - the build command uses the stable path and test commands keep per-run
    paths.
- Update `README.md` and `docs/qa-runbook.md`.

Done when a second run with no source changes skips recompiling. Record the
cold and warm build times.

**Done (A), verified on `1156ef7a`:** The one-test iPhone 13 mini run took
3:29.10 cold (build 161.1s) and 48.755s warm (build 7.9s). The warm build log
had no Swift compile actions.

**B. Start most tests already signed in**

- After each `/__qa/reset`, have the UI test POST `native-qa`/`native-qa` to
  the fixture's `/api/auth/login`.
- Capture the fresh `calco_session` cookie from `Set-Cookie`. Reset rotates
  the token, so never hard-code it. Pass the cookie to the app in the launch
  environment.
- Under a new `#if CALCO_E2E`, before `SessionCoordinator.start()`, the app
  checks that the API base URL is the loopback fixture, clears any existing
  `calco_session` cookie for that host, and inserts the new cookie into
  `HTTPCookieStorage.shared`.
- Do not fake signed-in state. Normal cold-start restore
  (`/api/auth/session`), session generation, and diary load still run.
- Add a Test-only "fresh session" launch mode that clears the cookie and
  seeds nothing, for tests that need the login screen.
- Set `CALCO_E2E` only in the app target's Test configuration
  `SWIFT_ACTIVE_COMPILATION_CONDITIONS`. The existing Release validation
  build phase fails if `CALCO_E2E` is present. Add a script test that Release
  settings exclude it. A runtime flag alone is not enough.
- Do not wipe Keychain or UserDefaults.
- Keep real UI sign-in in
  `testNativeDiaryLatestBreakfastRead401ThenRealRelogin` and one explicit
  first-login test in the critical-journeys class, including the Save Password
  prompt. The default runner does not run `CalCoSmokeUITests`.
- Move the per-test fixture health request in `setUpWithError` to once per
  suite.
- Add seeder unit tests that check it inserts a fresh cookie, replaces a
  stale one, keeps unrelated cookies, handles missing or invalid input, and
  still goes through normal restore with a seeded cookie.

Done when the suite passes on both devices and per-test durations are
recorded.

**Done (B), verified on `cba6f70`:** UI-test launches now seed a fresh fixture
cookie and still complete normal session restore and Diary readiness. The
explicit fresh-session first-login journey retains real sign-in and “Not Now”;
the 401 journey retains real relogin. No signed-in state is faked and
Keychain/UserDefaults are not cleared. The Release simulator build passed, and
its binary contains none of `CalCoE2ECookieSeeder`,
`CALCO_E2E_SESSION_COOKIE`, or `CALCO_E2E_FRESH_SESSION`.

On 2026-12-02 (Xcode 27.2.1, iOS 26.5 simulators), the full critical-journeys
suite passed with 21/21 tests and no skips on both iPhone 13 mini and iPad mini
(A17 Pro). XCTest test-case runtime was 1265.206s on iPhone and 1343.264s on
iPad. The runs overlapped; total elapsed time including the 8.7s warm build was
about 22m45s. Per-test timings are recorded in
`frontend-ios/scripts/ui_test_timings.json` for Phase 2.6(C) shard balancing.
The run is `phase-2.6-step-b-final`.

The first Step B run's four failing iPhone journeys were
`testNativeDiaryLatestBreakfastRead401ThenRealRelogin`,
`testNativeDiaryLibraryMetadataSaveDoesNotRefreshOrMutateDiary`,
`testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce`, and
`testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections`;
XCTest could not see the Diary tab's `app.tab.diary` identifier, fixed in
`cba6f707` by selecting tabs by accessible label with a tab-bar fallback.
Verification: the 83 iOS script tests, 221 Debug unit tests, SwiftFormat,
SwiftLint, and the four previously failing iPhone journeys passed. The
Test-only cookie-seeder tests passed 7/7.

**C. Split tests across two iPhones and two iPads**

- Do not use Xcode's `-parallel-testing-enabled`. Its workers would share one
  fixture, and tests would reset each other's state.
- Give each shard its own simulator, fixture process, port (3932–3935),
  Derived Data, and `.xcresult`.
- Reuse named clones of the same models for the second devices, such as
  `CalCo UI ios-mini 2` and `CalCo UI ipados-mini 2`. Create each once with
  `simctl clone` (or `create`) if missing, then reuse it on later runs.
- Address every simulator by UDID. Include the shard id in output stems.
- The runner only deletes devices it owns (by its name prefix), and only with
  an explicit option.
- Add `--shards-per-device N`. Check in a timing file with each critical
  test's duration per device family. Assign tests longest-first to the
  shorter shard, deterministically. Use the average for tests without a
  timing.
- Fail if the timing file and test source disagree, so each test runs exactly
  once per family.
- Current timings give shards of 12:28 / 12:09 on iPhone and 12:46 / 13:08 on
  iPad. B will lower these. Refresh the timing file from B's measured run.
- Print one summary line per shard with device, UDID, tests, time, pass/fail,
  and result path. Exit non-zero if any shard fails.
- Add script tests for balanced and complete assignment per family,
  per-shard `-only-testing` arguments, unique paths and ports, dry-run output
  for clone/boot/fixtures/commands, clone reuse, and never deleting devices
  the runner does not own. Do not use real simulators.
- Ramp from three to four simulators. Record memory pressure and SpringBoard
  crashes, including the known `XCTAutomationSupport` teardown crash on iPad
  mini A17 Pro. The machine has 18 CPUs and 24 GB.
- Make `test-frontend-ios-ui-all` use two shards per family.

Done when `test-frontend-ios-ui-all` passes 21/21 per family across four
simulators, and the cold and warm wall-clock times are recorded against the
revision tested.

**Done (C), verified on `63ba9292`:** The recurring iPad-clone failure was the
fresh simulator's "Keyboard Detected" hardware-keyboard prompt: `39819568`
routes the fixture username through `clearFieldText` (already a no-op for empty
or placeholder fields) and only clears the secure password field with Cmd-A +
Delete when it holds text. Direct reruns of
`testNativeDiaryLatestBreakfastRead401ThenRealRelogin` on the iPad clone passed
3/3 (97.6s, 97.3s, 93.8s); the pre-fix fresh-device repro failed at the username
assertion with the prompt visible in the failure screenshot.

Review follow-ups in `49ca8ee7`–`63ba9292` moved shard planning into
`shard_planning.py`, take the UI lock before simulator/port checks, restrict
`--delete-clones` cleanup to canonical runner names under the lock, and add
tests for nonzero exits, tie breaks, and shard-count errors.

Two consecutive warm `just test-frontend-ios-ui-all` runs then passed 21/21 per
family across four simulators at build times 6.9s and 9.8s. Run 1 took 714.7s
with shards iPhone 657.8s/653.3s and iPad 707.6s/653.3s; run 2 took 707.6s with
shards 655.0s/641.6s and 697.6s/655.1s. Memory free stayed at 26–45% and 25–47%
(sampled every 10s), and no new SpringBoard diagnostic reports appeared in
either run. The 103 iOS script tests, 221 Debug unit tests, SwiftFormat (0/148
files need changes) and SwiftLint (0 violations in 148 files) pass.

Cold four-simulator run on `61bd5a0` (after the review fixes) then passed 21/21
per family with `--clean`: the build took 153.9s and the shards took 653.3s /
641.1s on iPhone and 697.5s / 647.1s on iPad, for 14m14s wall clock (`UI test
run elapsed` 852.8s). All four `.xcresult` bundles reported 0 failures (11 + 10
tests per family). Swap peaked at 17.6 GB of 18.4 GB with free memory at 26–47%,
so four simulators are close to this machine's 24 GB limit. No new SpringBoard
diagnostic reports appeared.

### Phase 3: Design system

Add `frontend-ios/Ui/` (new top-level group) with only primitives that are
actually reused:

- `ContentState`: loading (skeleton/redacted placeholder), error with retry,
  empty. It goes in the affected region only, never full-screen for an
  inline fetch.
- Toast/notice with an optional Undo action.
- `MacroBar` / `MacroSummary` with semantic macro colours, label and value.
- `PinnedActionBar`: the primary action above the keyboard and outside the
  scroll content.
- `NutritionSummaryRow`.

Move every screen over to these and delete the per-screen copies.

Detailed plan, decisions and the per-site ledger:
[ios-phase3-plan.md](ios-phase3-plan.md).

Done (`54b73c80`, `6d8a3838`, `6d8f2540`, `46489245`, `c3db45b9` and the
step 6 commit):

- `Ui/` is a synchronized group in the app target only. It holds
  `ContentState` (loading, failed with retry, empty), `Notice` (inline status
  with an optional action and dismiss), `PinnedActionBar`/`PinnedActionLabel`,
  `MacroBarStyle`, `NutritionSummaryRow` and the shared `UiAction` button model.
  It has no localization keys, TCA or domain types.
- Diary, Diary Settings, the log editor, Food Search, Food detail, the shared
  log form, the Library forms, the assistant, Meals (list, detail, log sheet,
  editor), API keys, Nutrition Details and the login error all use these
  primitives. `ContentUnavailableView`, `noticeRow` and
  `BriefCapsuleProgressStyle` no longer appear outside `Ui/`.
- Errors show a red warning icon next to readable text instead of plain red
  text. Diary carbs are green and fat orange, per `docs/ios-design.md`. Meal
  quick-add failures no longer show a success checkmark.
- No reducer, state, action, API, navigation or localization-key changes.
  Every accessibility identifier stays on the same kind of element. The dead
  `BarcodeScan.Content` view was removed.
- `scripts/test_design_system.py` guards it: no `ContentUnavailableView` in
  screens, retired helpers stay deleted, an exact allowlist for direct status
  colours, each primitive used by at least two screens, `Ui/` stays generic,
  and the group is app-only. Each rule was checked by a mutation that made it
  fail.
- Deferred, each to its first real user: `MacroSummary` and the toast host
  (Undo) go to Phase 4; skeleton loading goes to Phase 5; pinning FoodShow Log
  goes to Phase 4 and pinning the pushed editors' Save to Phase 6. Root states
  (session restore, admin-unsupported, startup configuration error) and the
  Nutrition report's data-status colours stay as they are.
- Each step passed its review, a 221-test unit run with 0 warnings, and its
  focused UI journeys on iPhone 13 mini and iPad mini (A17 Pro).
- Verified on `fc3bc147` (Xcode 27.2.1):
  - A clean Debug build has 0 app-source warnings, and 221 unit tests pass.
  - 109 script tests pass, including the new design-system audit.
  - SwiftFormat reports 0/154 files need changes, and SwiftLint strict
    reports 0 violations.
  - `just test-frontend-ios-ui-all` passed 21/21 per family across four
    simulators (11 + 10 on iPhone 13 mini, 11 + 10 on iPad mini), with an
    11m53s wall clock.
- The manual simulator pass covered the Diary only: loaded with data,
  initial loading, and initial error via a held then timed-out fetch. It ran
  on iPhone 13 mini and iPad mini, in light and dark mode and at AX3. Other
  screens were checked through the UI journeys only, not manual screenshots.

### Phase 4: Logging flow

- **Search stays a full root tab.** Diary Add Food opens the same full
  search page with the slot's date and meal fixed, not a quick sheet.
  - Use `.searchable` with native scopes.
  - Recents come first. Each recent row shows its last-used portion.
  - Quantity shortcuts move into the portion step instead of cluttering
    every row.
- Selecting a food opens a **portion sheet**: amount, unit, meal slot, live
  macros, and a pinned Log button. Full food details are one tap away and
  are not part of the log form.
- When you tap Log:
  - success haptic, and the sheet closes;
  - from Add Food, return to the Diary with the new entry highlighted;
  - from the Search tab, stay in Search;
  - either way, show a toast with Undo.
- **Camera barcode scanning** with VisionKit `DataScannerViewController`,
  and typed digits as the fallback. "Not found" offers a one-off log, not
  custom food creation.

Detailed plan and design decisions: [ios-phase4-plan.md](ios-phase4-plan.md).

Done (`b1550ee4`, `8f6ffff2`, `913aec75`, `079410f6`, `6a655393`,
`70bbf404`, `8c85cc7e`, `71326688`, `de03175b`):

- Selecting a food opens a portion sheet with amount, unit, meal slot,
  notes, live macros and a pinned Log button. Nutrition details open
  inside the sheet; Back keeps the portion edits.
- After logging from Diary Add Food, the sheet closes and the Diary
  scrolls to the highlighted new entry. Logging from the Search tab
  keeps the tab, query and scope. Only single-food logs from the portion
  sheet get a toast with Undo; meal and one-off logs keep their own
  confirmation.
- Search and Diary Add Food both use native `.searchable` and scopes.
  Recents show the last-used portion and open the sheet prefilled, with
  quantity shortcuts that don't log on tap. The row quick-add chips are
  gone. Recent meals still open the Meals sheet.
- Like the web, Barcode is a scope in both hosts. It reuses the search
  field for typed lookup, and the camera starts only when you tap Scan.
  A match opens the portion sheet directly, with the Open Food Facts note
  when provided. No match offers Create with AI or Enter manually for a
  one-off log; no custom food is saved and no barcode is carried into the
  log.
- The `FoodShow` logging reducer became `FoodLogCreate`; `FoodShow` is
  now read-only. `Ui/` gained `MacroSummary` and `Toast`. The
  session-guarded `LogUndo` client uses the existing log delete endpoint.
  Removed `FoodSearchQuickAdd` and the custom-food barcode plumbing.
- The UI fixture now covers a known barcode hit alongside misses, counts
  log delete attempts and can fail a delete once to exercise Retry. No
  backend or API contract changes.
- Simulators cover typed lookup; camera scanning still needs QA on a
  physical device.
- Deviation: on iPad, toolbar `.searchable` outlived the popped Add Food
  page and left search on the Diary root, so regular-width Add Food hosts
  a `UISearchBar` with a segmented scope picker inside its content. The
  Search tab and compact Add Food keep `.searchable`.
- `Notice` now identifies its text rather than the whole label, and hides
  its decorative icon from VoiceOver.
- Verified on `de03175b` (Xcode 27.2):
  - A clean Debug build has 0 app-source warnings, and 257 unit tests pass.
  - 110 script tests and 40 fixture tests pass. SwiftFormat reports 0/162
    files need changes; SwiftLint strict reports 0 violations.
  - `just test-frontend-ios-ui-all` passed 25/25 per family across four
    simulators (iPhone 13 mini, iPad mini), 13m43s wall clock.
  - Visual check from journey screenshots on iPhone 13 mini and iPad mini,
    light and dark: portion sheet with the Open Food Facts note, toast and
    Undo error, highlighted row on a clean Diary root after Log and Back,
    barcode not-found actions. AX3 and VoiceOver were not checked.
  - Not run: camera scanning (needs a physical device), the simulator
    "camera unsupported" message.
  - Known, pre-existing: TCA runtime warnings for actions reaching a removed
    Meals editor and the login child after sign-in; they also appear on the
    Phase 3 sign-off run.

### Phase 5: Diary

- Compact summary: calorie ring or bar, remaining calories, and three macro
  bars. Tap to switch between grams and percent. Goals and Nutrition move
  into the toolbar or a menu.
- Meal slot sections:
  - swipe to delete with Undo;
  - context menu: Edit, Move to slot, Copy to today, Delete;
  - "Repeat latest" inline in empty slots, showing the source date before
    confirming.
- Swipe between days, plus the date picker. Show skeleton rows while a day
  loads, keeping the header in place.
- Haptics for log, delete and undo.

Detailed plan and design decisions: [ios-phase5-plan.md](ios-phase5-plan.md).

Done:

- Compact calorie bar and tappable grams/percent macros. Nutrition and More
  (Edit goals, Manage meal slots) live in the Diary root toolbar, not pushed pages.
- Meal sections use a native `List`. Only the date header handles day swipes;
  changing days keeps it fixed above the `diary.skeleton` loading placeholder.
- Row swipe/full swipe and context-menu Delete hide the row immediately.
  Undo restores locally before the deferred DELETE; timeout, dismiss,
  replacement and background commit it once. Failure offers explicit Retry.
- Context menus offer Edit, Move to enabled slots and Copy to Today where
  eligible. Move highlights the destination row; Copy has Undo.
- Toast kinds map feedback separately from appearance, including Delete impact,
  success and error haptics. Background commit is best effort, not a durable queue.
- Deviations: Diary Add Food uses inline search on every width (Search keeps
  `.searchable`); deletion records are `[Record]` to avoid a package/project
  change; Move is named `moveRow(id:toSlot:)` for lint. Highlights survive a busy
  Move awaiting local apply, but reject deletion-owned IDs; Delete clears a
  queued highlight so Undo cannot revive it.
- Verified on the Phase 5 docs commit (Xcode 27.2, iOS 26.5 simulators):
  - Debug build has 0 app-source warnings, and 308 unit tests pass (257 before
    Phase 5).
  - 110 script tests and 50 fixture tests pass. SwiftFormat reports 0/168
    files need changes; SwiftLint strict reports 0 violations.
  - `just test-frontend-ios-ui-all --clean` passed 29/29 per family across four
    simulators (iPhone 13 mini, iPad mini A17 Pro): 158.7 s cold build, 17m10s
    wall clock.
  - Simulator visual QA on iPhone 13 mini and iPad mini, light, dark and AX3:
    root, history, skeleton, context menu, Move menu, swipe Delete, toasts and
    pushed editor pass. The empty large-title space above the date row was
    removed. Known: at AX3 on iPhone the system Move submenu cuts off its last
    item, which you reach by scrolling the menu; native toolbar buttons report
    36 pt AX frames (system hit regions not measured).
  - Not run: iPad landscape (the simulator stayed portrait), the toast at
    scroll end, busy-row spinner visuals, physical haptics, VoiceOver
    usability and camera scanning.
  - Open: twice during Step 4b, an iPad Add Food journey waited minutes for the
    app to go idle. It did not reproduce in 10 focused reruns or the two later
    full runs; the cause is unknown.

### Phase 6: Remaining screens

- Settings becomes a list of drill-downs: Goals, Meal slots, Account & API
  keys, Server, Sign out. Each editor has a single Save.
- Library Meals uses normal stack navigation with system Back.
- Library lists: `.searchable` and swipe actions.
- Meal editor and assistant: pinned primary actions, consistent states, and
  clear draft → review → confirm steps.

Detailed plan and decisions: [ios-phase6-plan.md](ios-phase6-plan.md).

Done (`feda952a`, `1d4b4abb`, `a0c40d6f` and the guards/docs step):

- Settings is a root list of drill-downs. Goals and slots have separate reducers,
  independent loads, one toolbar Save and guarded Back. Saved delivery removes
  only the matching editor. Diary shortcuts preserve protected drafts and requests.
  API Keys stays pushed. Sign out confirms.
- Foods has swipe Delete. Meals has search and swipe Edit/Delete in every host.
  Deletes confirm, invalidate old loads and stay locked through delegate delivery.
  Delete errors survive refresh; neither list retries DELETE automatically.
  Foods refreshes after an uncertain delete; Meals requires an explicit refresh.
  The fixture counts authenticated delete attempts, including 404s.
- Custom-food edit pushes from detail; manual create stays a sheet. FoodEditor
  has toolbar Save, guarded Back/Cancel and discard confirmation. Serving changes
  mark the draft dirty. Assistant review is titled "Review Custom Food"; discarding
  it allows reviewing the same draft again. Ad-hoc review also guards Back.
  Ad-hoc Review and the assistant composer stay above the keyboard. Assistant
  states use `ContentState` and `Notice`.
- Deviations and fixes: Settings effects use editor identity so moving a protected
  editor keeps its request. The nested custom-food push was retained after focused
  phone and tablet acceptance. Ad-hoc review gained keyboard Done on iPhone; its
  screen identifier moved onto the Form to preserve the pinned button identifier.
- Source guards require each editor Save identifier once, in a confirmation
  toolbar Button, not a Form or its helpers. Settings root has no Save.
- Per-step verification (focused UI journeys only, per AGENTS policy; no full
  suite runs):
  - `feda952a`: 324 unit, 110 script and 50 fixture tests; 0 app-source warnings,
    SwiftFormat 0/171 and SwiftLint 0. iPhone 13 mini 7/7; iPad Air 1/1.
  - `1d4b4abb`: 339 unit, 110 script and 53 fixture tests; 0 warnings,
    SwiftFormat 0/171 and SwiftLint 0. iPhone 13 mini 4/4; iPad Air 1/1.
  - `a0c40d6f`: 354 unit, 110 script and 53 fixture tests; 0 warnings,
    SwiftFormat 0/172 and SwiftLint 0. iPhone 13 mini 4/4; iPad Air 3/3.
- iOS 26 notes: dismiss the iPhone sign-out dialog by tapping outside (no Cancel
  button). Meals drawer search shows Close on iPhone; iPad search keeps focus
  after keyboard dismissal until the next touch.
- Verified on `cc825711` (Xcode 27.2, iOS 26.5 simulators): 354 unit tests, 115 script and 53 fixture tests, 0 app-source warnings, SwiftFormat 0/172, SwiftLint strict 0. UI acceptance is the focused per-step runs above; no full-suite run. Not done: manual light/dark/AX3/VoiceOver pass on the changed screens, iPad Diary Meals-sheet search by hand, camera scanning.

### Phase 7: Verification

- Unit tests and SwiftLint/SwiftFormat pass, as do the trimmed UI journeys on
  iPhone mini and iPad against the loopback fixture.
- Repeat the Phase 0 screenshots and tap counts and record the comparison.
- Check Dynamic Type, dark mode, VoiceOver labels and 44 pt touch targets on
  the changed screens.
- Record what ran against which revision. Don't carry older passes forward.

## Out of scope

- Offline logging (it may come back later as its own feature).
- macOS client.
- Backend or API contract changes, unless a later phase needs a new endpoint
  (for example, move-to-slot). If one does, raise it separately first.
