# iOS Phase 4: logging flow, detailed plan

Parent plan: [ios-overhaul-plan.md](ios-overhaul-plan.md), Phase 4. Base
revision: `911d4dff` on `feature/ios-overhaul` (221 unit tests, 109 script
tests, 21 UI journeys per family, 0 app-source warnings). Orchestration notes
and inventories are in `/private/tmp/calco-orch/p4/` (not committed).

Phase 4 makes logging a food a bounded sheet, adds a toast with Undo, moves
Search onto `.searchable` with recents first, and adds camera barcode
scanning. **No backend or API contract changes.**

## Decisions

| Question | Decision |
| --- | --- |
| Where does logging happen? | A **portion sheet** (`FoodLogCreate`) opened from every food selection: catalog result, recent, barcode hit. It has amount, unit, meal slot, notes, live macros (`MacroSummary`), quantity shortcuts and a pinned Log button. |
| Full food details | One tap away **inside the sheet**: a "Nutrition details" row pushes a read-only `FoodShow` page in the sheet's own `NavigationStack`. Back returns to the portion with the amount kept. `FoodShow` is no longer pushed on the Diary or Search stacks and has no log form. |
| After Log | Success haptic and the sheet closes. From Diary Add Food: pop back to the Diary root, show the new entry highlighted and scrolled into view. From the Search tab: stay in Search (query and scope kept). Either way, a toast "Logged <name>" with **Undo**. |
| Cancel | Closes the sheet only. Add Food's path, the Search query and scope, and the Diary date and slot stay as they were. |
| Which logs get the toast | Only single-food logs from the portion sheet. Meal logs (MealFlow) and one-off (ad-hoc) logs keep their current confirmation; they can adopt the toast later. |
| Undo | `DELETE /api/logs/{id}` (exists) through a new session-guarded `LogUndo` client. Success delivers the existing editor-delete mutation (`DiaryMutationDelivery(generation:editor: .deleted(...))`) for the log's own date, so the Diary drops the row if visible and otherwise only invalidates that date. A 404 counts as success; 401 expires the session. On failure the toast becomes an error with Retry. Completions from an older session generation are ignored. |
| Search UI | `.searchable(placement: .navigationBarDrawer(displayMode: .always))` plus `.searchScopes(activation: .onSearchPresentation)` replace the hand-built field and segmented picker, in both hosts (Step 0: with `.automatic` placement the pushed Add Food page has no field on iPhone). The scope bar shows while the field is focused, including with an empty query; unfocused, the page shows recents without it. Scopes stay All, History, Custom, Barcode, in **both** hosts (the web offers Barcode from Diary Add Food too). Empty query shows recents first. |
| Barcode typing | The native search field is the barcode input in the Barcode scope, like the web swapping its field: prompt "Enter barcode", the keyboard Search key looks it up, non-digits are stripped (`BarcodeInput`), and the query and barcode texts are kept separately per scope. The system search keyboard can't be a number pad (Step 0), so digits come from the 123 key or number row. The Scan button, camera and lookup states sit in the content below. |
| Recent rows | Show the last-used portion (`RecentLogItem.quantity`) under the name. Tapping opens the portion sheet prefilled with it; `topQuantities` become shortcut chips in the sheet. The per-row quick-add chip strip and `FoodSearchQuickAdd` are deleted. Recent meals keep opening the Meals sheet with that portion. |
| Ad-hoc recents | None exist: the backend excludes ad-hoc logs from recents (`backend/src/journal/food_log/app/history.rs:961`). The quick-add ad-hoc fallback goes with `FoodSearchQuickAdd`. |
| Barcode, entry point | Same as the web: a **Barcode scope** in Search. Typed lookup is always available. A **Scan** button starts the camera inline only when tapped; it becomes Cancel while active. |
| Barcode, camera | VisionKit `DataScannerViewController` in a representable. EAN-13 (covers UPC-A), EAN-8, UPC-E. Accept a code after two matching detections within 1.5 s, then stop the camera, fill the field and look it up. Stop on Cancel, leaving the scope, disappearance and backgrounding. Check `isSupported` and `isAvailable` on tap. Unsupported, unavailable or denied shows a message (denied adds an "Open Settings" action); typed lookup stays. `NSCameraUsageDescription` is added to all three Info plists. |
| Barcode, found | Opens the portion sheet immediately (no result card), with the lookup note ("Imported from Open Food Facts") shown in the sheet. |
| Barcode, not found | Matches the web: "No food found for that barcode." plus "Create an ad-hoc food log" with **Create with AI** and **Enter manually**, presented as the existing `foodCreation` sheet (`FoodLogCreateAdHoc`). The barcode is not carried into the one-off log (the web doesn't either). No saved custom food and no backend barcode field. The current "Create a custom food draft" path is removed, and with it the custom-food barcode plumbing (`FoodCreationEntry.barcode`, `FoodEditor.initialBarcode` and its "not stored" notice, the assistant's custom-food `initialBarcode`). |
| Barcode validation | Keep the native 4–24 digit sanitisation (`Data/BarcodeModels.swift`). It matches the backend rule. |
| Toast | `Ui/Toast.swift`: a bottom overlay hosting a `Notice` (action + dismiss). One host: `WindowRoot.Content` overlays the `TabView`, above the tab bar and safe area. State lives in `WindowRoot.State.toast`. The 6 s auto-dismiss uses the TCA `continuousClock` with a cancel ID; it is cancelled on replacement, dismiss and while Undo is in flight, restarted after Undo finishes or fails, and an expiry only clears the toast whose ID it was started for. One VoiceOver announcement and one haptic per state transition, driven from the reducer state, not from view renders. The toast only appears after the sheet has closed, so it is never under a sheet. |
| `MacroSummary` | `Ui/MacroSummary.swift`, generic (label, value, colour per item; no domain types). Users: the portion sheet and the MealLog sheet preview. The macro colour mapping stays in `View/Diary.swift`. |
| Haptics | `.sensoryFeedback(.success)` when a log toast appears and when Undo succeeds. `.error` when a log or undo fails. |
| Prefilled portion | A recent row passes `initialQuantity`; it wins over the food default and **skips** the last-used fetch. Catalog results and barcode hits keep today's behaviour: food default, then the async last-used prefill unless the user has edited. |
| Identifiers | New sheet identifiers use `foodLog.*` (`foodLog.sheet`, `.cancel`, `.details`, `.submit`, `.shortcut.<amount>.<unit>`, `.lookupNote`). `FoodLogForm` keeps its shared `foodDetail.*` field identifiers because MealLog and the log editor use the same form; UI helpers take the scope as a parameter. The read-only details page keeps `foodDetail.*` for its header and nutrition. Changed UI journeys are rewritten in the step that breaks them. |
| Tab switch with a sheet open | The sheet captures its own date and slot when presented, so `WindowRoot.selectTab(.search)` updating the Search context does not change an open sheet. |

## Ground rules

1. Keep each step's scope. Reducer, state and action changes are allowed in
   the files the step lists; anything else needs an orchestrator decision.
2. Preserve idempotency: one key per logical request, reused on Retry, new on
   edit. Never auto-retry. Keep the generation/session-expiry guards.
3. `Ui/` stays generic: no `String(localized:`, no TCA, no domain types. A new
   primitive needs two users (`scripts/test_design_system.py` enforces it).
4. Localize every new string in `Resources/Localizable.xcstrings` (English
   only, matching existing entries). Remove keys that become unused, except
   the `barcode.*` keys this phase reuses.
