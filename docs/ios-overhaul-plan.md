# iOS Overhaul Plan

Status: Phases 0–2.5 done. Covers `frontend-ios/` UX, UI and code quality.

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
  `.numberPad`); remove it in Phase 3 or 4. UI runs rebuild from scratch
  each time because `ui_test.py` puts Derived Data in the result directory;
  reusing one location would save about 4 minutes per run.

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

### Phase 4: Logging flow

- **Search stays a full root tab.** Diary Add Food opens the same full
  search page with the slot's date and meal fixed, not a quick sheet.
  - Use `.searchable` with native scopes.
  - Recents come first. Each recent row shows its default portion.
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
  and typed digits as the fallback. "Not found" leads into custom food
  creation with the barcode already filled in.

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

### Phase 6: Remaining screens

- Settings becomes a list of drill-downs: Goals, Meal slots, Account & API
  keys, Server, Sign out. Each editor has a single Save.
- Library Meals uses normal stack navigation with system Back.
- Library lists: `.searchable` and swipe actions.
- Meal editor and assistant: pinned primary actions, consistent states, and
  clear draft → review → confirm steps.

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