5. Naming per `frontend-ios/AGENTS.md`: no `View`/`Feature` suffixes, unique
   basenames, reducer + view in one file, `@SwiftUI.State` inside `Content`.
   Use `git mv` when a file is renamed so history follows.
6. Concurrency: no `@unchecked Sendable`, `nonisolated(unsafe)` or
   `@preconcurrency`. Swift 5 language mode stays.
7. Delete tests that only protect removed behaviour; adapt the rest. Follow
   `docs/testing.md`.
8. Labels for icon-only controls; 44 × 44 pt targets; Dynamic Type safe.
9. Subagents don't commit, don't run UI tests and don't touch `CalCo UI *`
   simulators. Format only the files you changed.

## Commands

As in [ios-phase3-plan.md](ios-phase3-plan.md#commands). Subagents build on
iPhone 17 `D899DC34-E202-42C9-A40A-D84CE4501AD8` with their own Derived Data
under `frontend-ios/build/p4-*`. The unit-test pass line becomes
`Executed N tests, with 0 failures`, where N is reported per step.

## Steps

### Step 0: `.searchable` spike (done)

Findings (screenshots in `/private/tmp/calco-orch/p4/spike/`), now fixed in
Decisions: `.navigationBarDrawer(.always)` is needed for a field on the pushed
iPhone page; `.onSearchPresentation` shows scopes once focused, none shows
them unfocused; `.keyboardType` doesn't affect the search field; the field is
`app.searchFields.firstMatch` and scopes are
`app.segmentedControls["scopeBar"].buttons["<Scope>"]`; an
`.accessibilityIdentifier` on `.searchable` does not reach the field.

Original questions:

On the iPhone 17 and iPad mini simulators, in a scratch branch or stash,
answer with screenshots:

1. In a pushed page (Diary → Add Food) and a tab root (Search), where does the
   search field sit on iOS 26 iPhone and iPad? Do `.searchScopes` show with
   `activation: .onSearchPresentation` and `.onTextEntry`? Which one keeps
   scopes visible with an empty query (recents) without tapping the field?
2. Can the Barcode scope reuse the search field as the barcode input
   (`.keyboardType(.numberPad)` effect, `.onSubmit(of: .search)`)? If not, the
   Barcode scope shows its own numeric field in content.
3. How XCUITest finds the field (`app.searchFields`) and scope buttons, so the
   journeys can be rewritten.

The findings become fixed decisions in this document before Step 3.

### Step 1: Portion sheet

Files: `Page/Food/FoodShow.swift` → `git mv` to `Page/FoodLog/FoodLogCreate.swift`
(reducer renamed `FoodLogCreate`), new read-only `Page/Food/FoodShow.swift`,
`Ui/MacroSummary.swift`, `App/WindowSheet.swift`, `App/DiaryTab.swift`,
`App/SearchTab.swift`, `App/NativeWindowRuntime.swift` (client wiring),
`Store/CalCoFoodDetailServiceAdapter.swift`, `Data/FoodDetail.swift`,
`Data/LogSubmission.swift`, `Page/Meal/MealShow.swift` (MealLog preview only),
`Resources/Localizable.xcstrings`, `Tests/FoodDetailTests.swift` →
`git mv` `Tests/FoodLogCreateTests.swift`, `Tests/FoodDetailLastUsedTests.swift`
→ `git mv` `Tests/FoodLogCreateLastUsedTests.swift`, `DiaryTabTests`,
`SearchTabTests`, `WindowRootTests`, UI journeys.

- `FoodLogCreate.State` adds `initialQuantity: NutritionQuantity?`,
  `shortcuts: [NutritionQuantity]` and `lookupNote: String?`. The load applies
  `initialQuantity` instead of the food default when given.
- Shortcut chips (`foodLog.shortcut.<amount>.<unit>`) set amount and unit;
  they never submit.
- Content: `NavigationStack` with Cancel (`foodLog.cancel`), the food name and
  brand, the date as text, `FoodLogForm` (slot, amount, unit, notes),
  `MacroSummary` (energy, protein, carbs, fat), a "Nutrition details" row
  (`foodLog.details`) pushing `FoodShow`, and `PinnedActionBar` Log
  (`foodLog.submit`). Loading and failure use `ContentState`. Inline failure
  `Notice` with Retry, as today. Large detent; `interactiveDismissDisabled`
  while submitting. Sheet identifier `foodLog.sheet`.
- `FoodShow` becomes a plain view of a loaded `FoodDetail` and the current
  preview: header, lookup note, servings, full nutrient table. No reducer and
  no log form.
- Keep every protection `FoodShow` has: account, generation, presentation
  ID, request context, idempotency key and the pending-delivery latch. The
  sheet can't be dismissed (Cancel disabled, `interactiveDismissDisabled`)
  from submit until the `.logged` delegate has been delivered.
- The adapter keeps the decoded row: `CreatedFoodLog` gains `log: FoodLog`
  (the adapter already has it from `createLogRaw`). `FoodLogSubmissionSuccess`
  and `.logged` carry it, and the tabs deliver
  `DiaryMutationDelivery(generation:drafts: [], logs: [log])`. Add a
  logs-only initializer if it reads better; don't invent a draft.
- `WindowSheet` gains `.foodLog(FoodLogCreate)` (Library has no food-log
  entry point, so it only needs the exhaustive `switch`). `DiaryTab.Path` and
  `SearchTab.Path` drop `.foodDetail`. Food selection presents the sheet.
- Both tabs handle `.foodLog(.delegate(.sessionExpired))`: clear the sheet and
  bubble the captured generation, as they do for MealFlow.
- Rename the dependency (`foodDetailClient` → `foodLogCreateClient`) in
  `NativeWindowRuntime`.
- On `.logged`: the tab closes the sheet. DiaryTab also clears the path when
  the sheet came from Add Food. Both emit a delegate for Step 2's toast
  (in this step the tabs only close and deliver).
- MealLog's preview adopts `MacroSummary`.
- Rewrite the UI journey `testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes`
  for the sheet (still: one POST, historical date, breakfast, 150 g; now no
  manual Back afterwards), the food-detail part of
  `testSearchBarcodeNutritionAndRecentsJourney`, and parameterize the shared
  helpers `selectFanoutGramUnit`/`assertFanoutBreakfastSelection` so the
  MealLog journey keeps working.

### Step 2: Toast, Undo, Diary highlight, haptics

Files: `Ui/Toast.swift`, `App/WindowRoot.swift`, `App/DiaryTab.swift`,
`App/SearchTab.swift`, `App/WindowModels.swift`, new `Store/LogUndoClient.swift`
(or next to the existing logs client), `App/NativeWindowRuntime.swift`,
`Page/Diary/DiaryDay.swift`, `Component/Diary/DiaryEntries.swift`,
`Resources/Localizable.xcstrings`, tests, fixture
(`log_delete_attempts` counter, optional `fail_log_delete_once`).

- `WindowRoot.State.toast: LogToast?` with id, message, tone, log id and
  date, generation, and phase (`shown`, `undoing`, `undone`, `undoFailed`).
  DiaryTab and SearchTab send `delegate(.foodLogged(FoodLog))`; `WindowRoot`
  sets the toast and starts the timer (see Decisions: Toast).
- Undo: `LogUndo` client deletes with the captured request context; success
  sends the editor-delete delivery to DiaryTab. Undo is single-flight.
  Retry on failure. Stale-generation completions are dropped.
- Diary highlight: entry rows get `.id(log.id)` (today they only have an
  accessibility identifier). `DiaryDay.State.highlightedLogID` is set by
  DiaryTab after an Add Food log whose date is the selected date. The view
  scrolls (`ScrollViewReader`, `.center`) once the row is in the hierarchy
  (the fanout applies `applySavedLog` before its refresh, so it normally is),
  tints it for 2 s via a cancellable clock effect, then clears. A newer
  highlight cancels the older timer.
- Identifiers: `toast`, `toast.message`, `toast.undo`, `toast.dismiss`.
- New UI journey: Add Food → log → Diary shows the highlighted row → Undo →
  row gone (one POST, one DELETE).

### Step 3: Native search and recents

Files: `Page/Food/FoodSearch.swift`, `Component/Food/FoodSearchQuery.swift`,
`Component/Food/FoodSearchHistory.swift`, delete
`Component/Food/FoodSearchQuickAdd.swift`, `Data/FoodSearchModels.swift`,
`App/DiaryTab.swift`, `App/SearchTab.swift`, `App/NativeWindowRuntime.swift`
(remove `searchQuickAddClient`), `Resources/Localizable.xcstrings` (remove
only component-only `search.quickAdd.*` keys; `search.quickAdd` is still used
by `Store/LogSubmissionService.swift`), tests, UI journeys.

- `.searchable` + `.searchScopes` per Decisions. UI tests query the field
  with `app.searchFields.firstMatch` (drop `search.field`) and scopes via the
  `scopeBar` segmented control. Keep the 300 ms debounce,
  stale-response rejection, category suggestions and the logging-context
  line for Add Food. Barcode is in both hosts' scopes.
- Recent rows: name, brand, last-used portion and date. Tap opens the portion
  sheet with `initialQuantity = item.quantity` and
  `shortcuts = topQuantities` (or `[item.quantity]`). Remove the chip strip,
  `quickAdd` actions, the quick-add notices and `FoodSearchQuickAdd`.
- Rewrite `testNativeDiaryAddFoodQuickAddReturnsToHistoricalDayWithOneWriteAndRead`
  (recent → sheet → shortcut → Log → back on the historical Diary day, one
  write and one read), the helper `quickAddHistoricalBreakfastApple` and its
  journey `testNativeDiaryEditorSaveFreshQuickAddedRowAppliesOnce`, the
  search parts of `testSearchBarcodeNutritionAndRecentsJourney`, and every
  `search.field`/`search.scope` selector in helpers.

### Step 4: Barcode scanning

Files: `Page/Food/FoodSearch.swift`, `Component/BarcodeScan.swift`, new
`Component/BarcodeCamera.swift` (representable, `@MainActor` coordinator),
new `Data/BarcodeConfirmation.swift` (pure two-detection rule),
`Page/CustomFood/CustomFoodCreate.swift` (`FoodCreationEntry`: `.assistant(purpose:)`,
`.adHocLog`, and `.editor` replacing `.barcode(String)`),
`Component/FoodEditor.swift` and `Component/FoodAssistant.swift` (remove
custom-food barcode plumbing), `App/SearchTab.swift`, `App/DiaryTab.swift`,
`App/LibraryTab.swift` (`.barcode("")` → `.editor`), `Config/Info-Debug.plist`,
`Info-Release.plist`, `Info-Test.plist`, `Resources/Localizable.xcstrings`,
fixture (+ its Python tests), `CustomFoodCreateTests`, `LibraryTabTests`,
`SearchTabTests`, new `BarcodeConfirmationTests`, `BarcodeScanTests`.

- Barcode scope pane (the search field is the input, Search key looks up):
  Scan or Cancel, inline camera with a centred guide and "Center the barcode on the
  guide." Camera states per the Decisions table. On Scan: check
  `DataScannerViewController.isSupported`, then
  `AVCaptureDevice.authorizationStatus(for: .video)` (request if
  `.notDetermined`; denied or restricted shows Open Settings), then
  `isAvailable`. The coordinator turns recognized items into `String`s on the
  main actor; no VisionKit objects leave it.
- The detection confirmation (two matches within 1.5 s) lives in a pure,
  unit-tested type with an injected clock; the representable only forwards
  recognized payloads.
- Found → portion sheet with `lookupNote`. Not found → the web's ad-hoc
  section; Create with AI → `.assistant(purpose: .adHocLog, barcode:)`;
  Enter manually → new `.adHocLog` entry. Both use the fixed date and slot in
  Add Food. Remove the found-result card, `createBarcodeDraft` and the
  custom-food draft handoff.
- Fixture: a known barcode for `qa-apple` (found) beside the current 404.
- UI journey: typed barcode found → sheet; typed unknown → ad-hoc actions.
  Camera is device-only QA.

### Step 5: Guards, docs, verification

- `scripts/test_design_system.py`: add `MacroSummary` and `Toast` to the
  reuse map; `Toast` may have one host file (`WindowRoot`) — record the
  exception with a reason.
- Update `docs/ios-overhaul-plan.md` (Phase 4 done, with verification),
  `docs/qa-runbook.md` (native barcode: camera on a physical device,
  simulators test typed lookup), and the iOS README if commands change.
- Orchestrator: clean build, unit tests, scripts, lint, full UI suite on four
  simulators, manual pass of the sheet, toast and barcode pane on iPhone 13
  mini and iPad mini in light, dark and AX3.

## Design handoffs and resolutions (orchestrator)

Per-step designs: `/private/tmp/calco-orch/p4/step2-design.md`,
`step3-design.md`, `step4-design.md`; ready-made, type-checked pieces:
`barcode-confirm/BarcodeConfirmation.swift` (+ tests), `barcode-camera/BarcodeCamera.swift`,
`toast/Toast.swift`, `step4-strings.json`. Cross-check: `designs-crosscheck.md`.
Where a design and these resolutions disagree, the resolutions win.

1. Ad-hoc logs (including barcode recovery) never enter the toast. They keep
   their current confirmation and deliver authoritative rows once. A Diary
   ad-hoc success pops Add Food; Cancel leaves it.
2. Signatures are frozen: tabs emit `.foodLogged(FoodLog, presentation:)`
   (Step 1); `FoodSearch.Delegate.selectedFood(id:date:mealSlot:generation:initialQuantity:shortcuts:lookupNote:)`.
   Step 4 changes only the barcode producers.
3. One presentation gate in each tab: a new sheet may be presented only when
   `sheet == nil && pendingFoodLogFeedback == nil`, for every entry point
   (food, meal, food creation). Session expiry clears the latch.
4. Step 3 refreshes recents once after the authoritative mutation on a
   portion success in All/History, independent of dismissal or the toast.
5. Barcode text: `.queryChanged` writes only the active scope's buffer; the
   Search key and `search.barcode.lookupButton` both send `.searchSubmitted`;
   the scanner writes validated text straight into `BarcodeScan`. Step 3
   keeps the legacy result/404 routes; Step 4 removes them.
6. Barcode hits and misses route to the tab in the same reducer turn as the
   lookup result where possible; otherwise the handoff carries a consumed-once
   token and the captured context, checked when the tab accepts it.
7. The camera stops on tab departure (both `WindowRoot` tab-change routes),
   on Cancel, scope change, disappearance and backgrounding, and before any
   sheet covers the scanner.
8. A 401 on the log-only ad-hoc write closes the sheet and expires the
   session through both hosts.
9. Step 3 owns the native UI-test helpers (`searchField`, `focusSearchField`,
   `selectSearchScope`, `submitNativeSearch`) and migrates every selector,
   including Step 2's journeys. Step 4 only adds `submitBarcode`.
10. Step 2 adapts `isDiaryScreenReturned()` and the explicit-log journey so a
    highlighted row at the Diary root counts as "returned".
11. The string catalog is merged by key. `toast.dismiss` is its own key.
    Step 4 swaps the barcode field to `barcode.field` ("Enter barcode")
    atomically; retained keys stay (`search.quickAdd`, `search.retry`).
12. Shared files change additively: later steps keep earlier steps' toast
    tests, undo client wiring, `WindowModels` types and fixture diagnostics.
13. Denied camera access shows Open Settings; no barcode is carried into
    either recovery route; a hit opens the sheet automatically with the
    note. The simulator "camera unsupported" check is a manual smoke, not a
    UI journey. Scopes are hidden until the field is first focused and may
    stay visible after the keyboard is dismissed; that's fine.
14. Toast placement is the single `WindowRoot` overlay; an inset fallback
    only after simulator evidence. The design-system audit entry for `Toast`
    (single-host exception, `App/WindowRoot.swift`) moves into Step 2, when
    the file appears. Narrow edits outside a step's file list that a design
    names are approved if they serve that step.
15. Guarantee: the toast appears only after the originating sheet has been
    dismissed. A later modal may cover it; returning doesn't re-announce it.

## Test plan

Written by the test-plan subagent and corrected against the Decisions above.
Where it and the Decisions disagree, the Decisions win.

Scope: `frontend-ios/`, covering the five steps in `docs/ios-phase4-plan.md`. Tests prove user-visible transitions, emitted mutations, async ordering/guards, and real fixture writes; do not add constructor/field-assignment tests. All UI journeys use the isolated `NativeCompletionQAMockServer.py`, not a real backend. Camera capture is manual, physical-device QA only.

### Step 0 gate: `.searchable` spike

**Do not freeze Step 3 UI selectors or scope gestures until the spike is recorded for iOS 26 on iPhone 17 and iPad mini, in both hosts (Diary → Add Food and Search root).** Record whether `.searchScopes` with `.onSearchPresentation` or `.onTextEntry` exposes scopes while recents are shown; how XCUITest finds the native search field and scope buttons; and whether Barcode can use the `.searchable` field as a number pad / submit target or needs a separate numeric content field. The test logic below assumes small helpers such as `searchField()` and `selectSearchScope(_:)`; implement their selectors from the spike. Mark those selector assertions blocked until then.

---

### Step 1 — portion sheet and read-only details

#### A. Existing unit tests: disposition

**Rename** `frontend-ios/Tests/FoodDetailTests.swift` to `FoodLogCreateTests.swift` with `git mv`; migrate its TestStore from `FoodShow` to `FoodLogCreate`. The former is now read-only and has no logging reducer.

- **Adapt/keep** `testSubmitSuccess` as the main success story: assert the single create-client call/request and receive `.delegate(.logged(foodLog, ...))` containing the exact returned `FoodLog`, not only submission metadata.
- **Fold into** that success story: `testSubmitSuccessCallsCallbackWithContext` (same success contract, but useful request-context assertions) and `testSubmitTrimsNotes` (assert trimmed notes in the captured request). Do not retain three near-identical success tests.
- **Adapt/keep** `testRetryAfterFailureReusesKey` as `testRetryAfterFailureReusesKeyAndRetainsEditedPortion`: fail once, assert visible error and amount/unit/slot/notes survive, tap explicit retry, assert exactly two client calls with the *same* idempotency key and no third/automatic call.
- **Keep** `testEditAfterFailureUsesNewKey`; retain the behavior that editing after a failure clears the error and the next logical request gets a new idempotency key. **Delete** duplicate `testEditedPayloadUsesNewIdempotencyKey` after folding any unique assertions into this one.
- **Adapt/keep** `testSubmitFailureKeepsFormAndKey` only if it retains an assertion not folded into the retry story; otherwise delete as duplicate. **Fold** `testSubmitFailureIsExposedForDisplay` into the failure/retry story (state is failed, not busy, and a retry remains available). **Fold** `testSubmitFailureClearsWhenFieldEdited` into the edit/new-key story.
- **Keep** `testConcurrentSubmitIsGuardedWhileInFlight` with its held client: repeated Submit while the sheet is busy must make one client call, then one `.logged` delegate.
- **Keep/adapt** `testBusyRemainsLatchedBetweenSettlementAndLoggedDelegate`: the parent must not dismiss before the one `.logged` delivery is processed; assert the delivered `FoodLog` and busy transition.
- **Delete** `testSubmitIsIdempotentAfterSuccess`: after success the sheet closes, so a second Submit is not a caller-reachable action; the in-flight guard covers the real double-tap risk.
- **Keep** `testInvalidAmountBlocksSubmit` and `testValidateLogAmountRejectsInvalidValues`; remove duplicate `testAmountValidationBlocksSubmit`. The invalid submit must call the client zero times; keep the pure validation cases because they cover invalid inputs, not field assignment.
- **Keep/adapt** `testLoadSuccessAppliesDefaults`, `testLoadFallsBackToFirstServing`, and `testLoadHalfDefaultNeverMixesFields`: these cover user-visible default/fallback behavior. Do not add tests for a state initializer returning supplied values.
- **Keep** `testLoadFailure`; **adapt** `testLoadUnauthorizedCallsSessionExpired` and `testSubmitUnauthorizedCallsSessionExpired` to the new localization/domain names and confirm the session-expired delegate is still emitted.
- **Keep** `testNutritionPreviewWhenDataSufficient` and `testNutritionPreviewNilWhenInsufficient` as portion-sheet preview behavior (a valid quantity scales available nutrients; invalid/insufficient input does not invent a preview). The UI’s generic macro rendering is checked in the journeys/manual pass, not with constructor tests.
- **Keep/adapt** `testLoadWhileSubmittingIsNoOpAndSettlementApplies`: details push/back or sheet reappearance can re-trigger the real load lifecycle while a write is held. Preserve the held-write ordering assertion; do not expand it into a synthetic no-op test.

`FoodDetailLastUsedTests.swift` → `git mv` `FoodLogCreateLastUsedTests.swift`. **Keep** its six tests: catalog results and barcode hits still prefill from the last-used fetch (see Decisions: Prefilled portion). **Add** `testInitialQuantitySkipsLastUsedFetch`: with `initialQuantity`, load applies it and the last-used client is called zero times.

**`SearchTabTests.swift`**
- **Adapt** `testSelectFoodUsesSearchStackAndLoggingKeepsDetail`: catalog selection now presents `.foodLog` in `sheet`, not `.foodDetail` on `path`; after logging assert the sheet closes, exact log mutation is delivered, and Search remains at the same root/state.
- **Keep** `testSelectedMealOpensSheetWithInitialPortionThenCloses`; Meals remains its own sheet flow.
- **Adapt** `testBarcodeFoodCreationSheetFinishesAndDismisses` in Step 4: the old `.createCustomFoodDraft` handoff is removed; not-found barcode choices enter the ad-hoc-log creation sheet, not a saved custom-food editor.

**`DiaryTabTests.swift`**
- **Adapt** `testAddFoodSelectFoodAndLogKeepsDetailOnDiaryStack`: selection opens a food-log sheet above Add Food. On success close it, pop the Add Food path to the Diary root, deliver the exact `FoodLog`, and (Step 2) set the visible row highlight. The old “path count remains 2” assertion is intentionally inverted.
- **Keep unchanged** `testDiaryRowEditorUsesCurrentLogAndDeduplicatesTopEditor`, `testDirtyEditorBackDismissesOnlyEditorAndPreservesParentRoute`, `testEditorSaveAndDeleteDeliverAuthoritativeChanges`, `testEditorSaveOnVisibleDayWaitsForAuthoritativeReadBeforeNotice`, `testOpenNutritionClampsFutureDateAndTodayChangedUpdatesIt`, `testMealsSheetOpenCloseAndLoggedMutation`, and `testChildSessionExpiryAndOpenSettingsDelegate`. They protect other route, mutation, and lifecycle behavior; `DiaryMutationDelivery.logs` should continue to reach the same fanout.

**`WindowRootTests.swift`**
- **Adapt** `testTabSwitchPreservesAllTabNavigationAndUpdatesSearchContext`: remove the obsolete Search `.foodDetail` path and `quickAdd` origin fields; preserve independent tab state and assert the updated Search date/slot plus its query/scope state.
- **Keep/adapt** `testDiaryMutationFromSearchAndLibraryReachesDiary` with a nonempty exact log delivery so the new `.logged(FoodLog, presentation:)` path is covered, not just an empty envelope.
- Keep `testDiaryOpenSettingsSelectsAccountRootAndClearsClipboardReceipt`, `testLeavingSettingsTabClearsOwnedClipboardReceiptAndRetainsPath`, `testSettingsGoalAndPreferencesWritebackReachesDiary`, `testTodayChangedFansOutSettingsThenDiaryThenOtherTabs`, and `testSessionExpiryFromEveryTabBubblesOnce` unchanged; they do not assert retired logging behavior.

**`CustomFoodCreateTests.swift`**
- Keep `testAcceptedAssistantDraftOpensEditorAndCompletionFinishesWholeTask`, `testBackFromReviewRetainsTheEditedDraft`, `testStaleGenerationAcceptCannotOpenAReview`, and `testAdHocLoggedEventIsForwardedWithAuthoritativeRows`; the custom-food task and ad-hoc log delivery remain real behaviors (make the latter’s accepted draft purpose `.adHocLog`).
- **Adapt** `testBarcodeEntryCreatesEditorWithoutAssistantHost` to assert the manual `.adHocLog` child is created without an assistant or catalog-food create call. It must no longer assert that barcode lookup opens a saved custom-food editor.

**`FoodSearchQueryTests.swift`**
- Keep `testDebounceLoadsCatalogResult`, `testEmptyQueryClearsToIdle`, `testVisibleResultsRemainWhileDebouncing`, `testScopeChangeToBarcodeCancelsCatalogWork`, `testUnauthorizedSearchEmitsCapturedGeneration`, `testStaleResponseIsIgnored`, `testSelectResultEmitsCapturedContext`, `testContextUpdatePreservesResultsAndClearsSelection`, `testRawQuerySpacesPreservedAndOnlyLatestTrimmedRequestFires`, `testTrailingSpaceSurvivesCompletedDebounceAndTypingContinues`, and `testComposedBarcodeToHistoryTypedQuerySettles`. These still prove query, cancellation, staleness, context, and generation behavior; `.searchable` is a view change.
- **Delete** `testUpdateContextIsIgnoredWhileQuickAddIsBusy`: `FoodSearchQuickAdd` and its busy state are removed in Step 3, and its old quick-add completion is no longer a user action.

**`DiaryLatestTests.swift`**: keep `testMutationInvalidatesAllDatesAndRefreshesVisibleOnce`, `testNonVisibleMutationInvalidatesWithoutFetch`, `testEditorSaveVisibleInvalidatesLatestAndRefreshesOnce`, `testEditorSaveNonVisibleInvalidatesLatestWithoutFetch`, and `testEditorDeleteNonVisibleInvalidatesLatestWithoutFetch`. Undo reuses the authoritative delete fanout; these tests continue to guard it.

**`DiaryEditorBridgeTests.swift`**: keep all ten existing stories: `testAuthoritativeSavedLogWinsOverStaleRefetch`, `testAuthoritativeDeleteTombstoneSurvivesStaleRefetch`, `testMutationNoticeIsGenerationAndDateGuarded`, `testStaleCompletionCannotMutateNewerState`, `testMutationNoticeWaitsForAuthoritativeReadCompletion`, `testMutationNoticeReadyIsRecheckedAfterRead`, `testDiaryTabProjectsNoticeOnlyAfterCompletionDelegate`, `testRealPreWriteHeldGetIsInvalidatedByOrderedFanoutBeforeAuthoritativeRead`, `testOrdinaryDuplicateRefreshCoalescesWhileInFlight`, and `testCancelledReadReleasesSlotSoNextPullRefreshIssuesExactlyOneGet`. These are still editor/diary read-race contracts; do not replace them with toast tests.

#### A. New/rewritten TestStore coverage

1. **`FoodLogCreateTests.testInitialQuantityOverridesFoodDefaultAndShortcutIsExplicit`**: send `.load`, receive `.loadCompleted`; assert the selected recent’s initial quantity wins over the food default. Send the shortcut action and assert amount/unit and preview update, but the create client count stays zero. Only after `.submit` assert one request with the shortcut quantity, captured date/slot/notes, and a new idempotency key.
2. **`FoodLogCreateTests.testSuccessfulLogDeliversReturnedFoodLog`**: send Submit; receive settlement and `.delegate(.logged(foodLog, ...))`; compare the complete returned log (ID, date, slot, item snapshot, quantity, notes/nutrients where provided), not only an ID or `FoodLogSubmissionSuccess`. Assert one client call and that the pending-delivery latch clears after the delegate is consumed.
3. Preserve the adapted failure/retry, edit/new-key, invalid-input, load-failure, unauthorized, and concurrent-submit stories above. On retry assert same key; after any payload edit assert a fresh key; never assert a `Cmd` or generated key literal beyond the captured dependency output.
4. **`DiaryTabTests.testAddFoodLogDismissesSheetPopsToDiaryAndDeliversLog`**: send Add Food selection, then food-log `.logged(log)` from the sheet. Assert `sheet == nil`, `path.isEmpty`, receive `.applyAuthoritativeMutation(DiaryMutationDelivery(generation:drafts:[], logs:[log]))`, and receive the Step 2 tab delegate carrying the same log with `.diaryAddFood` presentation.
5. **`SearchTabTests.testFoodLogSuccessClosesSheetAndKeepsSearchState`**: seed loaded results/query/scope; send the sheet’s `.logged(log)`. Assert the sheet closes, query/scope/results remain, and Search emits one diary mutation plus the `.search` toast presentation. No Search path push/pop is expected.

#### B. UI journeys

- Rewrite **`testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes`** (line ~3547): previous day → Breakfast Add Food → activate Search → type `apple` → tap `search.result.qa-apple` → assert `foodLog.sheet`, historical date and Breakfast context, 100 g default, change to 150 g, select Gram, and verify macros. Tap `foodLog.details`; assert read-only `foodDetail.*` header/nutrition, Back, and retained 150 g. Tap `foodLog.submit`. Assert exactly one POST, one new row with historical date / breakfast / 150 g, sheet closed, Add Food path popped to Diary root, new row visible/highlighted, and `toast.message` says “Logged Native QA Apple”. Do not manually Back through Search/Diary after a successful Add Food log.
- New sheet identifiers should be stable `foodLog.sheet`, `foodLog.cancel`, `foodLog.amount`, `foodLog.unit`, `foodLog.mealSlot`, `foodLog.notes`, `foodLog.details`, `foodLog.submit`, and `foodLog.shortcut.<amount>.<unit>`; lookup note can be `foodLog.lookupNote`. Retain `foodDetail.*` for the read-only details header/nutrition only. Use `toast`, `toast.message`, `toast.undo`, and `toast.dismiss` for toast assertions.
- Audit `testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce`: it currently uses `foodDetail.amount.field` as a Meals-log amount/scroll anchor and shared helpers use `foodDetail.unit.picker` / `foodDetail.mealSlot.picker`. Do not mistake this Meals journey for the new food-log route. If the shared form’s identifiers are migrated, update the helper and this journey to the actual `foodLog.*` or `meals.log.*` identifiers; keep its Meal flow and mutation/fetch assertions.

---

### Step 2 — toast, Undo, highlight, haptics

#### A. New TestStore coverage

Add tests alongside the owners (`WindowRootTests.swift` for toast/Undo; `DiaryTabTests.swift` or `DiaryEditorBridgeTests.swift` for highlight). Inject `TestClock`, a counted undo client, and a held client gate; no sleeps.

1. **`WindowRootTests.testLoggedFoodShowsToastAndAutoDismissesAfterSixSeconds`**: send a Diary or Search `.delegate(.logged(foodLog, presentation: ...))`; assert `toast` contains the log ID/date, “Logged <name>”, `.shown`, and expected Undo availability. Advance to just before six seconds (still visible), then six seconds (dismissed). Assert the clock effect uses a cancellable toast ID.
3. **`WindowRootTests.testReplacingToastRestartsDismissTimerAndCancelsPriorID`**: show toast A, advance partway, show B, pass A’s original deadline and assert B remains, then advance B’s full six seconds and assert dismissal. Also cover explicit `toast.dismiss` cancelling the pending timer.
4. **`WindowRootTests.testUndoSuccessDeliversAuthoritativeDeleteAndRemovedToast`**: tap Undo; state becomes `.undoing`, one `deleteLog(logID, date, generation)` client call; receive success; assert one delete mutation through DiaryTab’s existing delete fanout and toast changes to “Removed” / `.undone` without Undo.
5. **`WindowRootTests.testUndo404IsSuccess`**: have the undo client report the normalized missing-row/404 result. Assert the same `.undone` state and delete mutation as a 204; no retry/error toast.
6. **`WindowRootTests.testUndoFailureRequiresExplicitRetryAndThenSucceeds`**: first call fails; assert `.undoFailed`, retry affordance, row not deleted/no mutation. Do not advance time and expect an implicit retry. Send Retry; assert second call has the same log ID/date/generation, success fans out one deletion and updates the toast.
7. **`WindowRootTests.testUndoIsSingleFlightWhileDeleteIsInProgress`**: gate first delete, tap Undo twice; assert one client call and `.undoing`; release and assert one completion/mutation.
8. **`WindowRootTests.testStaleUndoCompletionCannotMutateNewSession`**: deliver a completion from an older request/generation after state represents a new session; assert it cannot remove the new toast, deliver a Diary delete, or change the new session. This is the async generation guard, not a test of an impossible UI state.
9. **`DiaryTabTests.testAddFoodLogHighlightsVisibleRowAndClearsAfterTwoSeconds`**: a matching visible-date log sets `highlightedLogID`, scroll/highlight request is emitted, then TestClock clears after 2 seconds. If a second log replaces the highlight, the first timer’s cancellation ID must not clear the newer ID.
10. **Session expiry while a sheet is open**: add one Add Food-host story in `DiaryTabTests` and one Search-host story in `SearchTabTests` (or a single composed `WindowRootTests` story plus one host-specific assertion). Send the food-log sheet’s session-expired delegate; assert the sheet is removed, correct parent delegate reaches WindowRoot once, and a late success from the expired generation does not create toast/highlight/mutation. This exercises the newly added sheet branch rather than only existing meal-sheet expiry.

`Ui/Toast.swift` is generic and view-only: TestStore should not test its SwiftUI rendering or sensory feedback. `.sensoryFeedback(.success/.error)` and VoiceOver announcement are manual QA; reducer tests assert the semantic toast tone/phase.

#### B. UI journey

Add **`testDiaryAddFoodLogToastUndoRemovesHighlightedRowExactlyOnce`**: reset → launch → use today or previous day → Add Food → catalog result → sheet → Log → wait for sheet dismissal → assert Diary root, row visible and highlighted, `toast.message`, `toast.undo`; tap Undo → assert row gone, “Removed” toast, fixture row count/IDs restored. Check one POST and one successful app DELETE (diagnostic change below). Also assert no second POST and no parked request. On a visible date, record logs-GET baseline and assert the expected fanout delta once after log and once after Undo (one authoritative read per visible mutation if the Step 2 implementation keeps the existing fanout contract).

Add **`testDiaryUndoFailureOffersRetryAndDoesNotAutoRetry`** if the fixture fail-once knob below is added: log once, tap Undo, assert error toast and row remains; after waiting beyond any transient scheduling interval, delete-attempt count stays at +1; tap Retry; assert exactly one further DELETE, row removed and one POST total.

---

### Step 3 — `.searchable`, scopes, recent rows

#### A. Existing tests

- The Step 1 `SearchTabTests` selection story now also proves the query/scope is preserved. `FoodSearchQueryTests` stays focused on reducer behavior; remove only its obsolete quick-add-busy test as listed above.
- Replace every UI assertion for the per-row quick-add chips/notices. In particular update `testNativeDiaryAddFoodQuickAddReturnsToHistoricalDayWithOneWriteAndRead` and the helper `quickAddHistoricalBreakfastApple` used by `testNativeDiaryEditorSaveFreshQuickAddedRowAppliesOnce`.
- Rewrite `testSearchBarcodeNutritionAndRecentsJourney` in stages: Step 3 replaces the recent quick-add and old detail-form portions; Step 4 replaces its barcode-not-found expectations. Keep the useful no-write-before-confirm, nutrition, and exact fixture-write assertions.

#### A. New TestStore coverage

1. **`SearchTabTests.testRecentTapPresentsFoodLogPrefilledWithLastUsedQuantityAndShortcuts`**: load recents through the history client (assert one call with selected date/slot); send recent product selection; assert `.foodLog` sheet carries `initialQuantity == item.quantity` and `shortcuts == topQuantities` (fallback `[item.quantity]` when no top quantities). Assert no log-client call on row tap or shortcut selection. This is behavior at the selection boundary, not a constructor test.
2. If recent selection mapping is separately complex, add **`FoodSearchHistoryTests.testRecentProductSelectionCarriesPortionWithoutQuickAdd`** only for an actual mapping/race rule; do not add a test that restates the recent item’s fields. The parent `SearchTab` story is the required minimum.
3. Retain query debounce, stale response, scope cancellation, and session-expiry tests. Add a UI-neutral state/action test only if Step 0 forces a new `.searchSubmitted` or barcode routing rule; do not test `.searchable` SwiftUI modifiers in TestStore.

#### B. UI journeys

1. Rewrite **`testNativeDiaryAddFoodQuickAddReturnsToHistoricalDayWithOneWriteAndRead`** as `testNativeDiaryRecentOpensPortionSheetShortcutReturnsToHistoricalDayWithOneWriteAndRead`: previous day → Breakfast Add Food → verify `search.loggingContext` has that historical date/slot → tap recent `qa-apple` → `foodLog.sheet` shows 100 g and the 100 g / 50 g shortcuts → tap `foodLog.shortcut.50.g` and verify amount/unit change without any POST → tap `foodLog.submit`. Assert automatic return to Diary root, new row highlighted, historical date/Breakfast/50 g exact, toast visible, one POST/one new row, 850 kcal (50 kcal added to seeded 800), and one visible-day GET commit. No manual Back to Diary.
2. Update `quickAddHistoricalBreakfastApple` to a helper such as `logRecentHistoricalBreakfastApple`: open recent sheet, use explicit shortcut/Log, await return. Keep `testNativeDiaryEditorSaveFreshQuickAddedRowAppliesOnce`’s subsequent editor assertions but rename it to `testNativeDiaryEditorSaveFreshRecentLoggedRowAppliesOnce`; the helper is the one POST, and editing must not add another POST.
3. Rewrite `testSearchBarcodeNutritionAndRecentsJourney` (or split it into `testSearchRecentAndCatalogLoggingStayOnSearch` plus the Step 4 barcode journey): Search tab → empty-query recents first → recent `qa-apple` → sheet prefilled 100 g → shortcut 50 g → Log. Assert sheet closes but Search remains selected with query/scope intact, toast appears, one POST and one log. Then search `apple`, tap `search.result.qa-apple`, inspect sheet macros/details, push `foodLog.details`, Back and assert quantity retained, Cancel; no extra POST. The recents and catalog flows must not use `search.quickAdd.*` or `search.quickAdd.added`.
4. `.searchable` field/scope UI selectors are **Step 0-dependent**. Replace `app.textFields["search.field"]` with the measured Search-field query/helper (possibly `app.searchFields`); replace the old `app.segmentedControls["search.scope"]` lookup with the native scope-button lookup established by the spike. Keep `search.result.qa-apple` if the result row still exposes it. Preserve `search.loggingContext` for Add Food. Verify both tab-root and pushed Add Food hosts, not just Search.

---

### Step 4 — barcode camera, lookup, and ad-hoc logging

#### A. Existing tests and new TestStore coverage

- Finish adapting `SearchTabTests.testBarcodeFoodCreationSheetFinishesAndDismisses` and `CustomFoodCreateTests.testBarcodeEntryCreatesEditorWithoutAssistantHost`: barcode-not-found is now two ad-hoc choices, never a custom-food draft/editor. Test the assistant entry uses purpose `.adHocLog`; manual entry opens the ad-hoc log form with the barcode and Add Food date/slot.
- Add **`BarcodeDetectionConfirmationTests.swift`** (pure logic tests; no TCA or simulator camera):
  - `testTwoMatchingDetectionsWithinWindowAcceptsCode`: injected clock; first code, then same code at 1.49 s → accepts exactly that payload once.
  - `testDifferentCodeResetsCandidate`: first A, then B, then B inside B’s 1.5 s window → accepts B, never A.
  - `testExpiredWindowRequiresTwoFreshMatches`: A at t0, same A after >1.5 s does not accept; a second fresh A within the new window accepts. No wall-clock sleep.
- Add **`BarcodeScanTests.swift`** with TestStore stories using a counted `BarcodeClient`:
  - `testFoundBarcodeSelectsProductAndPresentsFoodLogWithLookupNote`: valid entry + lookup; receive found response; select product; parent sheet is opened immediately with `lookupNote == “Imported from Open Food Facts”`; no result card and no log call until Log.
  - `testNotFoundBarcodeOffersAdHocAIAndManualEntries`: 404 becomes not-found state; AI action creates `.assistant(purpose: .adHocLog)`, manual action creates the `.adHocLog` entry, both with the host's date and slot and no barcode; neither writes a food/log just by opening it.
  - `testLeavingBarcodeScopeCancelsLookupAndScanner`: if camera/session actions are in the reducer, verify cancellation and ignore late recognition/lookup completion.
  - Keep existing `BarcodeValidation` rules (4–24 ASCII digits, leading zero preservation) covered; do not duplicate those rules in camera tests.
- New/renamed `CustomFoodCreateTests` coverage: `testBarcodeAIUsesAdHocPurposeWithoutSavingFood` asserts assistant call purpose and zero food-create calls; `testBarcodeManualEntryLogsAdHocWithoutCatalogCreate` asserts one ad-hoc log client call only after explicit confirmation and exact returned log delivery.

#### B. UI journeys and fixture requirements

Replace the barcode portion of `testSearchBarcodeNutritionAndRecentsJourney` with **`testSearchBarcodeFoundOpensPortionAndUnknownOffersAdHocActions`**:

1. Reset/launch; open Search tab; select Barcode scope using the Step 0 selector; enter known `0123456789012` (or use the spike-approved field); tap `search.barcode.lookupButton` / submit.
2. Assert a `foodLog.sheet` opens directly (no intermediate result card), `foodLog.lookupNote` says “Imported from Open Food Facts”, correct `qa-apple` name/macros/default quantity, and no POST before explicit Log. Cancel and confirm no write.
3. Enter unknown `0012345` (retain leading zero), look up; assert `search.barcode.notFound`, “No food found for that barcode.”, “Create with AI”, and “Enter manually”. Assert no log/food writes merely from lookup.
4. Select Enter manually; assert the existing food-creation presentation now contains the ad-hoc-log form with the originating date/slot if launched from Diary Add Food (the barcode is not carried). Cancel without writing. If testing AI in UI, reset with `assistant_enabled=true`, choose Create with AI, assert request purpose `ad_hoc_log`, and keep explicit confirmation separate from initial draft generation.

**Fixture changes — exact locations in `frontend-ios/UITests/NativeCompletionQAMockServer.py`:**

- `PRODUCT_BASES` (around lines 190–205): define/reuse one `QA_APPLE_BARCODE = "0123456789012"` and associate it with `qa-apple`; replace the current hard-coded barcode strings in `/api/foods/search` (around 1132) and `/api/foods/qa-apple` detail (around 1158) with that constant.
- `Handler.do_GET`, current barcode branch around lines 1104–1105, currently returns 404 for *every* code. Return the normal `qa-apple` product detail for `QA_APPLE_BARCODE`, with `lookup: {"origin":"open_food_facts", "note":"Imported from Open Food Facts"}`; leave all unknown codes as the existing 404. Keep response fields compatible with `BarcodeLookup` / `ProductDetail` decoding.
- Add fixture contract coverage in `UITests/NativeCompletionQAMockServerTests.py`: known code returns qa-apple plus exact lookup note; an unknown valid code remains HTTP 404.
- `/__qa/state` is the existing introspection endpoint. It already exposes `log_post_attempts`, `log_count`, `logs`/IDs, and `logs_get_attempts` / `logs_get_commits`; those support exact POST, persisted-row, and diary-read assertions. **It does not count log DELETE attempts today.** Add `log_delete_attempts = 0` in `FixtureState.reset` beside `log_post_attempts` (around line 637); expose `log_delete_attempts` in `Handler.do_GET` `/__qa/state` payload beside `log_post_attempts` (around line 871); increment it in the `/api/logs/{id}` branch of `Handler.do_DELETE` (around line 1902), before the existence check so a 404 is counted as an attempt. Add optional field/coding key to `FixtureStatePayload`, `FixtureState`, and `parseFixtureState`/`MockCounts` in `CalCoCriticalJourneysUITests.swift` (around lines 223–289, 2555–2595, 4654–4675). Exclude this diagnostic counter from `canonicalObject` in `parseFixtureState` alongside the existing additive GET diagnostics, while retaining it as a separately asserted field.
- Add fixture-contract test that reset sets delete attempts to zero and that deleting a seeded log increments once/removes it; repeating the DELETE returns 404 and increments to two. This proves the counter is an attempt counter, which is necessary for Undo/404 assertions.
- **Optional, recommended for a deterministic UI Retry journey:** add reset knob `fail_log_delete_once: true` in `FixtureState.reset` and `do_DELETE`’s log branch: consume once and return 503 without removing the row; report capability/state in `/__qa/health` and `/__qa/state`. Thread a `failLogDeleteOnce` argument through `resetFixture`. This is not needed for TestStore failure/retry coverage, but enables the UI test above to prove no automatic retry and explicit Retry behavior.

---

### Step 5 — guards, docs, final verification

#### A. Final unit/source test pass

- Keep the adapted reducer, tab, fanout, editor, and query stories from Steps 1–4. Do not add tests that merely compare state initializers to literals.
- Run fixture contract tests plus Python source-audit tests; build/run the retained CalCo unit suite. Record current pass totals and revision; do not copy the Phase 3 baseline count.
- Source-audit additions are below. No additional SwiftUI implementation tests are needed for `MacroSummary`/`Toast`; check their use via the source audit and manual acceptance.

#### B. UI journey inventory by step (grep results / expected changes)

- **Step 1:** `testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes` changes from pushed `foodDetail` logging to `foodLog.sheet` + read-only details push/back. The food-selection/details portion of `testSearchBarcodeNutritionAndRecentsJourney` likewise changes to sheet → details. Any assertions on `foodDetail.amount.field`, `foodDetail.unit.picker`, `foodDetail.mealSlot.picker`, or `foodDetail.submit` as logging controls are retired; `foodDetail.*` remains only for read-only detail header/nutrition. The Meals mutation journey’s old form anchors/shared picker helpers require selector review but its Meal flow is not deleted.
- **Step 2:** new Diary Add Food → Log → toast/highlight → Undo journey; optional fixture-backed Undo failure → explicit Retry journey.
- **Step 3:** `testNativeDiaryAddFoodQuickAddReturnsToHistoricalDayWithOneWriteAndRead` becomes recent → portion sheet → shortcut → Log → Diary; `quickAddHistoricalBreakfastApple` and `testNativeDiaryEditorSaveFreshQuickAddedRowAppliesOnce` migrate to that helper. Remove every `search.quickAdd.*` / `search.quickAdd.added` selector. Search/catalog/recents section of `testSearchBarcodeNutritionAndRecentsJourney` becomes native scopes + recent sheet + preserved Search state.
- **Step 3, Step 0-dependent:** references to `search.field` in `returnFromFanoutSearch`, the explicit food-log journey, Search journey, and `isDiaryScreenReturned` must use the measured native field query. `search.scope`’s segmented-control query must use the measured `.searchScopes` query. `search.result.qa-apple` can stay if the result’s AX identifier survives. Verify both Search tab root and Diary-pushed Add Food.
- **Step 4:** old `search.barcode.*` not-found-only flow in `testSearchBarcodeNutritionAndRecentsJourney` becomes known hit → sheet with lookup note and unknown → ad-hoc choices. Preserve typed lookup selectors when possible; add stable identifiers to the two new actions if needed (e.g. `search.barcode.createWithAI`, `search.barcode.enterManually`). Simulator tests type lookup only; camera lifecycle is not asserted by XCUITest.
- **Step 5:** full UI suite on all four configured iPhone/iPad simulator shards; inspect skips and fixture POST/DELETE deltas. The `search.field`/`search.scope` spike decisions must be written before fixing expected selectors.

#### C. `test_design_system.py` additions and mutation checks

- Add `MacroSummary: ["MacroSummary"]` and `Toast: ["Toast"]` to `UI_TYPES_BY_FILE` in `frontend-ios/scripts/test_design_system.py`. `MacroSummary` must be called from both `Page/FoodLog/FoodLogCreate.swift` and `Page/Meal/MealShow.swift`, so the normal two-host reuse rule applies.
- Add an explicit documented single-host exception for `Toast`: it is window-level UI, rendered/announced once from `App/WindowRoot.swift` while the selected tab content supplies the overlay placement. Keep a nonempty reason next to the exception. Enforce exactly the allowed host (`App/WindowRoot.swift`), not “any one host”; do not lower the general reuse threshold.
- Mutation sanity checks: (1) remove the `MacroSummary` call from either FoodLogCreate or MealShow → `test_ui_primitives_are_reused` fails for one host; (2) remove the Toast call from WindowRoot → fails for zero hosts; (3) add/move a Toast call to DiaryTab/SearchTab → fails the one-host allowlist; (4) remove the exception reason or its exact WindowRoot mapping → the audit test fails. Restore each mutation before the actual run. Continue to run `python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'`.

#### D. Manual QA checklist for orchestrator

Record pass/fail/not-run, device, iOS 26 build, appearance, and AX size for each:

- **Sheet entry points:** catalog result, recent row, barcode hit each open the portion sheet; date/slot are correct; amount/unit/notes and live macros are usable; shortcuts update values but do not log; pinned Log stays reachable with/without keyboard; Cancel writes nothing.
- **Details navigation:** Nutrition details pushes read-only FoodShow inside the sheet; Back returns to the same portion and preserves amount/unit/notes; no Log form on details page.
- **Post-log navigation:** Add Food success closes the sheet and returns to Diary root, new row is scrolled into view and visibly highlighted for ~2 s; Search-tab success closes sheet but preserves Search tab/query/scope/results.
- **Toast:** sits above the iOS 26 floating tab bar, does not obscure Diary’s last row or keyboard, reads/announces “Logged <name>” with Undo, is replaced cleanly, auto-dismisses after 6 s, and can be dismissed. Check success/error haptics. Undo removes row and shows Removed; failure shows Retry and does not silently retry; explicit Retry succeeds. Verify VoiceOver labels/order for Undo/dismiss.
- **Barcode pane:** idle, typed lookup loading/found/not-found/error, Scan/Cancel, and unsupported/unavailable/denied messages; on simulator tap Scan and confirm the “camera not supported” message while typed lookup remains usable. Denied state includes Open Settings. Confirm scope exit, Cancel, navigation away, and backgrounding stop capture.
- **Accessibility/layout:** iPhone 13 mini and iPad mini; light and dark; AX3 Dynamic Type; iPad portrait and landscape. Check focus order, 44 pt targets, safe areas, scrolling, sheet detents, keyboard/pinned action visibility, and no content hidden by the toast/tab bar.

**Physical-device camera checklist for the user:** on a real supported iPhone/iPad, verify permission is requested only after Scan; allow access and scan EAN-13/UPC-A, EAN-8, and UPC-E; one detection must not submit, two matching detections within 1.5 s fill the code and start lookup once; a different code resets the candidate; a >1.5 s gap expires it. Verify capture stops on Cancel, Barcode-scope exit, view disappearance, and app background; denied permission offers Settings; typed lookup remains available in all camera states. Record device/OS and mark camera not run rather than claiming simulator coverage.

## Risks

- `.searchable` placement and scope visibility on iOS 26 differ between tab
  roots and pushed pages, and between iPhone and iPad. Step 0 settles it.
- Moving logging into a sheet changes many UI journeys; each step rewrites
  the ones it breaks.
- Camera scanning can't run on the simulator. Physical-device acceptance is
  the user's; it is recorded as not run otherwise.
- Toast above the iOS 26 floating tab bar must not cover the Diary's last row
  or the keyboard.
