# iOS Phase 5: Diary, detailed plan

Parent plan: [ios-overhaul-plan.md](ios-overhaul-plan.md), Phase 5. Base
revision: `f485cde8` on `feature/ios-overhaul` (257 unit tests, 110 script
tests, 40 fixture tests, 25 UI journeys per family, 0 app-source warnings).
Orchestration files live in `/private/tmp/calco-orch/p5/` (not committed):
`inv-api.md` (backend and web contract), `inv-uitests.md` (journeys, helpers,
fixture, timings, design-system audit), `test-plan.md` (test planner),
`../reports/review-p5-plan.md` and `review-p5-plan-r2.md` (adversarial plan
reviews).

**No backend or API contract changes.** Every action maps onto an existing
endpoint (see API facts).

**Working-tree prerequisite.** The day swipe (`diaryDaySwipe`), the skeleton
(`dayPlaceholder`/`showsDayPlaceholder`, loading view under the date row) and
the swipe-based goal-writeback journey are **uncommitted** changes in
`frontend-ios/Page/Diary/DiaryDay.swift` and
`frontend-ios/UITests/CalCoCriticalJourneysUITests.swift` on top of
`f485cde8`, not part of that commit. This plan builds on them. They must be
committed (after verify and their UI journeys pass) before Step 0 starts, so
that each step's diff stays its own.

## What already exists (do not rebuild)

The parent plan predates Phases 2–4. The current source already has:

| Parent-plan item | Today | Phase 5 work |
| --- | --- | --- |
| Swipe between days | `diaryDaySwipe`, a simultaneous `DragGesture` on the whole scroll view (`Page/Diary/DiaryDay.swift:1233-1249`), plus previous/next buttons and the date sheet. | Keep. Re-attach it to the header only so it does not fight row swipes (Step 2). |
| Skeleton while a day loads, header in place | `dayPlaceholder` (`DiaryDay.swift:520-552`) under the date row during initial load and date changes, one accessible "Loading" element. | Keep as is. Add only the identifier `diary.skeleton`. |
| Inline Repeat latest in empty slots with the source date before confirming | `diary.latest.<slot>` button; the review sheet shows destination and source date (`DiaryDay.swift:1073-1097,1168-1229`). | No change. |
| Haptics for log and undo | `Toast` plays `.success`/`.error` from the tone (`Ui/Toast.swift:76-77`). | Add an explicit feedback value so delete, restore, move and copy each get a haptic (Step 3). Selection haptic for the macro toggle (Step 1). |

Phase 5 delivers: a **compact summary with a tap toggle and toolbar
actions**, a **`List`** with **swipe-to-delete and Undo**, a **row context
menu** (Edit, Move to, Copy to Today, Delete), and the tests, fixture and
docs for them.

## API facts

Spot-checked against `backend/src/journal/food_log/api/http.rs`.

- `PUT /api/logs/{id}` takes any subset of `log_date`, `meal_slot` (string
  or `null`), `quantity`, `notes` (`http.rs:135-146,561-592`); keeps id and
  `created_at`; no idempotency key; repeating it is harmless. iOS type:
  `UpdateLogRequest(mealSlot: .value(slot))` (`Data/LogUpdateRequest.swift`).
- `POST /api/logs`: product or meal log; optional body `idempotency_key`
  (201 first, 200 on exact replay, 409 when the same key comes with a
  different body). iOS type: `CreateLogRequest(logDate:deviceTimeZone:mealSlot:item:quantity:notes:idempotencyKey:)`
  (`Data/FoodLog.swift:284-353`), posted with `CalCoAPIClient.createLogRaw(_ body:)`
  (extension in `Api/LogsAPI.swift:14`, returns `(FoodLog, Int)`), encoded with `JSONEncoder` `[.sortedKeys, .withoutEscapingSlashes]`
  as in `LogCreateRequestBuilder.encode` (`Api/LogCreateRequestBuilder.swift:84-106`).
  `POST /api/logs/ad-hoc` has no key and is not used here.
- `DELETE /api/logs/{id}`: 204, or 404 when missing. No restore endpoint.
  iOS client: `LogUndoClient.deleteLog` (404 → `.alreadyMissing` success,
  401 → `.sessionExpired`, session checked before and after;
  `Store/LogUndoClient.swift:60-95`).
- Re-creating a deleted log gives a new id, a new place in its slot and
  nutrients re-resolved from the current catalog, so Undo of a delete is a
  **deferred delete**.

## Decisions

### Summary and toolbar

| Question | Decision |
| --- | --- |
| Calorie ring or bar? | **Bar.** Keep the `ProgressView` (`diary.summary.progress`) and the logged / "of N kcal" / remaining texts exactly as `readCalorieSummary` parses them. The card gets compact by losing its action row and one divider. |
| Grams/percent | The macro header becomes a `Button` (`diary.summary.macroMode`) that toggles on tap. It shows "Grams"/"Percent" (existing keys) and an `arrow.left.arrow.right` glyph. `.sensoryFeedback(.selection, trigger: diary.macroMode)`. Not persisted (unchanged). |
| Goals, Manage slots, Nutrition | Root-only toolbar attached to `DiaryDay.Content`'s outer `Group` (after the phase switch, next to `.navigationTitle("")`), **not** to `DiaryTab`'s `NavigationStack`, so pushed pages don't get it. Trailing: **Nutrition** button (`chart.bar.doc.horizontal`, id `diary.nutrition`) and **More** `Menu` (`ellipsis.circle`, id `diary.menu`) with **Edit goals** (`diary.editGoals`) and **Manage meal slots** (`diary.manageSlots`), both `onOpenSettings()`. The card link row and `manageMealSlotsRow` are deleted. |
| Toolbar states | Hidden in `sessionExpired`. More: always enabled otherwise. Nutrition enabled only when phase is `.loaded`, not changing date, and no delete is pending or committing for the selected date (so the server report never disagrees with the Diary). |

### Container and gestures

| Question | Decision |
| --- | --- |
| Container | `List(.insetGrouped)` with identifier `diary.list`, because `.swipeActions` needs `List`. Header section (date row, summary or skeleton, notices), then one `Section` per meal slot with `MealArtHeader` as header, rows, empty-slot content, Add Food. Step 0 freezes the details. |
| Placeholder gate | Keep the current rule exactly: while `showsDayPlaceholder`, render **only** the date row and `dayPlaceholder`: no summary, no notices, no meal sections (`DiaryDay.swift:583-627`). |
| Day swipe | `diaryDaySwipe` attaches to the header section only. Rows own horizontal swipes. Buttons and date sheet unchanged. |
| Row tap | Unchanged: opens the editor, unless the row is busy (see below). |
| Fallback if Step 0 rejects `List` | Keep `ScrollView`; no swipe actions; the context menu is the only row-action surface (Delete still deferred with Undo). This drops "swipe to delete" from the parent plan, so it needs the **user's approval** first; then the orchestrator rewrites Step 2, the Step 3 journeys and QA before continuing. |

### Row actions

| Question | Decision |
| --- | --- |
| Swipe | Trailing only, `allowsFullSwipe: true`: **Delete** (destructive, id `diary.log.delete.<id>`). Not rendered while the session is expired, the date is changing, or the row is busy. |
| Context menu | **Edit**, **Move to ▸** (each *enabled* slot other than the row's, in `MealSlot.allCases` order), **Copy to Today** (only if the selected date is not today and the row has `itemReference` and `quantity`, which excludes ad-hoc rows), **Delete** (destructive). Not rendered while expired, changing date or busy. XCUITest selects these by label. |
| Entry points | The view and Retry send **only** `DiaryDay` entry actions: `.deleteRow(id:)`, `.moveRow(id:to:)`, `.copyRow(id:)`, `.retryRowFailure`, `.dismissRowFailure`. `DiaryDay`'s existing `Reduce` validates them (row exists in `displayedDay`, not session-expired, not changing date, not torn down, eligibility, not busy) **before** sending the child request action. Child request actions (`.deletions(.delete…)`, `.rowActions(.move…)` …) are internal routing; the view never sends them. A parent `Reduce` returning `.none` cannot undo a child that already ran, so validation must happen before the child action exists. Children still enforce their own single-flight guards. |
| Busy rows | One shared predicate `DiaryDay.State.busyLogIDs: Set<String>` = ids of every deletion record (any phase) plus every in-flight move/copy. Checked by every entry action above and inside the **existing** `.diary(.delegate(.openLogEditor))` case in `DiaryDay`'s `Reduce` (`DiaryDay.swift:146-149`: add `guard !state.busyLogIDs.contains(id)`), not by a new observer. The view also disables busy rows; move/copy shows a trailing `ProgressView`. |
| Failure notice | `DiaryDay` owns **one** `rowFailure: DiaryRowFailure?` (`public enum DiaryRowFailure: Equatable, Sendable { case delete(DiaryDeleteIntent), move(DiaryMoveIntent), copy(DiaryCopyIntent) }`). Children report failures with a `.failed(...)` delegate and keep no failure state. The newest failure replaces the previous one whatever its kind; Dismiss clears it (older failures are not revealed); Retry dispatches on the captured case. Date changes keep it. |
| Teardown | One private `DiaryDay` helper `expireSession(&state, generation:)` used by **every** unauthorized path (DiaryEntries, DiaryLatest, DiaryDeletions, DiaryRowActions): forwards the session-expired delegate once (existing `sessionExpiryForwarded` guard), clears highlight and `rowFailure`, sends `.diary(.expireSession)`, `.latest(.expireSession)`, `.deletions(.expire)`, `.rowActions(.expire)`. Separate `DiaryDay.Action.stopRowWork` (sets `rowWorkStopped = true`, sends both children `.expire`, clears `rowFailure`, **no** delegate) is sent by `WindowRoot` on sign-out and `endSession` before it clears its toast. Entry actions are rejected while `rowWorkStopped`. Cleanup is **terminal**: each child's `.expire` sets its own `isStopped = true` before cancelling effects and dropping records, and every child request action (`.delete`, `.deleteNow`, `.commit`, `.commitUndoable`, `.move`, `.copy`) is rejected while `isStopped`; only a fresh session's new State resets it. `DiaryDay` drops every mutation-child delegate while `rowWorkStopped` or `diary.isSessionExpired`, and every new `WindowRoot` toast handler rejects while `isEndingSession` (like the existing `.logged` handler). So requests or delegates emitted before cleanup but delivered after it do nothing. |

### Deferred delete

Owner: a new child reducer **`DiaryDeletions`** (`Component/Diary/DiaryDeletions.swift`),
scoped in `DiaryDay` as `state.deletions`. It owns the records, the DELETE
effects and the failure intent. `WindowRoot` owns only the toast and tells
`DiaryDeletions` when to restore or commit.

| Event | Effect |
| --- | --- |
| Swipe or menu Delete on row X (accepted by `DiaryDay`) | In **one** child reduction: if a record is `.undoable`, move it to `.committing` and start its DELETE; then insert X as the only `.undoable` record. Delegate `.started(id:, foodName:, logID:, date:)` → toast "Deleted <name>" with Undo. The later toast-replacement `commit(oldID)` is then a no-op. |
| Undo on the Deleted toast | `WindowRoot` clears the toast and sends `.restore(id)`. The child removes the record **only if it is `.undoable`** (row reappears from the untouched raw snapshot), sends no request, and emits `.restored(id:, intent:)`; only that delegate can make `WindowRoot` show "Restored <name>", built from the intent's own `logID`, `date` and `foodName`. `WindowRoot` shows it only if `pendingRestoreDeletionID == id` (set when Undo was tapped, cleared by every newer `showToast`, dismiss, sign-out and session end). If a newer toast appeared in between, the row is still restored but no Restored toast replaces (or commits) the newer one. A stale Undo for a committing record does nothing. Works while an unrelated log-Undo request is in flight. |
| Toast times out (6 s), is dismissed, or is replaced by any other toast | `WindowRoot` sends `.commit(id)`. Idempotent: only an `.undoable` record moves to `.committing` and starts DELETE with cancellation ID `commit(id)`. The row stays hidden. |
| App goes to background | `WindowRoot` sends `.commitUndoable` (commits whichever record is undoable, if any) and clears a Deleted toast. Best effort: suspension or termination can stop the request; the row then stays on the server. |
| Tab switch, date change, push to editor/report of another row, a sheet opening | Nothing. Record and toast keep running (a sheet may cover the toast; its timer still commits). |
| Commit success (204 or 404) | Record → `.awaitingApply` (still hidden); delegate `.committed(id:, intent:)` → `DiaryDay` → `DiaryTab` sends `.applyAuthoritativeMutation(DiaryMutationDelivery(generation:, editor: .deleted(id: logID, date:, notice: nil)))`. That fan-out sends `.diary(.applyDeletedLog(generation:id:onDate:))` (`App/DiaryMutationFanout.swift:36-41`), which installs the tombstone. `DiaryDay`'s **existing** `.diary(.applyDeletedLog)` case (`DiaryDay.swift:163-171`), which runs after the `DiaryEntries` scope, then sends `.deletions(.settled(id))` for the `.awaitingApply` record with that log id and date. So the record is removed only after the tombstone exists. |
| Commit failure (`requestFailed`) | Remove the record (row reappears); delegate `.failed(intent)` → `DiaryDay.rowFailure = .delete(intent)`. Notice "Couldn't delete <name>." with **Retry**, on any date, until Retry, Dismiss or a newer failure. |
| Retry (`.retryRowFailure` with `.delete(intent)`) | `DiaryDay` validates busy/teardown, clears `rowFailure`, sends `.deletions(.deleteNow(intent))`: a new `.committing` record for the captured log and date, DELETE sent **immediately** (no toast, no Undo window), whatever date is selected. |
| `sessionExpired` result | `expireSession` (see Teardown). `sessionChanged` result: drop the record silently. |
| Sign-out / session end | `stopRowWork`: all records dropped, all `commit(id)` effects cancelled. **No DELETE is sent for an undoable record.** A committing request may already have reached the server; its result is ignored. |
| Several deletes | Exactly zero or one `.undoable` after every action; any number `.committing`/`.awaitingApply`, each with its own id, cancellation and completion. |

Projection: `DiaryDay.State.displayedDay: DiaryDaySnapshot?` = `diary.visibleDay`
minus logs whose id is in a record for that same date. **Every** view
computation reads it: sections, the four totals, section calories, Repeat
latest eligibility (`canLogLatest`), the highlight target. The raw
`visibleDay` is never mutated by deletes.

### Move to and Copy to Today

Owner: a new child reducer **`DiaryRowActions`** (`Component/Diary/DiaryRowActions.swift`),
scoped in `DiaryDay` as `state.rowActions`, using a new
`DiaryRowActionsClient` (`Store/DiaryRowActionsClient.swift`).

| Question | Decision |
| --- | --- |
| Move request | `PUT /api/logs/{id}` with only `meal_slot`. Intent `DiaryMoveIntent {id: UUID, logID, date, foodName, toSlot}` captured at tap. Not optimistic. |
| Move success | `DiaryTab`: `.applyAuthoritativeMutation(DiaryMutationDelivery(generation:, logs: [returnedLog]))` (applies the row and refreshes the visible date once; no mutation notice), then `.diary(.highlightLog(id:date:))` if that date is selected, then delegate → toast "Moved to <Slot>" (no Undo). |
| Copy request | `POST /api/logs` with `CreateLogRequest(logDate: today, deviceTimeZone: tz, mealSlot: log.mealSlot, item: log.itemReference, quantity: log.quantity, notes: log.notes, idempotencyKey: key)`. Intent `DiaryCopyIntent` captures **all** of those fields plus `id`, source `logID`, source `date` and `foodName` at tap. Retry resends the identical intent; a new tap makes a new intent and key. |
| Copy success | `.applyAuthoritativeMutation(DiaryMutationDelivery(generation:, logs: [created]))` (today is invalidated; the visible historical day is not refetched), then delegate → toast "Copied to Today" with **Undo** = the existing log-Undo DELETE of the created log. |
| Failure | Child delegate `.failed(.move(intent))` / `.failed(.copy(intent))` → `DiaryDay.rowFailure`; Notice "Couldn't move/copy <name>." with Retry (resends the identical intent), same rules as delete failures. |
| Stale completions | Each completion carries the intent id; it is applied only if `inFlight[intent.sourceLogID]?.id == intentID` and the generation matches. |

### Toast

| Question | Decision |
| --- | --- |
| Model | `LogToast` gains `kind: Kind`: `.logged`, `.copied`, `.deleted(deletionID: UUID)`, `.restored`, `.moved(MealSlot)`. Existing fields stay (`logID`, `date`, `foodName`…). `.logged` keeps its product-only guard; `.copied` accepts product and meal logs. Every reconstruction (undoing, undone, failed) copies `kind`. |
| Undo dispatch | `undoTapped` switches on `kind` first. `.deleted` → clear the toast, send `.diaryTab(.diary(.deletions(.restore(id))))`, **without** the `pendingUndo` guard; set `pendingRestoreDeletionID = id`; the Restored toast comes from the child's `.restored` delegate (see Deferred delete). `.logged`/`.copied` → today's network Undo. Other kinds have no action. In `toastContent`, the action is disabled by `pendingUndo` only for network kinds. |
| Replacing | One helper `showToast(_:state:)` used by every path that sets `state.toast`. If the current toast is `.deleted` and still undoable, it first sends commit for that id. Same in `dismissTapped`, `timerFired` and `.sceneDidEnterBackground`. A log-Undo completion never replaces a newer toast (existing id check). |
| Messages | `toast.deleted` "Deleted %@", `toast.restored` "Restored %@", `toast.moved` "Moved to %@", `toast.copied` "Copied to Today". Existing keys unchanged. |
| Haptics | `ToastContent` gains `feedback: SensoryFeedback?` (generic, `Ui/` stays domain-free). `Toast` plays it once per content id (replaces the two tone-based modifiers; for the existing kinds the mapping reproduces today's behaviour). `WindowRoot` maps: logged/copied/undone/restored/moved → `.success`; undoFailed → `.error`; deleted → `.impact(weight: .medium)`; undoing → `nil`. Visual tone of Deleted: `.info`. No `Notice.Tone` change. |

### Background event

`AppRoot.Content.onChange(of: scenePhase)`: `.active` → `.foreground` (as
today); `.background` → new `AppRoot.Action.background` → when signed in,
`.window(.sceneDidEnterBackground)`.

## Ground rules (every subagent)

1. Read `/private/tmp/calco-orch/BRIEF.md` (no git state changes, no commits,
   never touch `frontend-web/public/version.json`, no packages, never weaken
   tests, localize strings, write the report) and `frontend-ios/AGENTS.md`.
2. Stay inside your step's file list. Anything else: stop and note it in the
   report; the orchestrator decides.
3. Keep every guard: session generation, account ID, date, intent/attempt id,
   cancellation IDs. Model new async work on `WindowRoot.undoTapped` /
   `undoCompleted` (`App/WindowRoot.swift:240-354`).
4. Never auto-retry. Copy reuses the captured intent (and key) on Retry.
5. Types that appear in a `public` `State`/`Action`/`Delegate` must be
   `public`, `Equatable` and `Sendable`. Don't put internal types
   (`CreateLogRequest`) in them; build those inside the client.
6. `Ui/` stays generic (`scripts/test_design_system.py`). No new `Ui/` file.
   No new direct `.red/.green/.orange` foreground colours.
7. Localize every new string in `Resources/Localizable.xcstrings` (English,
   same entry shape). Remove keys only when `grep -rn` shows no use.
8. No `@unchecked Sendable`, `nonisolated(unsafe)`, `@preconcurrency`.
   Swift 5 mode.
9. Icon-only controls need labels; 44 × 44 pt targets; the
   `usesAccessibilityLayout` branches keep working.
10. **Identifiers that must survive:** `diary.summary.calories` (launch gate
    for all journeys), `diary.summary.remaining`, `diary.summary.progress`,
    `diary.summary.protein|carbs|fat`, `diary.summary.macroMode`,
    `diary.calendar`, `diary.datePicker*`, `diary.previousDay`,
    `diary.nextDay`, `diary.editGoals`, `diary.manageSlots`,
    `diary.nutrition`, `diary.log.<id>` (one button; value "Just logged"
    while highlighted), `diary.addFood.<slot>`, `diary.latest.*`,
    `diary.mutationNotice*`, `diary.refreshError`, `diary.error`,
    `diary.retry`, `diary.loading`, `diary.sessionExpired`, `toast*`.
11. The calorie summary keeps one standalone integer (logged), one text with
    "kcal" and "of " (goal), and the `diary.summary.remaining` subtree whose
    first integer is remaining. Macro labels keep "N / M g" in grams mode and
    "%" in percent mode.
12. Subagents don't run UI tests and don't touch `CalCo UI *` simulators
    (Step 0's spike agent has one narrow exception, below). They edit UI
    test sources when their step says so.
13. A new UI test method is added together with its entry (`null`) in **both**
    families of `frontend-ios/scripts/ui_test_timings.json` and the count in
    `frontend-ios/scripts/test_ui_test.py:187`. Counts: 25 → 27 (Step 3) →
    29 (Step 4).

## Commands

`/tmp/calco-orch/verify.sh /Users/nixypanda/Documents/wellbeing/CalCo <build|unit|lint|all> /tmp/calco-orch/dd-p5-<task>`
(build app + E2E build-for-testing, unit tests on iPhone 13 mini, SwiftFormat,
SwiftLint strict, script tests). Pass: `OVERALL rc=0`, no app-source warnings,
`Executed N tests, with 0 failures` (base 257).
Fixture tests: `(cd frontend-ios/UITests && python3 -m unittest NativeCompletionQAMockServerTests)` (base 40; 50 after Step 4a).
Script tests: `python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'` (base 110).
Orchestrator-only UI runs: `just test-frontend-ios-ui ios-mini …` (focused,
`--only-testing`), `just test-frontend-ios-ui-all` (four simulators).

## Steps

Order: 0 → 1 → 2 → 3 → 4b, with 4a (Python fixture only) in parallel with
Step 2 or 3. Steps 1–4b all edit `DiaryDay.swift` and run one after another.

### Step 0: `List` and gesture spike (no commit)

Owner: strongest model only. The orchestrator creates
`git worktree add /private/tmp/calco-orch/p5/spike-wt HEAD`; the spike agent
edits only inside it. Exception to rule 12: the spike agent may run
`xcodebuild test` for **its own throwaway UI test** in the worktree, on the
iPhone 17 simulator `D899DC34-E202-42C9-A40A-D84CE4501AD8` and the iPad
simulator the orchestrator names (never a `CalCo UI *` device), against a
fixture it starts on port 3990. It updates the scratch timings/count in the
worktree so the runner accepts the test. Screenshots go to
`/private/tmp/calco-orch/p5/spike/`.

Questions (answer each with evidence):

1. `List(.insetGrouped)` with the Decisions' sections: do meal cards still
   read as cards (`MealArtHeader` as section header, `.listRowBackground`,
   insets)? Light, dark, AX3, iPhone and iPad.
2. Highlight: after inserting a row into a distant section (and after moving a
   row between sections), does `ScrollViewReader.scrollTo(id, anchor: .center)`
   bring it on screen, with and without Reduce Motion? Does the completion
   callback run only once the row is visible? Propose the exact mechanism
   (keep the `.task(id: highlightScrollTarget)` or replace it).
3. `.refreshable` on the `List`: completion and cancellation behave as today
   (`DiaryRefreshWaiter`)?
4. With `.swipeActions` on rows and `diaryDaySwipe` on the header section
   only: left swipe on a row reveals Delete without a day change; swipe on the
   header changes day; compare `.simultaneousGesture` vs `.gesture`.
5. `.contextMenu` on a row `Button`: tap still opens the editor; long-press
   shows the menu; nested `Menu("Move to")` works.
6. XCUITest: is the container `app.collectionViews["diary.list"]`? Do
   off-screen rows / summary / date row still exist in the tree (lazy cells)?
   Selectors for swipe Delete (`cell.swipeLeft()`, then the action by id or
   label) and for context-menu items (`press(forDuration:)`, then
   `app.buttons["Copy to Today"]`); is `diary.log.<id>` still one
   `app.buttons` element with value "Just logged"? Does
   `app.scrollViews.firstMatch` exist?
7. Does `readCalorieSummary` still find its three texts inside
   `diary.summary.calories` as a `List` row? Does `diary.summary.calories`
   still exist after scrolling to the bottom (it is the launch gate and the
   scroll-helper marker)?
8. Returning from Add Food, the editor and Nutrition on iPad: scroll position
   and toolbar correct?

Output `/private/tmp/calco-orch/p5/spike-findings.md`. The orchestrator then
writes the frozen selectors and mechanisms into Steps 2–4 of this file.

### Step 1: Compact summary and toolbar

Files: `frontend-ios/Page/Diary/DiaryDay.swift` (view only),
`frontend-ios/Resources/Localizable.xcstrings`,
`frontend-ios/UITests/CalCoCriticalJourneysUITests.swift` (helpers and every
affected call site).

1. Delete `cardActions` and the `Divider()` before it, `nutritionButton`,
   `macroControlsRow`, `manageMealSlotsRow` and its call site. `summaryCard` =
   `calorieBrief`, `Divider()`, `macroBrief`, `spacing: 10`, `.padding(14)`.
2. Replace `macroModeMenu` with a `Button` sending `.diary(.toggleMacroMode)`;
   label `HStack(spacing: 4) { Text(mode text); Image(systemName: "arrow.left.arrow.right").font(.caption2.weight(.semibold)) }`,
   `.font(.subheadline)`, `.foregroundStyle(.secondary)`,
   `.frame(minHeight: 44)`, `.contentShape(Rectangle())`, `.buttonStyle(.plain)`,
   id `diary.summary.macroMode`, `.accessibilityLabel` from new key
   `diary.macroMode.accessibilityLabel` = "Macros: %@" (argument: the mode
   text), `.accessibilityHint` new key `diary.macroMode.hint` = "Switches
   between grams and percent", `.sensoryFeedback(.selection, trigger: diary.macroMode)`.
   The label must still contain "Grams"/"Percent".
3. Toolbar on `DiaryDay.Content.body`'s `Group` (per Decisions), using
   `ToolbarItemGroup(placement: .topBarTrailing)`, wrapped in
   `if !diary.isSessionExpired`:
   - if `onOpenNutrition != nil`: `Button { onOpenNutrition?() } label: { Image(systemName: "chart.bar.doc.horizontal") }`,
     `.accessibilityLabel(String(localized: "nutrition.title"))`,
     id `diary.nutrition`, `.disabled(!canOpenNutrition)` where
     `canOpenNutrition` = phase is `.loaded`, not `isChangingDate` (Step 3
     adds the pending-delete rule);
   - `Menu { Button(editGoals, systemImage: "target") {onOpenSettings()}.accessibilityIdentifier("diary.editGoals"); Button(manageSlots, systemImage: "list.bullet") {onOpenSettings()}.accessibilityIdentifier("diary.manageSlots") } label: { Image(systemName: "ellipsis.circle") }`,
     `.accessibilityLabel(String(localized: "diary.menu"))` (new key, "More"),
     id `diary.menu`.
4. UI tests (no assertion weakened):
   - New helper `openDiaryMenuItem(_ identifier: String, label: String)`:
     tap `diary.menu`; wait up to `Timeout.short` for a button with the
     identifier, else with the label; tap it.
   - Replace every direct reveal/tap of `diary.editGoals` and
     `diary.manageSlots`. Find all with
     `grep -n 'editGoals\|manageSlots\|selectMenuOption\|macroMode' frontend-ios/UITests/CalCoCriticalJourneysUITests.swift`
     (literal strings **and** `Identifier.*` constants); known: ~718-727, ~854-858, ~967-974, ~3061-3066, ~3201-3204,
     ~3511-3520, 5203, 5269).
   - `diary.nutrition` is in the navigation bar: tap it directly. Where a
     test reads `diary.calendar` afterwards or before, call
     `revealDiaryTopControl("diary.calendar")` first; never rely on
     revealing Nutrition to scroll the date row into view (~4877-4889).
   - Macro mode: new `setMacroMode(_ word: String)`: tap
     `diary.summary.macroMode` until its label contains `word` (max 2 taps).
     Replace `macroMenu.tap(); selectMenuOption("Percent")` (~843-846,
     ~3061-3063). Delete `selectMenuOption` if unused.
   - `testNativeFirstLogin…` (~380-400): in its stable-control list,
     replace `diary.editGoals` and `diary.manageSlots` with `diary.menu` and
     keep `diary.nutrition`. Don't open the menu there; the menu items are
     exercised by the Settings journeys through `openDiaryMenuItem`.

Done: verify `all` green; unit count 257. Orchestrator runs journeys #1, #4,
#5, #9, #10, #11, #21, #24 on iPhone 13 mini and iPad mini.

### Step 2: `List` container, header-only day swipe, skeleton id

Files: `Page/Diary/DiaryDay.swift` (view only), `View/Diary.swift` (only if
`MealArtHeader` needs sizing in a section header),
`UITests/CalCoCriticalJourneysUITests.swift` (helpers and every affected
call site, including the goal-writeback journey body).

Frozen by Step 0 (`/private/tmp/calco-orch/p5/spike-findings.md`, section
"Frozen implementation for Step 2"; copy its snippets). No reducer change.

1. `contentView`: `ScrollViewReader { proxy in List { headerSection; if
   !showsDayPlaceholder { ForEach(groupedSections) { mealSection($0) } } } }`,
   `.listStyle(.insetGrouped)`, `.accessibilityIdentifier("diary.list")`,
   `.coordinateSpace(name: "diaryList")`. The existing
   `.task(id: highlightScrollTarget)` and `.refreshable` closures are kept
   **byte for byte** on the List.
2. `headerSection`: one `Section` of `headerRow { … }` rows (clear row
   background, hidden separator, insets 6/16/6/16, reports its bottom through
   a `DiaryHeaderBottomKey` preference): the date row, then either
   `dayPlaceholder` (when `showsDayPlaceholder`) or the summary card followed
   by the three existing notices with their existing conditions.
3. Day swipe: **delete** the `diaryDaySwipe` view extension. Add a
   `@SwiftUI.State headerBottom` and one `DragGesture(minimumDistance: 40)`
   attached with `.simultaneousGesture` **to the List** (not to header rows,
   where it never fires; `.gesture` blocks vertical scrolling), acting only
   when `gesture.startLocation.y <= headerBottom + 8`, with today's
   thresholds (80 pt, 1.5× vertical). Same on `loadingView`.
4. `dateNavigationRow` gets `.buttonStyle(.borderless)` (inside a List row,
   Previous Day otherwise also opens the date picker).
5. `mealSection(section)`: `Section { rows } header: { header }`. Rows: the
   existing log `Button`s (label, highlight background/overlay,
   `.accessibilityElement(children: .combine)`, identifier, value,
   `.id(log.id)` unchanged), then the empty-slot content (Repeat latest or
   "No food logged", identifiers unchanged), then Add Food (identifier
   unchanged). Row insets 0/12/0/12, separators hidden. Header: the existing
   `MealArtHeader` (or the unslotted header), top corners rounded 16. **The
   banner must line up flush with the card body below it** (the spike's
   banner was ~36 pt narrower each side on iPhone): fix it with the section
   header's insets/padding and show it in the report with a screenshot path
   if you can take one; otherwise describe the exact insets you set.
6. `loadingView`: `List { Section { headerRow { dateNavigationRow };
   headerRow { dayPlaceholder } } }`, same style, identifier `diary.loading`,
   same coordinate space and day swipe.
7. `dayPlaceholder`: add `.accessibilityIdentifier("diary.skeleton")`; nothing
   else changes.
8. No swipe actions or context menus yet (Step 3).

UI-test helpers (`CalCoCriticalJourneysUITests.swift`, helpers and every
affected call site; no assertion weakened):

- The Diary is now `app.collectionViews["diary.list"]`; there is no
  `app.scrollViews` on the Diary. Off-screen cells, including the summary
  and date row, **leave the accessibility tree** when scrolled away.
- `scrollContainer(marker:)`: when `app.collectionViews["diary.list"]` exists,
  return it first. Every Diary helper that uses `Identifier.calories` (or any
  Diary row) as the scroll marker must work when that marker is off-screen:
  `revealDiaryTopControl`, `waitForDiarySummaryVisible`,
  `collectHistoricalLogIDs`, `scrollToElement`, `revealFanoutControl`,
  `assertDisabledEmptySectionsAbsentOnToday`. Grep for
  `scrollViews`, `marker:` and `Identifier.calories` and fix each use.
- Goal-writeback journey (~789-808): replace
  `app.scrollViews.firstMatch` swipes with swipes on
  `app.descendants(matching: .any)["diary.dateNavigation"]` (reveal it
  first). The exactly-one-GET assertions stay.
- `diary.log.<id>` is still one `app.buttons` element with value "Just
  logged" while highlighted; keep `justLoggedDiaryRows` as is.

Done: verify `all` green; the orchestrator runs the **full** suite on four
simulators (every journey goes through the Diary container).

### Step 3: Deferred delete with Undo, toast kinds, haptics, background

Files:
`Component/Diary/DiaryDeletions.swift` (new),
`Page/Diary/DiaryDay.swift`,
`Data/DiaryModels.swift`,
`App/DiaryTab.swift`, `App/WindowRoot.swift`, `App/WindowModels.swift`,
`App/AppRoot.swift`,
`Ui/Toast.swift`,
`Resources/Localizable.xcstrings`,
`Tests/DiaryDeletionsTests.swift` (new), `Tests/DiaryTabTests.swift`,
`Tests/WindowRootTests.swift`, `Tests/AppRootTests.swift`,
`UITests/CalCoCriticalJourneysUITests.swift` (helpers and every affected call
site, plus the two new journeys),
`scripts/ui_test_timings.json`, `scripts/test_ui_test.py`.
`logUndoClient` is already registered in `App/NativeWindowRuntime.swift`; no
wiring change is expected.

Types (binding names). State, action and delegate payload types are
`public`, `Equatable`, `Sendable`. New reducer files import
`ComposableArchitecture` and `Foundation` (TCA re-exports `IdentifiedArrayOf`).

```swift
// Data/DiaryModels.swift
public struct DiaryDeleteIntent: Equatable, Sendable {
    public let logID: String
    public let date: LocalDiaryDate
    public let foodName: String
    public let log: DiaryLog
}
public enum DiaryRowFailure: Equatable, Sendable {
    case delete(DiaryDeleteIntent)
    // Step 4b adds: case move(DiaryMoveIntent), case copy(DiaryCopyIntent)
}

// Component/Diary/DiaryDeletions.swift
@Reducer public struct DiaryDeletions {
    @ObservableState public struct State: Equatable {
        public var accountID: String
        public var generation: UInt64
        public var records: IdentifiedArrayOf<Record> = []
        public var isStopped = false
        public struct Record: Equatable, Identifiable, Sendable {
            public let id: UUID
            public let intent: DiaryDeleteIntent
            public var phase: Phase
        }
        public enum Phase: Equatable, Sendable { case undoable, committing, awaitingApply }
        public func hiddenLogIDs(on date: LocalDiaryDate) -> Set<String>   // every phase
        public var busyLogIDs: Set<String>                                // every phase
        public var undoableID: UUID?                                       // the single .undoable record
    }
    public enum Action: Equatable, Sendable {
        case delete(DiaryDeleteIntent)          // internal: DiaryDay validated it
        case deleteNow(DiaryDeleteIntent)       // internal: Retry, commits immediately
        case restore(UUID)
        case commit(UUID)
        case commitUndoable
        case completed(UUID, Result<LogUndoClient.Success, LogUndoClient.Failure>)
        case settled(UUID)
        case expire                             // terminal: isStopped = true, cancel all, drop records
        case delegate(Delegate)
    }
    public enum Delegate: Equatable, Sendable {
        case started(id: UUID, foodName: String, logID: String, date: LocalDiaryDate)
        case restored(id: UUID, intent: DiaryDeleteIntent)
        case committed(id: UUID, intent: DiaryDeleteIntent)
        case failed(DiaryDeleteIntent)
        case sessionExpired(generation: UInt64)
    }
}
```

Use Swift's `Result<LogUndoClient.Success, LogUndoClient.Failure>` directly
(it is `Equatable` and `Sendable`). A commit runs
`logUndoClient.deleteLog(LogUndoClient.RequestContext(accountID: state.accountID, generation: state.generation, ownerID: record.id), intent.logID, intent.date)`
with `.cancellable(id: CancelID.commit(record.id))` where
`private enum CancelID: Hashable { case commit(UUID) }`. Implement the
Deferred delete table exactly:

- `delete(intent)`: if `undoableID` exists, set that record to `.committing`
  and start its commit; append the new record as `.undoable`; send
  `.delegate(.started(...))`. All in one reduction.
- `deleteNow(intent)`: append a `.committing` record and start its commit.
- `restore(id)`: only if that record is `.undoable`: remove it and send
  `.delegate(.restored(id:intent:))`. Otherwise do nothing.
- `commit(id)`: only `.undoable` → `.committing` + start. Else nothing.
- `commitUndoable`: `commit(undoableID)` if any.
- `completed(id, result)`: ignore unless the record exists and is
  `.committing`. Success (`.deleted` or `.alreadyMissing`) → `.awaitingApply`
  + `.delegate(.committed(id:intent:))`. `.requestFailed` → remove the record
  + `.delegate(.failed(intent))`. `.sessionExpired` → remove the record +
  `.delegate(.sessionExpired(generation:))`. `.sessionChanged` → remove the
  record.
- `settled(id)`: remove the record if it is `.awaitingApply`.
- `expire`: set `isStopped = true`, cancel every record's `CancelID.commit`, clear `records`.
- While `isStopped`, `delete`, `deleteNow`, `commit`, `commitUndoable` and `restore` do nothing, and `completed` is ignored.

`DiaryDay` (`Page/Diary/DiaryDay.swift`):

- `State`: `deletions: DiaryDeletions.State` (initializers gain
  `accountID: String = ""`; `DiaryTab.State.init` passes its `accountID`),
  `rowFailure: DiaryRowFailure?`, `rowWorkStopped = false`, computed
  `displayedDay: DiaryDaySnapshot?` (`diary.visibleDay` without
  `deletions.hiddenLogIDs(on: visibleDay.date)`), computed
  `busyLogIDs: Set<String>` (= `deletions.busyLogIDs`; Step 4b adds row
  actions).
- `Action`: `.deletions(DiaryDeletions.Action)`, `.deleteRow(id: String)`,
  `.retryRowFailure`, `.dismissRowFailure`, `.stopRowWork`.
- `Delegate`: `.deletionStarted(id: UUID, foodName: String, logID: String, date: LocalDiaryDate)`,
  `.deletionRestored(id: UUID, intent: DiaryDeleteIntent)`,
  `.deletionCommitted(id: UUID, intent: DiaryDeleteIntent)`.
- `body`: add `Scope(state: \.deletions, action: \.deletions) { DiaryDeletions() }`
  after the two existing `Scope`s and before the existing `Reduce`.
- In the existing `Reduce`:
  - `.deleteRow(id)`: guard `!rowWorkStopped`, `!diary.isSessionExpired`,
    not changing date (`if case .loaded(_, .changingDate) = diary.phase` →
    reject), `!busyLogIDs.contains(id)`, and the log is in `displayedDay`.
    Clear the highlight if it is this row. Send
    `.deletions(.delete(DiaryDeleteIntent(logID:date:foodName: log.title, log:)))`.
  - `.retryRowFailure`: guard `!rowWorkStopped`, not expired, **not changing
    date** (the Notice is behind the placeholder gate, so Retry is unreachable
    then; the guard makes that explicit). It does **not** require the row to be
    in `displayedDay` or the selected date to match: Retry acts on the
    captured intent. For
    `.delete(intent)`: guard `!busyLogIDs.contains(intent.logID)`; clear
    `rowFailure`; send `.deletions(.deleteNow(intent))`.
  - `.dismissRowFailure`: clear `rowFailure`.
  - `.stopRowWork`: `rowWorkStopped = true`, clear `rowFailure`, send
    `.deletions(.expire)`. No delegate.
  - Every `.deletions(.delegate(...))` (and in Step 4b every
    `.rowActions(.delegate(...))`) returns `.none` while `rowWorkStopped` or
    `diary.isSessionExpired`, except `.sessionExpired`, which goes to
    `expireSession` (its own guard stops duplicates).
  - `.deletions(.delegate(.started/.restored/.committed))`: forward as the
    matching `DiaryDay` delegate. `.failed(intent)`: set
    `rowFailure = .delete(intent)`. `.sessionExpired(generation)`: call
    `expireSession(&state, generation:)`.
  - **Existing** `.diary(.delegate(.openLogEditor(id, date, generation)))`
    case: add `guard !state.busyLogIDs.contains(id) else { return .none }`.
  - **Existing** `.diary(.applyDeletedLog(generation, id, onDate))` case:
    keep its highlight logic and additionally, if a deletions record is
    `.awaitingApply` with `intent.logID == id`, `intent.date == onDate` and
    `generation == state.sessionGeneration`, send
    `.deletions(.settled(record.id))`. Restructure the current early-return
    `guard` so this runs whether or not the highlight matches.
  - Extract the two existing session-expiry branches (`.diary` delegate at
    `DiaryDay.swift:131-141` and `.latest` delegate at `:180-191`) into
    `private func expireSession(_ state: inout State, generation: UInt64) -> Effect<Action>`
    with the same guards and order, plus `rowFailure = nil` and
    `.send(.deletions(.expire))` (Step 4b adds `.rowActions(.expire)`).
    Both existing branches call it, unchanged in behaviour.
- View (`DiaryDay.Content`): every computation listed under Projection reads
  `store.displayedDay` instead of `visibleDay`. Rows get the trailing swipe
  action and a `.contextMenu` with Edit (sends the existing open-editor
  action) and Delete (`.deleteRow`). Both are omitted when the session is
  expired, the date is changing, `rowWorkStopped`, or the row is busy. The failure
  `Notice` (tone `.error`, message from `rowFailure`,
  `messageIdentifier: "diary.rowActionError"`, action Retry
  `diary.rowActionError.retry` → `.retryRowFailure`, dismiss
  `diary.rowActionError.dismiss` → `.dismissRowFailure`) goes in the header
  section after the existing notices, behind the placeholder gate.
  `canOpenNutrition` also requires `deletions.hiddenLogIDs(on: selectedDate).isEmpty`.

`DiaryTab` (`App/DiaryTab.swift`):

- `Delegate` gains `.logDeletePending(id: UUID, foodName: String, logID: String, date: LocalDiaryDate)`
  and `.logDeleteRestored(id: UUID, intent: DiaryDeleteIntent)`.
- `.diary(.delegate(.deletionStarted(id, foodName, logID, date)))` →
  `.send(.delegate(.logDeletePending(id:foodName:logID:date:)))` (all fields kept).
- `.diary(.delegate(.deletionRestored(id, intent)))` →
  `.send(.delegate(.logDeleteRestored(id:intent:)))`.
- **Existing** `.diary(.delegate(.openLogEditor(id, date, _)))` case
  (`DiaryTab.swift:93-110`): also return `.none` when
  `state.diary.busyLogIDs.contains(id)` or `state.diary.rowWorkStopped`,
  right before it builds the editor from the current snapshot.
- Every new handler below (`deletionStarted`, `deletionRestored`,
  `deletionCommitted`, and in Step 4b `logMoved`, `logCopied`) first returns
  `.none` when `state.diary.rowWorkStopped` or
  `state.diary.diary.isSessionExpired`, so a delegate emitted before cleanup
  causes no fan-out after it.
- `.diary(.delegate(.deletionCommitted(_, intent)))` →
  `.send(.applyAuthoritativeMutation(DiaryMutationDelivery(generation: state.sessionGeneration, editor: .deleted(id: intent.logID, date: intent.date, notice: nil))))`.
  Settlement happens in `DiaryDay`'s `applyDeletedLog` case, as above.

`WindowRoot` (`App/WindowRoot.swift`, `App/WindowModels.swift`):

- `LogToast` gains `public let kind: Kind` with
  `public enum Kind: Equatable, Sendable { case logged, copied, deleted(UUID), restored, moved(MealSlot) }`
  and keeps its other fields (for `.deleted`/`.restored`/`.moved`, `logID`
  and `date` are the row's). `message`, `tone`, `actionTitle` switch on kind
  then phase: `.deleted` → "Deleted %@", tone `.info`, action "Undo";
  `.restored` → "Restored %@", `.success`, no action; `.moved(slot)` → "Moved
  to %@" (slot name), `.success`, no action; `.copied` → "Copied to Today",
  phases as `.logged`. Every place that rebuilds a toast copies `kind`.
- `private func showToast(_ toast: LogToast, state: inout State) -> Effect<Action>`:
  if the current toast is `.deleted(id)` and not the same toast, add
  `.send(.diaryTab(.diary(.deletions(.commit(id)))))`; set `state.toast`;
  start the dismiss timer. Every place that sets a new toast uses it
  (`.logged`, the undone/failed rebuilds, the new kinds).
- `State.pendingRestoreDeletionID: UUID?`.
- `.diaryTab(.delegate(.logDeletePending(id, foodName, logID, date)))` →
  guard `!isEndingSession`; `showToast` a `.deleted(id)` toast with that
  `logID`, `date`, `foodName`.
- `.diaryTab(.delegate(.logDeleteRestored(id, intent)))` → guard
  `!isEndingSession` and `pendingRestoreDeletionID == id`; clear it;
  `showToast` a `.restored` toast from `intent.logID/date/foodName`.
- `showToast`, `dismissTapped`, `signOut` and `endSession` set
  `pendingRestoreDeletionID = nil`.
- Every new handler (`logDeletePending`, `logDeleteRestored`, `logMoved`,
  `logCopied`) rejects while `isEndingSession`.
- `undoTapped`: first `if case let .deleted(id) = toast.kind`: guard not
  ending session; set `state.toast = nil`; cancel the timer; send
  `.diaryTab(.diary(.deletions(.restore(id))))` and set
  `pendingRestoreDeletionID = id`. **Do not** check or set `pendingUndo`. Otherwise the existing network-Undo code for `.logged`/`.copied`
  only.
- `dismissTapped` and `timerFired`: if the toast is `.deleted(id)`, also send
  `.commit(id)`.
- New `.sceneDidEnterBackground`: if the toast is `.deleted`, clear it and
  cancel the timer; always send `.diaryTab(.diary(.deletions(.commitUndoable)))`.
- `signOut` and `endSession`: first `.send(.diaryTab(.diary(.stopRowWork)))`,
  then the existing clearing.
- `toastContent`: the action is disabled by `pendingUndo != nil` only for
  `.logged`/`.copied`. Pass `feedback`: logged/copied (shown), undone,
  restored, moved → `.success`; undoFailed → `.error`; deleted →
  `.impact(weight: .medium)`; undoing → `nil`.

`AppRoot` (`App/AppRoot.swift`): `Action.background`;
`Content.onChange(of: scenePhase)`: `.active` → `.foreground` (unchanged),
`.background` → `.background`. Reducer: `.background` → when signed in and
the window exists, `.send(.window(.sceneDidEnterBackground))`.

`Ui/Toast.swift`: `ToastContent` gains `let feedback: SensoryFeedback?` and an
initializer parameter `feedback: SensoryFeedback? = nil`. When the argument
is nil, derive it from the tone (`.success` → `.success`, `.error` →
`.error`, else `nil`), so existing callers keep today's haptics. `WindowRoot`
always passes it explicitly. Replace
the two tone-based modifiers with one
`.sensoryFeedback(trigger: content?.id) { _, newID in newID == nil ? nil : content?.feedback }`.
No domain types, no localization.

Strings: `diary.row.edit` "Edit", `diary.row.delete` "Delete",
`toast.deleted` "Deleted %@", `toast.restored` "Restored %@",
`diary.rowActionError.delete` "Couldn't delete %@.",
`diary.rowActionError.retry` "Retry", `diary.rowActionError.dismiss`
"Dismiss".

Unit tests: Test plan, Step 3. UI journeys (+2):
`testDiarySwipeDeleteUndoRestoresWithoutDelete`,
`testDiarySwipeDeleteCommitsOnceOnDismissAndFailureOffersRetry`.

### Step 4a: Fixture (Python only; parallel with Step 2 or 3)

Files: `frontend-ios/UITests/NativeCompletionQAMockServer.py`,
`frontend-ios/UITests/NativeCompletionQAMockServerTests.py`. Nothing else
(the Swift side of these fields is Step 4b).

- `log_put_attempts`: count every `PUT /api/logs/{id}` before the existence
  check; reset to 0; in `/__qa/state`.
- Reset knob `fail_log_put_once`: one 503 without changing the row; state
  fields `fail_log_put_once`, `log_put_fail_once_armed`; listed in
  `/__qa/health` capabilities beside `fail_log_delete_once`.
- `POST /api/logs` idempotency, matching the backend:
  - Fingerprint: `log_date`; `meal_slot` (or `None`); `device_timezone`
    trimmed (empty → `None`); item `type` and `id`; quantity amount as
    `Decimal(amount).normalize()` string; unit exactly; notes exactly (or
    `None`).
  - Order: count the attempt; then, if the key is known: same fingerprint →
    200 with the **current** stored log for that id (it may have been edited
    by PUT since); different fingerprint → 409. Only then apply the
    `fail_once` knob, then create.
  - Store `key → (fingerprint, log id)` only after a successful create. A
    failed request reserves nothing. Deleting the log removes its key (a later
    replay creates a new row). Reset clears the map.
- Single-log `POST /api/logs`: keep an absent or `null` `meal_slot` as
  `None` instead of defaulting to Breakfast (today
  `str(body.get("meal_slot") or "breakfast")`, `NativeCompletionQAMockServer.py:1676-1683`);
  allow `None` in `make_log`. Add a contract test creating and replaying an
  unslotted keyed log (`meal_slot` stays `None`).
- `POST /api/logs` accepts `item.type == "meal"` (seeded `qa-meal-1`), using
  that meal's nutrients, if it doesn't already.
- Python tests for every rule: counter on 200 and 404 PUT, fail-once
  consumes once and leaves the row, replay returns the same id, replay after a
  PUT returns the edited log, 409 on a changed body, no reservation after
  fail-once, replay after DELETE creates a new id, meal create, reset
  isolation.

### Step 4b: Move to and Copy to Today (app)

Files:
`Component/Diary/DiaryRowActions.swift` (new),
`Store/DiaryRowActionsClient.swift` (new),
`Page/Diary/DiaryDay.swift`, `Data/DiaryModels.swift`,
`App/DiaryTab.swift`, `App/WindowRoot.swift`, `App/WindowModels.swift`,
`App/NativeWindowRuntime.swift` (register the live client next to
`logUndoClient`),
`Resources/Localizable.xcstrings`,
`Tests/DiaryRowActionsTests.swift` (new),
`Tests/DiaryRowActionsClientTests.swift` (new, encoded request bodies),
`Tests/DiaryTabTests.swift`, `Tests/WindowRootTests.swift`,
`UITests/CalCoCriticalJourneysUITests.swift` (fixture payload fields
`log_put_attempts`, `fail_log_put_once`, `log_put_fail_once_armed` in
`FixtureStatePayload`/`MockCounts`/`parseFixtureState`, excluded from
`canonicalObject` like `log_delete_attempts`; `resetFixture(failLogPutOnce:)`;
the two journeys; any affected call site),
`scripts/ui_test_timings.json`, `scripts/test_ui_test.py`.

Types (binding names). Intents and reducer state/action/delegate payloads are
`public`, `Equatable`, `Sendable`. The dependency client is `Sendable` only.

```swift
// Data/DiaryModels.swift
public struct DiaryMoveIntent: Equatable, Sendable {
    public let id: UUID
    public let logID: String
    public let date: LocalDiaryDate
    public let foodName: String
    public let toSlot: MealSlot
}
public struct DiaryCopyIntent: Equatable, Sendable {
    public let id: UUID
    public let sourceLogID: String
    public let sourceDate: LocalDiaryDate
    public let foodName: String
    public let destinationDate: LocalDiaryDate
    public let timeZone: String
    public let mealSlot: MealSlot?
    public let item: ItemReference
    public let quantity: NutritionQuantity
    public let notes: String?
    public let idempotencyKey: String
}
public enum DiaryRowActionIntent: Equatable, Sendable {
    case move(DiaryMoveIntent)
    case copy(DiaryCopyIntent)
    public var id: UUID { switch self { case let .move(i): i.id; case let .copy(i): i.id } }
    public var sourceLogID: String { switch self { case let .move(i): i.logID; case let .copy(i): i.sourceLogID } }
}
// DiaryRowFailure gains: case move(DiaryMoveIntent), case copy(DiaryCopyIntent)

// Store/DiaryRowActionsClient.swift
public struct DiaryRowActionsClient: Sendable {
    public enum Failure: Error, Equatable, Sendable { case sessionExpired, sessionChanged, requestFailed }
    public var move: @Sendable (LogUndoClient.RequestContext, DiaryMoveIntent) async -> Result<FoodLog, Failure>
    public var copy: @Sendable (LogUndoClient.RequestContext, DiaryCopyIntent) async -> Result<FoodLog, Failure>
}
// DependencyKey: liveValue/testValue = an "unimplemented" value returning .failure(.requestFailed),
// registered as `diaryRowActionsClient`, exactly like LogUndoClient (Store/LogUndoClient.swift:44-108).
```

The live client mirrors `LogUndoClient.live`: check
`isCurrentSession(accountID, generation)` before and after; 401 →
`.sessionExpired`; other errors → `.requestFailed`. `copy` builds
`CreateLogRequest(logDate: intent.destinationDate, deviceTimeZone: intent.timeZone, mealSlot: intent.mealSlot, item: intent.item, quantity: intent.quantity, notes: intent.notes, idempotencyKey: intent.idempotencyKey)`,
encodes it with a `JSONEncoder` using `[.sortedKeys, .withoutEscapingSlashes]`,
and calls `client.createLogRaw(body)` on the `CalCoAPIClient`
(`Api/LogsAPI.swift:14`), using the returned `FoodLog` (ignore the status
code: 201 and 200 are both success). `move` sends
`client.updateLog(id: intent.logID, body: UpdateLogRequest(mealSlot: .value(intent.toSlot)))`
(`Api/LogsAPI.swift:23`).

`DiaryRowActions.State`: `accountID`, `generation`,
`inFlight: [String: InFlight]` (source log id →
`public struct InFlight: Equatable, Sendable { public let intent: DiaryRowActionIntent; public var awaitingApply: Bool }`),
`isStopped = false`.
Actions: `.move(DiaryMoveIntent)`, `.copy(DiaryCopyIntent)` (internal: built
and validated by `DiaryDay`), `.completed(intentID: UUID, logID: String, Result<FoodLog, DiaryRowActionsClient.Failure>)`,
`.expire`, `.delegate(.moved(FoodLog, DiaryMoveIntent) | .copied(FoodLog, DiaryCopyIntent) | .failed(DiaryRowActionIntent) | .sessionExpired(generation: UInt64))`.
Each request is `.cancellable(id: CancelID.request(logID))`. A completion
applies only when `inFlight[logID]?.intent.id == intentID` and not
`isStopped`. Copy success and every failure remove the entry. **Move success
keeps the entry with `awaitingApply = true`** (the row stays busy) until
`.settled(logID:)`, which `DiaryDay` sends from its post-scope observer of
`.diary(.applySavedLog(generation, log, replacingID, onDate))` when
`log.id == logID`, `onDate` is the returned log's date and
`awaitingApply == true` (the fan-out sends `applySavedLog` for every affected
date, visible or not; `App/DiaryMutationFanout.swift:68-86`). Busy release
never waits for the refresh GET. `.expire` sets `isStopped = true`, cancels
all, clears `inFlight`; while stopped, `.move`, `.copy` and `.completed` do
nothing. Add `.settled(logID: String)` to the actions.

`DiaryDay`:

- `State.rowActions: DiaryRowActions.State`; `busyLogIDs` =
  `deletions.busyLogIDs ∪ Set(rowActions.inFlight.keys)`.
- `Scope(state: \.rowActions, action: \.rowActions) { DiaryRowActions() }`
  next to the deletions scope.
- Entry actions `.moveRow(id: String, to: MealSlot)` and `.copyRow(id: String)`
  with the same guards as `.deleteRow`, plus: move target is enabled and not
  the row's slot; copy only when `diary.selectedDate != diary.today` and the
  log has `itemReference` and `quantity`. The reducer builds the intent:
  `id = uuid()`, copy `idempotencyKey = uuid().uuidString.lowercased()`,
  `destinationDate = diary.today`, `timeZone = TimeZone.current.identifier`.
- `.retryRowFailure` gains `.move(intent)` → `.rowActions(.move(intent))`
  and `.copy(intent)` → `.rowActions(.copy(intent))` (same intent, same
  key), after the busy/teardown guards.
- `.rowActions(.delegate(.failed(intent)))` → `rowFailure = .move/.copy`;
  `.sessionExpired` → `expireSession`; `.moved`/`.copied` → forward as
  `DiaryDay` delegates `.logMoved(FoodLog, toSlot: MealSlot)` /
  `.logCopied(FoodLog)`.
- New case in the existing `Reduce` (it currently falls into `default`):
  `.diary(.applySavedLog(generation, log, _, onDate))` → if
  `generation == state.sessionGeneration` and
  `rowActions.inFlight[log.id]?.awaitingApply == true` and
  `onDate == ` that entry's move intent `date` (a slot-only Move keeps the
  date), send
  `.rowActions(.settled(logID: log.id))`; otherwise `.none`.
- `expireSession` and `.stopRowWork` also send `.rowActions(.expire)`.
- View: context menu adds `Menu(String(localized: "diary.row.moveTo"))` with
  one `Button` per allowed slot (`DiaryLabels.mealSlotName`) and, when
  allowed, `Button(String(localized: "diary.row.copyToToday"), systemImage: "doc.on.doc")`.
  Busy rows show a trailing `ProgressView` and have no actions.

`DiaryTab` (both handlers guarded as in Step 3): `.diary(.delegate(.logMoved(log, toSlot)))` →
`.concatenate(.send(.applyAuthoritativeMutation(DiaryMutationDelivery(generation: state.sessionGeneration, logs: [log]))), log.logDate == selected ? .send(.diary(.highlightLog(id: log.id, date: log.logDate))) : .none, .send(.delegate(.logMoved(log, toSlot:))))`;
`.diary(.delegate(.logCopied(log)))` → fan-out with `logs: [log]`, then
`.send(.delegate(.logCopied(log)))`.

`WindowRoot`: `.diaryTab(.delegate(.logMoved(log, slot)))` →
`showToast(kind: .moved(slot))`; `.diaryTab(.delegate(.logCopied(log)))` →
`showToast(kind: .copied, phase: .shown)` for product and meal items (the
existing product-only guard stays on `.logged` only).

Strings: `diary.row.moveTo` "Move to", `diary.row.copyToToday` "Copy to
Today", `toast.moved` "Moved to %@", `toast.copied` "Copied to Today",
`diary.rowActionError.move` "Couldn't move %@.",
`diary.rowActionError.copy` "Couldn't copy %@.".

UI journeys (+2): `testDiaryContextMenuMoveToLunchWritesOncePut`,
`testDiaryContextMenuCopyToTodayWritesOnceAndUndoDeletes`.

### Step 5: Guards, docs and verification

- `scripts/test_design_system.py`: confirm it passes unchanged (no new `Ui/`
  file, no new status colours). If the Toast feedback change trips a rule,
  update the rule with a reason.
- Refresh `ui_test_timings.json` from the final four-simulator run (replace
  every `null`).
- Docs: `docs/ios-overhaul-plan.md` Phase 5 "Done" with verification;
  `docs/qa-runbook.md` (swipe, Undo, Move, Copy manual checks);
  `docs/ios-design.md` Diary section if it describes the old links.
- Orchestrator: clean build, unit, scripts, fixture tests, lint, full UI
  suite on four simulators, manual QA (below).

## Orchestration protocol

Roles:

- **Orchestrator (main session):** owns decisions, writes each task file,
  reads every diff, runs verify and all UI tests, commits, signs off. The
  final check is never delegated.
- **Implementer:** one per step (Step 4 has 4a and 4b).
- **Test planner:** wrote the Test plan below (Decisions win on conflict).
- **Adversarial reviewers:** the plan reviewer (done) and one per step,
  using `/tmp/calco-orch/REVIEW-TEMPLATE.md`, read-only, running verify
  itself, in a different session from the implementer.

Models: `openai/gpt-6.1-sol#medium`; when exhausted or rate-limited,
`openai/gpt-6-luna#medium`; then `opencode-go/deepseek-v4.1-flash#max`.
Steps 0, 3 and 4b and every reviewer use the first model only; if it is
unavailable the orchestrator waits (or does the work itself) instead of
handing them to a weaker model. Steps 1, 2 and 4a may fall back.

Per-step loop:

1. Orchestrator writes `/private/tmp/calco-orch/p5/task-<step>.md`: this
   step's section verbatim, the relevant Test plan section, base revision and
   counts, file list, Derived Data dir `/tmp/calco-orch/dd-p5-<step>`, report
   path `/tmp/calco-orch/reports/p5-<step>.md`.
2. Implementer works until verify `all` prints `OVERALL rc=0`, writes the
   report, replies.
3. Orchestrator: `git status --short` / `git diff --stat` match the file list;
   reads the whole diff; greps removed identifiers and keys; reverts one
   behaviour line in a scratch worktree to confirm a new test fails.
4. Reviewer writes `/tmp/calco-orch/reports/review-p5-<step>.md`. BLOCKER and
   MAJOR findings go back to the **same** implementer session with the
   orchestrator's ruling on each. At most two fix rounds; then the
   orchestrator finishes the step.
5. Orchestrator runs the step's UI journeys, fixes flakiness only by fixing
   its cause, commits (`feat(ios): …` / `test(ios): …`), and records the
   revision and counts under Progress.

## Test plan

Written by the test-planner subagent against this revision and checked by
the orchestrator. Where it and the Decisions or Steps disagree, the Decisions
and Steps win.

Basis: revised `docs/ios-phase5-plan.md`, including the round-3 restore-token, terminal-cleanup and move-apply-barrier additions; all three adversarial reviews (`review-p5-plan.md`, `review-p5-plan-r2.md`, `review-p5-plan-r3.md`); testing rules, Phase 4 precedent, UI inventory, and baseline test/client sources. The latest plan's Decisions and step file lists are binding. All source ranges below are **baseline** ranges, not post-edit positions.

Only this report was written. No repository edits, test execution, git state changes, or simulator operations.

### Shared conventions and evidence bar

- No constructor/field-assignment tests. Prove user-visible output, effect delivery, real transport encoding, authorization, or a reachable async race. Preserve existing assertions; no existing Swift test is deleted by Phase 5.
- Use exhaustive `TestStore`, deterministic `uuid`, `TestClock`, counted dependencies, and actor-backed held clients with explicit entry/release/cancellation acknowledgements. No unit sleeps. Finish effects and release every continuation. The DELETE fake needs independent gates keyed by record/owner UUID, not the existing single-continuation `UndoGate`.
- For handoff races, use a **test-only effect-envelope reducer** around the production reducer: map the selected emitted request/delegate into a mailbox action, receive/assert that envelope exhaustively without reducing the child, run cleanup or a newer action, then replay the exact captured payload as a feature action. Unselected actions route normally. This controls delivery of an actually emitted action without changing production APIs, skipping unhandled actions, or manually fabricating a supposedly accepted request. Apply the same harness at the DiaryDay → DiaryTab and tab → WindowRoot boundaries for delayed delegates.
- `G` = generation, `account` = account ID, `T` = today, `H = T - 1`. Unit fixtures mirror the HTTP fixture: `hist-log-001…008`, each 100 g, 100 kcal, 1 g protein, 20 g carbs, 0.5 g fat; goal 2000/150/250/70; all slots enabled. Oats 001 and Yogurt 002 are breakfast; Rice 003/Beans 004 are lunch; Pasta 005/Sauce 006 are dinner; Apple 007 is snack; Tea 008 is late-night snack. Oats notes: `"Native QA historical breakfast"`; Tea notes: `"Retained slot"`.
- Assert `DiaryDay.State.displayedDay` against actual reducer behavior, never a separately filtered test fixture. Hidden IDs are date-scoped; raw `diary.visibleDay` remains authoritative and unchanged by starting or undoing deletes. Summing displayed logs must give all four totals: eight rows `(800,8,160,4)`, seven `(700,7,140,3.5)`, six `(600,6,120,3)`. Check slot calories and slot emptiness on the same projection; view consumption of that projection is additionally exercised by UI/manual checks.
- `busyLogIDs` is the union of every delete record's **log ID** (in the undoable, committing or **awaitingApply** phase) and row-action `inFlight.keys`. Real UI entries must be validated **before** a child request action is emitted. An after-the-fact parent `.none` cannot undo a `Scope`'s effect.
- Parent stories/UI use only `DiaryDay` entry actions `.deleteRow(id:)`, `.moveRow(id:to:)`, `.copyRow(id:)`, `.retryRowFailure`, `.dismissRowFailure`, `.stopRowWork`. In `DiaryTab`, wrap as `.diary(entry)`; in `WindowRoot`, wrap as `.diaryTab(.diary(entry))`. The editor still uses the existing `.diary(.delegate(.openLogEditor))` case inside DiaryDay, and DiaryTab rechecks busy/stopped/expired state before actual presentation. Test child actions directly **only in component tests, when receiving genuine internal routing, or when replaying an already-emitted action to model a queued cleanup race**, never as a substitute for parent validation.
- Internal routes: `.deletions(.delete(DiaryDeleteIntent))`, `.deleteNow(intent)`, `.restore(id)`, `.commit(id)`, `.commitUndoable`, `.completed(id, result)`, `.settled(id)`, `.expire`; row actions `.move(DiaryMoveIntent)`, `.copy(DiaryCopyIntent)`, `.completed(intentID:logID:_:)`, `.settled(logID:)`, `.expire`. Neither child owns failure or Retry actions. One `DiaryDay.rowFailure: DiaryRowFailure?` owns all recovery; there are no `failureRevision` or child failure counters.
- A successful DELETE becomes `.awaitingApply`; the hidden overlay remains until the existing DiaryDay `.diary(.applyDeletedLog(generation:id:onDate:))` observer, **after the DiaryEntries scope**, sends `.deletions(.settled(id))`. DiaryTab emits the mutation only; it must not send settlement immediately after `.applyAuthoritativeMutation`.
- Use the binding declaration `LogToast.Kind.deleted(UUID)` (`.deleted(id)`). Restored carries the full captured intent: `.restored(id:intent:)` → `.deletionRestored(id:intent:)` → `.logDeleteRestored(id:intent:)`. `.logDeletePending(id:foodName:logID:date:)` keeps all started metadata. WindowRoot sets `pendingRestoreDeletionID` on local Undo and accepts feedback only for that ID; a newer `showToast`, dismissal, sign-out or `endSession` invalidates it. Restoring the row and accepting its delayed **feedback** are separate assertions.
- Cleanup is terminal: child `isStopped = true` precedes cancellation/clearing; queued internal requests/completions cannot restart either child. DiaryDay drops mutation-child delegates after `rowWorkStopped` or session expiry; DiaryTab's new delegate handlers also return `.none` when its Diary state is stopped or session-expired. WindowRoot drops every new feedback handler while `isEndingSession`. Only a fresh session State resets stopped state. Move awaits local application in `InFlight(intent:awaitingApply:)`; it stays busy until the matching post-scope `applySavedLog`/settlement, not until the network refresh.
- `DiaryDeleteIntent`, `DiaryMoveIntent`, `DiaryCopyIntent`, `DiaryRowActionIntent`, `DiaryRowFailure` and reducer payloads are public/Equatable/Sendable; the dependency client is **Sendable only**. `CreateLogRequest` remains internal to `DiaryRowActionsClient`. Client signatures are `.move(context, intent)` / `.copy(context, intent)`, with failure `.sessionExpired | .sessionChanged | .requestFailed`.
- UI counters: `P = log_post_attempts`, `D = log_delete_attempts`, `U = log_put_attempts`, `A = logs_get_attempts`, `C = logs_get_commits`. Deltas are against a named settled boundary. Assert A and C separately, `logs_get_in_flight == 0`, and batch in-flight count 0 at settled boundaries. U is introduced in 4a and decoded in 4b; do not require its Swift field in Step 3.
- All UI reset dates derive H from fixture `today`; never hard-code a calendar date. T starts empty; H has exactly eight seeded IDs. From loaded T, navigating to H adds A +1/C +1, separately accounted for before each mutation baseline.
- Preserve `diary.summary.calories` as the real-loaded gate and its parser shape: standalone logged integer, goal caption with `"of "`/`"kcal"`, remaining subtree. Keep progress and three macro IDs; grams labels retain current/target and `" g"`. Placeholders never carry summary/log IDs or `"Just logged"`.
- **Step 0 dependent** selectors/mechanisms: header swipe target/gesture; row-versus-cell swipe target and Delete leaf query; native long-press context-menu and nested Move submenu queries; section membership/frame anchors; distant-row highlight scroll completion. The expected stable container is `app.collectionViews["diary.list"]`, frozen by the spike, and each log remains one `app.buttons["diary.log.<id>"]`. Context-menu items use exact English labels, not identifiers.
- Keep 25 existing critical methods, adding precisely two in Step 3 and two in 4b: **25 → 27 → 29**. Helpers are not test methods. Never add a private `test…` pseudo-test or an extra journey without an orchestrator plan change.

### Existing Swift unit disposition ledger

Each step's A section incorporates this exact-name ledger. “Keep” means preserve the behavioral assertions; Step 3 may mechanically supply `LogToast.kind = .logged` in `shownToast`, and account IDs in `DiaryDay.State` test setup where correct request ownership requires them. Do not silently rewrite logged-Undo expectations as delete-Undo expectations.

#### `Tests/DiaryTabTests.swift` — keep all

| Method | Regression protected / affected steps |
|---|---|
| `testAddFoodLogDismissesSheetPopsToDiaryAndDeliversLog` | Logging delivery/navigation, 2/3/4b. |
| `testBarcodeAdHocChoicesKeepHistoricalAddFoodContext` | Historical host context, all. |
| `testBarcodeAdHocSuccessReturnsToDiaryWithoutPortionFeedback` | No accidental ad-hoc copy/logged-toast expansion, 4b. |
| `testFoodLogSessionExpiryClosesSheetAndBubbles` | Session/stale result teardown, 3/4b. |
| `testAddFoodLogHighlightsVisibleRowAndClearsAfterTwoSeconds` | Scroll acknowledgement before highlight timer, replacement revision, 2/4b. |
| `testLatestSessionExpiryClearsAndCancelsHighlight` | Highlight cancellation, 3/4b. |
| `testDiaryRowEditorUsesCurrentLogAndDeduplicatesTopEditor` | Existing idle-row tap/Edit behavior, 2/3/4b. |
| `testDirtyEditorBackDismissesOnlyEditorAndPreservesParentRoute` | Editor discard/navigation unchanged. |
| `testEditorSaveAndDeleteDeliverAuthoritativeChanges` | Immediate confirmed editor Delete remains distinct, 3/4b. |
| `testEditorSaveOnVisibleDayWaitsForAuthoritativeReadBeforeNotice` | Editor Notice ordering is not changed to toast-only, 3/4b. |
| `testOpenNutritionClampsFutureDateAndTodayChangedUpdatesIt` | Toolbar relocation does not change report date routing, 1. |
| `testMealsSheetOpenCloseAndLoggedMutation` | Existing meal-log fanout, 4b. |
| `testChildSessionExpiryAndOpenSettingsDelegate` | More items still open Settings; expiry routing, 1/3. |

#### `Tests/WindowRootTests.swift` — keep all

- `testLeavingSearchTabCancelsCameraPreparation`
- `testOpeningSettingsFromDiaryStopsAddFoodCamera`
- `testSelectingAnotherTabCancelsTypedSearchLookupAndRejectsOldHit`
- `testOpeningSettingsFromDiaryCancelsTypedAddFoodLookupAndRejectsOldHit`
- `testTabSwitchPreservesAllTabNavigationAndUpdatesSearchContext`
- `testDiaryOpenSettingsSelectsAccountRootAndClearsClipboardReceipt`
- `testLeavingSettingsTabClearsOwnedClipboardReceiptAndRetainsPath`
- `testDiaryMutationFromSearchAndLibraryForwardsExactLogAndDate`
- `testSettingsGoalAndPreferencesWritebackReachesDiary`
- `testTodayChangedFansOutSettingsThenDiaryThenOtherTabs`
- `testLoggedFoodShowsToastAndAutoDismissesAfterSixSeconds`
- `testReplacingToastRestartsDismissTimerAndDismissCancelsIt`
- `testUndoSuccessDeliversAuthoritativeDeleteAndRemovedToast`
- `testUndo404IsSuccess`
- `testUndoFailureRequiresExplicitRetryAndThenSucceeds`
- `testUndoIsSingleFlightAndStillDeletesWhenItsToastIsReplaced`
- `testStaleUndoCompletionCannotMutateNewSession`
- `testCurrentUndoUnauthorizedExpiresSessionWithoutDeleting`
- `testSessionExpiryFromEveryTabBubblesOnce`

Step 3 adapts only required helper/model plumbing. Preserve network-Undo single flight for `.logged` replacements; local `.deleted(deletionID:)` restore is a separate branch. Existing completion-ID protection, no duplicate mutation Notice, six-second lifetime, 404 success and no automatic retry stay intact. Step 4b also preserves `.copied` kind through undoing/undone/failed reconstruction.

#### `Tests/AppRootTests.swift` — keep all

- `testBootstrapInitialSnapshotTransitionsToSignedOut`
- `testActiveSecondWindowStartupDoesNotResetGeneration`
- `testSignedInSnapshotTeardownsLoginState`
- `testUnsupportedSnapshotTeardownsLoginState`
- `testOldGenerationSnapshotIsIgnored`
- `testSubscriptionCancellationFinishesCleanly`
- `testDismissUnsupportedAccountUsesClientAndUpdatesFromSnapshot`
- `testSigningInSnapshotPreservesLoginStateAndTypedFailure`
- `testSignedInSnapshotPreservesWindowForSameUserAndGeneration`
- `testSignedInSnapshotRebuildsWindowForNewGeneration`
- `testSignedInSnapshotRebuildsWindowForAccountChange`
- `testUnauthorizedFromWindowUsesCurrentGenerationOnly`
- `testSignOutOrAccountSwitchClearsSettingsClipboardReceipt`

New lifecycle stories in Step 3 supplement, not replace, startup/cache/clipboard assertions.

#### Other named regression files — keep unchanged

`Tests/DiaryEditorBridgeTests.swift`:

- `testAuthoritativeSavedLogWinsOverStaleRefetch`
- `testAuthoritativeDeleteTombstoneSurvivesStaleRefetch`
- `testMutationNoticeIsGenerationAndDateGuarded`
- `testStaleCompletionCannotMutateNewerState`
- `testMutationNoticeWaitsForAuthoritativeReadCompletion`
- `testMutationNoticeReadyIsRecheckedAfterRead`
- `testDiaryTabProjectsNoticeOnlyAfterCompletionDelegate`
- `testRealPreWriteHeldGetIsInvalidatedByOrderedFanoutBeforeAuthoritativeRead`
- `testOrdinaryDuplicateRefreshCoalescesWhileInFlight`
- `testCancelledReadReleasesSlotSoNextPullRefreshIssuesExactlyOneGet`

`Tests/DiaryLatestTests.swift`:

- `testMutationInvalidatesAllDatesAndRefreshesVisibleOnce`
- `testNonVisibleMutationInvalidatesWithoutFetch`
- `testEditorSaveVisibleInvalidatesLatestAndRefreshesOnce`
- `testEditorSaveNonVisibleInvalidatesLatestWithoutFetch`
- `testEditorDeleteNonVisibleInvalidatesLatestWithoutFetch`

`Tests/DiaryRefreshCancellationTests.swift`:

- `testPullRefreshStaysPendingThroughStaleGenerationAndDateCompletions`
- `testDateChangeDropsStalePullCompletionAndKeepsNewDatePending`
- `testSessionExpiryDropsPreResetPullCompletion`
- `testCanceledObserverDoesNotCancelValidPullRead`
- `testDateChangeSettlesStalePullWaiterWithoutSpillover`
- `testSessionExpirySettlesPullWaiter`

`Tests/LogUndoClientTests.swift.testLiveDeleteNormalizesMissingAndGuardsSessionAtBothEdges`: retain production 404/401/failure/pre-and-post session guards; the new deletion reducer uses this same client.

These files are not writable in Steps 1/2/3/4b unless expressly listed. No new tests there are necessary: add integrated read-race stories to authorized `DiaryTabTests`/`WindowRootTests`. Existing synthetic stale-token checks are not substitutes for the new real held-fetch stories.

### Step 1 — compact summary and root toolbar

#### A. Existing tests

Keep the ledger unchanged. No Swift reducer-test edits: allowed app source is view-only `Page/Diary/DiaryDay.swift`, plus localization and named UI helper/call-site edits. `DiaryTab` toolbar ownership is not changed.

#### B. New TestStore tests

None. A “toggle assigns mode” or toolbar initializer test fails the keep/delete bar. The existing preferences journey exercises a real Grams → Percent tap.

#### C. UI journeys/helpers — exact baseline edits

All ranges are `UITests/CalCoCriticalJourneysUITests.swift`.

| Existing location | Required edit; assertions retained |
|---|---|
| `testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt:380-400` | Replace only Edit Goals/Manage Slots entries in the stable-control array with `diary.menu`; keep/add `diary.nutrition`. **Do not open More here.** Keep all numeric/progress/macro/date/latest/Add Food checks. Settings journeys exercise the actual hidden items. |
| `testNativeDiarySettingsGoalWritebackUpdatesTodayWithoutFetch:718-727` | Replace direct scroll/tap of Edit Goals with `openDiaryMenuItem(Identifier.editGoals, label: "Edit goals")`; retain `settings.sheet`, the exact valid 2230 save, zero Diary-fetch writeback and exact date-navigation reads. |
| `testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections:843-850` | `setMacroMode("Percent")` replaces Menu tap/`selectMenuOption("Percent")`; keep percentage labels and persisted mode across preferences/date changes. |
| Same method `854-858`, `966-974` | `openDiaryMenuItem(Identifier.manageSlots, label: "Manage meal slots")` replaces direct reveal/tap; retain Settings barriers and exact slot persistence. |
| `prepareHistoricalFanout:3061-3066` | Use `setMacroMode("Percent")`, keep `assertMacroModePercent`, and open Manage meal slots via the helper. Protects `testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce:2941-3000` and `testNativeDiaryLibraryMetadataSaveDoesNotRefreshOrMutateDiary:3002-3054`; all goal/slot/row/date/write/read assertions remain. |
| `assertFanoutSettingsPreserved:3201-3204` | Use the menu helper instead of direct reveal/tap; retain exact Settings/domain canonical equality through 3241. |
| `assertDefaultGoalAndSlots:3511-3520` | Use the menu helper; retain 2000/150/250/70 and all enabled slots. Protects `testNativeDiaryLatestBreakfastRead401ThenRealRelogin:3564-3716`; keep real 401/relogin diagnostics. |
| `testAPIKeySecretSceneAndDiscardGuards:5203,5269` | Both Edit Goals taps use the helper; preserve secret/revoke and dirty 2299 draft/tab restoration. |
| `testDiaryHistoricalNutritionDetailsReportOpensAndReturnsWithExactHistory:4877-4889` | After collecting all eight IDs, explicitly call `revealDiaryTopControl("diary.calendar")` **before** `isTodaySelected`/calendar-label read. Assert toolbar `diary.nutrition` is hittable and tap it directly; revealing Nutrition must not stand in for revealing the date row. Keep 800 kcal/8 g, exactly one H report request, all rows and date on Back. |
| `revealDiaryTopControl:2418-2431` | Keep bounded scrolling for calendar/header; a direct toolbar hit does not promise header visibility. Never call it for an unopened More item. |
| `assertMacroModePercent:2621-2631`, `assertDefaultGramModeAndTargets:3481-3508` | Keep unit/target/label checks; rename only diagnostic “menu” to “toggle” if desired. |
| `selectMenuOption:2143-2152` | Delete the helper only if no caller remains. |

New binding helper signatures: `openDiaryMenuItem(_ identifier: String, label: String)` opens `diary.menu`, waits `Timeout.short` for the identifier then exact label fallback, asserts one actionable leaf and taps once; `setMacroMode(_ word: String)` reads the current label and taps at most twice until it contains the requested word. No unconditional toggling when already in the target mode. Keep `readCalorieSummary:2040-2084`, macro parsing and launch helpers `1752-1822` unchanged.

The toolbar must be on the `DiaryDay.Content` outer Group: hidden for session expiry; More enabled in all other phases; Nutrition disabled unless loaded and not changing date. Step 3 adds date-scoped pending-delete disabling. Existing editor and report journeys must not acquire the root toolbar on pushed pages (manual verification, no fragile source-layout assertions).

#### D. Fixture/Python

None; existing Settings/goal/read fixtures are adequate.

#### E. Timings/count

25 methods; 25 timing keys in each family; `scripts/test_ui_test.py:187` remains 25. No duration is invented. The orchestrator focuses on existing journeys #1/#4/#5/#9/#10/#11/#21/#24 on iPhone 13 mini/iPad mini.

#### F. Manual QA

Compact bar/text layout, root-only toolbar, labels/44 pt targets, Grams/Percent selection haptic; VoiceOver label “Macros: Grams/Percent”, hint “Switches between grams and percent”; light/dark/AX3 and iPad landscape.

### Step 2 — List, header swipe, skeleton identifier

#### A. Existing tests

Keep all ledger tests, especially the six refresh-cancellation stories and the highlight scroll acknowledgement/revision story. No reducer changes. No new `Ui/` primitive/redaction implementation.

#### B. New TestStore tests

None: native List/gesture/AX presentation is not a reducer behavior change.

#### C. UI journeys/helpers — exact edits

- `scrollContainer(marker:):2265-2271`: prefer `app.collectionViews["diary.list"]` whenever present, even if the lazy summary marker is detached; retain the scoped existing scrollViews/collectionViews/tables fallback for non-Diary hosts. Do not select arbitrary unrelated scroll surfaces. Step 0 freezes whether another native query is necessary.
- `testNativeDiarySettingsGoalWritebackUpdatesTodayWithoutFetch:788-822`: replace `app.scrollViews.firstMatch`, its existence assertion and horizontal swipes at 789-791/808 with the **Step 0 dependent** header swipe helper and a real header hittability assertion. Reacquire the header after navigation. Preserve H 800/1200/2000, T 0/2230/2230, C +1 each/in-flight 0; also assert A +1 each, not merely the eventual summary.
- `waitForDiarySummaryVisible:1030-1045`, `isDiarySummaryFrameInViewport:161-169`, `scrollToElement:2359-2382`, `collectHistoricalLogIDs:2384-2400`, `revealDiaryTopControl:2418-2431`, `revealFanoutControl:3310-3329`: adapt host lookup to the stable List; preserve bounded swipes, actual visible/hittable frame checks, and exact eight-row collection.
- `waitForJustLoggedDiaryRow:1913-1939`, `justLoggedDiaryRows:2030-2033`, `logQaAppleFromDiary:1941-2028`: preserve exactly one highlighted **button**, actual log ID and visible frame; do not replace with cell-existence checks.
- First-login pull-refresh `403-579` and `diaryRefreshRowVisible:1023-1028`: keep one definitely held GET, zero writes while held, and the changed row visible after release. Do not change `.refreshable` ownership or weaken native gesture geometry.
- Editor journeys `testNativeDiaryEditorSaveFreshRecentLoggedRowAppliesOnce:1168-1274` and `testNativeDiaryEditorDeleteHistoricalRowAppliesOnce:1276-1396`: an idle-row tap still opens the editor. No semantics change.
- Recheck all calendar reads following scrolling, specifically report `4877-4889` already corrected in Step 1, fanout `3092`, `3121-3124`, `3166-3169`, `3230-3238`, and portion return `3969-3973`. Explicitly reveal the calendar if the caller no longer guarantees it; no change to date equality assertions.
- All 25 journeys use the loaded Diary gate/container; the full four-simulator suite is required. No names are removed/renamed.

Held date-change skeleton coverage is specified in the Step 3 new Undo journey so it lands with its two new methods. Step 2 now expressly permits every affected call-site/journey-body edit, including goal-writeback; no scope conflict remains. During `showsDayPlaceholder`, only the date row and skeleton exist: no summary/notices/sections. `dayPlaceholder` gets only `diary.skeleton`; initial loading keeps `diary.loading`; the loaded List uses `diary.list`.

#### D. Fixture/Python

None. Reuse finite one-shot `/__qa/logs-get/arm` and release with guaranteed teardown.

#### E. Timings/count

Remain at 25 methods/25 keys/expected count 25. Step 0 throwaway test discovery/timings changes belong only in the spike worktree. List fallback requires user approval and rewritten downstream acceptance; do not silently substitute context-only deletion.

#### F. Manual QA

Section/card appearance, refresh/cancellation feel, row swipe versus header swipe, distant inserted/moved highlight visibility and Reduce Motion, fixed header skeleton, iPad return scroll/toolbar behavior, AX3/landscape.

### Step 3 — `DiaryDeletions`, toast kinds/feedback, background

#### A. Existing tests

Keep the ledger. Mechanical `shownToast:202-220` `.logged` kind addition is allowed; ordinary `.logged` product-only behavior and network-Undo single flight remain unchanged. Editor Delete stays immediate/confirmed with its existing Notice. No `.neutral` tone or `Notice.swift` changes: Deleted visual tone is `.info`; feedback is separate.

#### B. New TestStore tests — exact names, setup/actions/assertions

Add only to new `Tests/DiaryDeletionsTests.swift` and allowed `DiaryTabTests`, `WindowRootTests`, `AppRootTests`. DELETE calls capture `LogUndoClient.RequestContext(accountID: account, generation: G, ownerID: record.id)` plus log ID/date. Parent stories begin with `.deleteRow`; Retry/Dismiss use parent actions. Receive internal actions exhaustively. Component tests alone construct `DiaryDeleteIntent` and send `.delete(intent)`/`.deleteNow(intent)`.

1. **`DiaryDeletionsTests.testDeleteRestoreCommitAndAwaitingApplyKeepRequestOwnership`** — `.delete(intentA)` emits `.started(id: A, foodName: ..., logID: 001, date: H)`; no call. `.restore(A)` removes undoable A and emits `.restored(id: A, intent: intentA)` with the full captured log/date/name, no request. Start again and send `.commit(B)` twice: one held call, owner B, phase committing; `.restore(B)` emits nothing. Release with 204 → `.completed(B, .success(.deleted))` → phase awaitingApply plus `.committed(id: B, intent: intentA)`. Hidden/busy B persists; duplicate completion/commit/restore does nothing. Only `.settled(B)` removes awaitingApply. A fresh 404/`.alreadyMissing` story has identical success behavior. `.settled` cannot remove undoable/committing records.
2. **`DiaryDeletionsTests.testDeleteNowStartsImmediatelyAndFailureDelegatesCapturedIntent`** — `.deleteNow(intentA)` starts committing immediately, with no `.started`/Undo; held failure removes the record and emits `.failed(intentA)`. The child has no failure state. Advance 30 s: no automatic request. A new `.deleteNow(intentA)` (parent-validated Retry) gets a new record ID; the old completion cannot settle it; new success awaits application until settled. Same-source child single flight prevents a duplicate internal request, independently of the parent's busy guard.
3. **`DiaryDeletionsTests.testAtomicSecondDeleteAndBackgroundMaintainOneUndoableAfterEveryAction`** — `.delete(A)` → one undoable A/D = 0; `.delete(B)` in **one** reduction → A committing/B solely undoable/one held call for A, even before receiving started B. `.commitUndoable` → A/B committing/zero undoable records/two calls. For `.restore(A)` (stale Undo), `.commit(A)`, another `.commitUndoable`, late started delegates and duplicate completions: after **every** send/receive, assert undoable count 0 or 1, exact phase/owner IDs, and unchanged calls unless a unique undoable transition committed. Stale restore emits no `.restored`. Extend with a third delete C while A/B are held to prove independent records.
4. **`DiaryDeletionsTests.testExpireIsTerminalForExistingAndAlreadyRoutedDeletes`** — Create committing A/B, awaitingApply C and undoable D. `.expire` sets `isStopped` before clearing/cancelling; zero requests for D. Deliver queued `.delete(intentE)`, `.deleteNow(intentF)`, `.commit(A)`, `.commitUndoable`, `.restore(D)`, old completions (success/401/failure) and settlement: zero new records/calls/delegates. State cannot restart except through fresh-session construction. Fresh pre-expire sub-stories prove sessionChanged drops only its own record and current 401 emits captured G expiry, never committed. No retained child failure/Retry state.
5. **`DiaryTabTests.testDisplayedDayFiltersAllDeletePhasesWithoutMutatingRawSnapshot`** — Loaded H/highlight 001; `.diary(.deleteRow(id: 001))` accepts the current displayed row, clears the highlight, sends `.deletions(.delete(capturedIntent))`, then deletionStarted → `.logDeletePending(id:foodName:logID:date:)` with exactly 001/H, not the current selected date. Display has 7 rows/totals 700/7/140/3.5; raw 8 rows remain unchanged. All slot/group computations read the projection. An actual restore/child acknowledgement restores the same raw row/order/notes/quantity. Parent-delete the single snack 007 → displayed slot empty/Repeat latest eligible, raw slot still present. All phases hide IDs; another date is unaffected. Zero network requests on the first local start/restore.
6. **`DiaryTabTests.testRefetchContainingHiddenIDAndUndoUseFreshRawRow`** — Start a real held refresh with a registered token; send parent `.deleteRow(id: 001)`; the accepted full 8-row response contains updated 001 notes/portion. The updated raw row is accepted but displayed 001 remains hidden; all four totals exclude it. Restore emits acknowledgement and exposes the updated row exactly once, never inserting the captured old snapshot. D = 0. Commit/refetch/no-resurrection is tested separately with exhaustive ordering below.
7. **`DiaryTabTests.testSuccessfulDeleteNeverReappearsBetweenCompletionAndSettlement`** — Exhaustive TestStore, loaded H with 001 and **no matching highlight** (catches the existing observer's early-return bug), held DELETE and held post-mutation GET. Start via `.deleteRow`, receive routing/delegates, commit record A, release with 204. After each individual send/receive, record displayed IDs/totals, record phase and tombstone. Required order: `.deletions(.completed(A, success))` sets awaitingApply; `.delegate(.committed(id: A, intent: ...))`; DiaryDay/DiaryTab forward; `.applyAuthoritativeMutation(editor: .deleted(...notice: nil))`; latest invalidated; `.diary(.diary(.invalidateCachedDay(...)))`; matching `.diary(.diary(.applyDeletedLog(generation: G, id: 001, onDate: H)))` installs the tombstone via DiaryEntries **before** the observer emits `.diary(.deletions(.settled(A)))`. Before `applyDeletedLog`, the record must exist in awaitingApply; at the settled action, the tombstone already contains 001. The display after **every action** excludes 001/totals 700, including while the GET is held. Record removal must not wait for GET. Release GET containing stale 001 using its genuine token: the row stays absent. Check that second-date/wrong-G/wrong-log `applyDeletedLog` actions cannot settle A; the matching action works whether highlight is nil, points elsewhere or matches. Assert exactly one mutation/one visible H read/no Notice; repeat the 404 success branch. Do not use `skipReceivedActions`, nonexhaustive assertions or merely compare final state.
8. **`WindowRootTests.testPendingDeleteUndoShowsRestoredOnlyAfterOwnedAcknowledgement`** — Parent-delete A → `.deleted(A)` with 001/H/full metadata, “Deleted Historical Oats”/info/Undo. Advance 5999 ms; `.undoTapped` clears the toast/cancels the timer, sets `pendingRestoreDeletionID = A`, emits restore A and leaves `pendingUndo` untouched; **no Restored toast yet**. Child `.restored(id: A, intent: intentA)` forwards the full intent; matching `.logDeleteRestored(id: A, intent:)` clears the pending token and builds Restored from intent 001/H, even if the selected date changed. Display restored/D = 0/no POST/no GET; the old timer does nothing. A wrong ID or stale restore for a committing/unknown record has no Restored acknowledgement. Dismiss/sign-out/`endSession` while acknowledgement is pending clears the token; a later acknowledgement cannot show feedback.
9. **`WindowRootTests.testPendingDeleteTimeoutDismissReplaceAndBackgroundCommitOnce`** — Fresh stories: timeout at 5999 ms gives D = 0/6000 ms gives D = 1; dismiss → `.commit(id)`; `.logged(other, ownerID:)` → `showToast` commits the old ID; background → **always** `.commitUndoable`, even if toast is nil or a non-Deleted toast is currently shown. Each unique record starts one held call; duplicate commit/old timer/background gives no extra call. Background clears only the Deleted toast; a logged replacement remains subject to its normal timer. Release with 204/404: real awaitingApply → `applyDeletedLog` → settled, one visible fetch/no Notice. No row resurrection or new-toast overwrite.
10. **`WindowRootTests.testDeleteADeleteBBackgroundAndStaleUndoPreserveAtomicOwnership`** — Parent-delete A → parent-delete B while A's toast is still shown; B's child reduction immediately commits A and inserts B as the sole undoable record, independently of delegation. Receive replacement commit A (no-op), background → commit undoable B, then stale `.restore(A)` representing queued old Undo. After **every** reducer action, assert undoable count ≤1, A/B hidden, calls A = 1/B = 1, and no acknowledgement/Restored for A. Test before all started delegates finish as well as after; stale Undo cannot restore committing A or select an arbitrary record.
11. **`WindowRootTests.testSecondDeleteCommitsFirstAndUndoRestoresOnlySecond`** — A 001 → B 002 starts A atomically; display has 6 rows/totals 600. Undo B restores only B **after child acknowledgement**/totals 700; A remains held and hidden. A success → its own awaitingApply/tombstone/settlement; failure → row A restored/`rowFailure.delete(A)`/totals 800. Replacement commit A is idempotent. No B mutation.
12. **`WindowRootTests.testMultipleDeleteCommitsSettleOutOfOrderWithoutResurrection`** — Parent A → B → dismiss/background B before A resolves; distinct held calls/owner IDs, no cancellation. All success/failure permutations and completion orders: before results, display has 6 rows/totals 600; one failure gives 700, both success gives 600, both failure gives 800. Each success gets its own mutation/tombstone/awaitingApply settlement; each failure alone reappears and sets central `rowFailure` to that intent. If both fail, the later failed delegate wins; dismiss reveals nothing older. Assert the unrelated record is untouched after each step. Hold/release mutation GETs in controlled order for exact counts; never conflate deliveries with potentially coalesced network reads.
13. **`WindowRootTests.testCommittingDeleteStaysHiddenAcrossRefreshAndLeaveReturnToDate`** — Hold A's commit on H; select T/settle one GET, return H while A is still held/settle an actual GET containing A: raw 8 rows/displayed 7 rows/all four totals filtered, busy A preserved, Nutrition disabled on H/enabled on T. Resolve A success → one H mutation read/tombstone then record removed; failure → display 8 rows/central failure A. Separate resolution while T is visible: H invalidated/no T mutation GET, return H gives one fresh GET. Date navigation never itself commits or resets the deadline.
14. **`WindowRootTests.testDeleteFailureRetryFromAnotherDatePreservesIntentAndNotice`** — A's commit returns requestFailed → `rowFailure.delete(A)`; select T and preserve the failure (the placeholder temporarily hides the Notice). During the active date change, parent `.diaryTab(.diary(.retryRowFailure))` is rejected with zero requests. After the load settles, Retry validates busy/session/stopped state, clears `rowFailure` and emits `.deleteNow(A)` immediately for H, with no toast/Undo. Duplicate Retry → none; D = 2 only. T unchanged/no GET; return H while held shows A hidden; success gives one visible H refresh. `.dismissRowFailure` removes the failure/no HTTP/no older error. Advance 30 s before Retry: D = 1 only. Off-date Retry after the load settles must not require the source in the current `displayedDay` or a matching selected date.
15. **`WindowRootTests.testDeleteUndoRemainsEnabledWhileLogUndoIsInFlight`** — Real `.logged(L)` → network Undo held; parent-delete B → Deleted toast. The action is enabled despite `pendingUndo` (test the actual projection if exposed; otherwise check manually in UI). `.undoTapped` clears B's toast and sends restore B; Restored appears only after acknowledgement; D remains 1 for L. Release L success and failure in fresh stories: only L's success mutation; an old failure cannot replace Restored; B is not committed. Advance past B's deadline: D remains 1.
16. **`WindowRootTests.testNetworkUndoAndRowDeleteCommitUseIndependentCancellation`** — Hold network Undo L; parent-delete B → dismiss/background B. Both calls enter, B committing and pending Undo L coexist. Release in either order, with success/failure variants: each gets its own mutation/failure; no other-record cancellation/toast overwrite. The local commit ID is not the network `undoRequest` ID.
17. **`WindowRootTests.testTabDateAndPresentationChangesRetainUndoableDelete`** — Parent-delete A, advance 1 s; tab/date/sheet/idle-other-row editor/report navigation sends no commit/HTTP and does not reset the timer. The original 6 s deadline commits once even over a sheet, or Undo after return works if before the deadline. An enabled different-date Nutrition report does not commit A; same-date Nutrition disabling is verified in UI/projection, not by injecting a toolbar-disabled open action.
18. **`WindowRootTests.testSignOutStopsRowWorkWithoutCommittingUndoableDelete`** — Actual parent-delete A → `.signOut` → `.diaryTab(.diary(.stopRowWork))`: stopped true, `rowFailure` cleared, child expires/records drop, session client sign-out once, no expiry delegate from stop, D = 0 after 7 s. Committing A/B plus undoable C variant: cancel A/B/no C request; late completion ignored. Entry `.deleteRow`/Retry after stopping emits zero child requests. `endSession` likewise sends `stopRowWork`, not deletions-only cleanup.
19. **`DiaryTabTests.testEveryUnauthorizedSourceUsesOneExpiryHelperAndStopsDeletionWork`** — Fresh stores with highlight/`rowFailure`, held commit A and undoable B. Feed current G unauthorized through actual DiaryEntries, DiaryLatest and DiaryDeletions delegates in separate stories. One expiry forward, highlight/failure cleared, Diary/latest expired, deletions expired/cancelled, B never requested; repeated same-G/old-G expiry ignored. In Step 4b, extend with held move/copy and row-actions 401. No duplicate helper branch that forgets cleanup.
20. **`AppRootTests.testBackgroundForwardsToWindow`** — Signed in with actual undoable A → `.background` → `.window(.sceneDidEnterBackground)` → `commitUndoable`/one DELETE; repeated background gives no extra call. Signed-out/bootstrap background gives no window action/HTTP; foreground unchanged. The held result settles with normal fanout.
21. **`AppRootTests.testSessionReplacementDropsDeleteRecordsAndRejectsLateResults`** — Actual snapshot sign-out/account switch/new G while undoable A/committing B: zero A requests/B cancelled; the new window has clean records/failure/toast; an old completion cannot mutate or expire it. Retain original cache/clipboard assertions.

22. **`WindowRootTests.testDelayedRestoreAcknowledgementKeepsNewerLoggedAndDeletedToast`** — Two fresh composed stories. Parent-delete A → Undo clears presentation/sets restore token A; let child restore A remove the row overlay and emit full `.restored(id: A, intent:)`, holding its already-produced final feedback delegate. (a) Show newer Logged L; (b) parent-delete B and show newer Deleted B. Both `showToast` paths clear the restore token. Deliver old `.logDeleteRestored(id: A, intent:)`: A's row is restored, but the newer toast ID/kind/message/timer remains byte-for-byte equivalent and no Restored feedback appears. In case (b), B's record **remains undoable**, D = 0/no accidental commit of B; its own Undo still restores B. Advance to A's old deadline without crossing B's deadline: no early B commit. Wrong-session/ending-window cases also ignore acknowledgement. Use full intent metadata; never reconstruct A from the selected date/name.
23. **`DiaryTabTests.testDeleteRequestsAndDelegatesAlreadyEmittedBeforeStopAreIgnoredAfterStop`** — Accept parent `.deleteRow` or `.retryRowFailure`, capture the produced child `.delete(intent)`/`.deleteNow(intent)`; reduce `.stopRowWork` and child expiry first, then deliver the captured request: zero HTTP/records, `isStopped` true. Repeat unauthorized-helper ordering. Capture genuine emitted started/failed/committed/restored delegates before cleanup, deliver afterward: no `rowFailure`/DiaryDay forward/fanout. Also test an already-forwarded DiaryDay delegate reaching DiaryTab after stop; its new handlers return `.none` while `state.diary.rowWorkStopped` or session-expired, so no outgoing mutation. At WindowRoot, final `.logDeletePending`/`.logDeleteRestored` while ending produces no toast/token; child expiry is not merely cancellation of currently running effects. Use the explicit test-only action mailbox/outer recorder and exhaustive receives to create the ordered handoff, not blanket skipped actions.

`ToastContent.feedback` is not a new reducer: do not test its initializer defaults alone. In window transition stories, assert semantic kind/message/action/phase and stable/new toast IDs. Check actual feedback host mapping and the single-ID sensory modifier by code review/manual QA: logged/copied/undone/restored/moved success; undoFailed error; deleted medium impact; undoing nil. No visual `.neutral` branch.

#### C. UI journeys — precisely two additions

Keep existing immediate editor delete (`1276-1396`) and logged Undo (`3994-4062`, `4064-4118`) unchanged: same notices, POST/DELETE counts and +2 GETs for visible log then Undo. New swipe/context helpers go alongside row helpers `1895-2033`; List-aware reveal uses `diary.list`, not the presence of the lazy summary.

**`testDiarySwipeDeleteUndoRestoresWithoutDelete`**

1. Reset the normal seed/launch T; validate initial 0/2000/2000. Arm the next H GET with `/__qa/logs-get/arm`, `changed_row: false`, guaranteed `defer` release/`ownedLogsGetHold` teardown. Header navigation uses the **Step 0 dependent** frozen target.
2. While the H GET is held: A +1/C +0/in-flight 1; `diary.skeleton` and date row exist; summary, real meal rows, notices and Add Food/Repeat latest are absent under the placeholder gate. Skeleton has no summary/log IDs or highlighted descendants. More available; Nutrition disabled. Release: H 800/1200/2000, skeleton gone/A +1/C +1/in-flight 0, exact eight IDs. Snapshot B after this navigation; reveal the calendar before reading its date.
3. Reveal `diary.log.hist-log-001`; swipe left and tap its Delete leaf (**Step 0 dependent**). Immediately assert row gone, summary 700/1300/2000, calendar unchanged, A = B.A/C = B.C/P = 0/D = 0/count 8/original fixture IDs. `diary.nutrition` disabled; no report opens by tapping the disabled control; More enabled.
4. `toast.message == "Deleted Historical Oats"`, enabled `toast.undo` label “Undo”; tap once. The same 001 returns with original 100 g/title, 800/1200/2000, exact `"Restored Historical Oats"`/no Undo. Nutrition reenabled. No editor mutation Notice.
5. Bounded negative observation across at least 7 s (no blind sleep) proves D = 0 past the original deadline; Restored toast eventually gone. Final P = 0/D = 0/A = B.A/C = B.C/count 8/exact seeded IDs; U = 0 added in 4b after decoding. Context-menu Delete/full swipe remain manual; this method's primary gesture is reveal-then-tap Delete.

**`testDiarySwipeDeleteCommitsOnceOnDismissAndFailureOffersRetry`**

1. Reset `failLogDeleteOnce: true`; launch T → H adds A +1/C +1; B after settled H 800. Swipe-delete 001 (**Step 0 dependent**); assert local 700/D = 0/Nutrition disabled before `toast.dismiss`.
2. Dismiss once → D = 1, failure knob consumed/row restored to 800, Nutrition reenabled, exact `"Couldn't delete Historical Oats."` in `diary.rowActionError`; Retry/Dismiss IDs available. P = 0/count 8/A = B.A/C = B.C.
3. A bounded 1.2 s negative predicate proves no automatic D = 2 retry. Tap `diary.rowActionError.retry` once. DELETE #2 begins **immediately**, with no new Deleted toast/Undo window or dismissal. Assert row absent/700, Notice cleared, D = 2/count 7/exact original IDs minus 001/P = 0.
4. Success causes exactly A = B.A +1/C = B.C +1/in-flight 0, no mutation Notice; Nutrition reenabled after settlement. Past the old toast deadline, D remains 2. U = 0 checks land only in 4b.

#### D. Fixture/Python

No fixture source changes. Existing delete count/fail-once and held logs GET contracts suffice; all their Python tests remain unchanged.

#### E. Timings/count

Add the two exact method keys as `null` to **both** `deviceFamilies.ios.tests` and `.ipados.tests` in `scripts/ui_test_timings.json`, in the same edit as the Swift methods. Update `scripts/test_ui_test.py:187` from 25 → 27. No method removal. Unit baseline 257 increases by actual new methods, not sub-story count; record the measured result.

#### F. Manual QA

Delete medium-impact feedback despite `.info` visual tone; Restore success; local Undo accessible during unrelated network Undo; VoiceOver Actions/Delete/context menu/Notice Retry; full swipe; per-kind toast announcement once; background best effort; pending-date Nutrition disabled; last row not obscured. AX3/light/dark/iPad landscape.

### Step 4a — fixture (Python files only)

#### A. Existing tests

Keep all 40. Affected exact names/dispositions:

- **Keep** `test_normal_log_create_batch_and_ad_hoc_are_unkeyed:480-524`: its requests have no key and remain independent creates; P = 3/count 12 and no public `idempotency_keys` diagnostic unchanged.
- **Keep** `test_fail_once_returns_ordinary_503_then_accepts_resubmission:526-552`: ordinary 503/no mutation, then explicit resubmission.
- **Adapt** `test_put_meal_log_recomputes_and_preserves_invalid_state:1192-1226`: additionally U = 1 after valid PUT/U = 2 after rejected PUT; retain 150 g recomputation and unchanged row after invalid serving.
- **Keep** `test_log_delete_attempts_count_success_and_missing_row_and_reset`, `test_fail_log_delete_once_keeps_row_then_allows_retry`, `test_health_advertises_log_delete_fail_once_capability:601-667`.
- **Keep** `test_protected_route_requires_session_cookie`, `test_legacy_account_binding_header_is_rejected`, `test_reset_unblocks_parked_logs_get_without_ghost_state`, `test_logs_get_changed_row_reset_and_expiry_isolation`, plus all remaining meal/quantity/nutrition/barcode/batch/hold contracts. New instrumentation must preserve existing guards/reset epochs.

#### B. New TestStore tests

None; no Swift edits or dependencies in this parallel step.

#### C. UI journeys/helpers

None edited in 4a. Swift payload/reset changes belong to serial 4b, avoiding overlap with Steps 2/3.

#### D. Fixture edits and new Python contract tests

Only `UITests/NativeCompletionQAMockServer.py` / `NativeCompletionQAMockServerTests.py`. Existing routes: reset 528-668; health capabilities 722-728; state 904-958; single POST 1626-1695; log PUT 1814-1889; DELETE 1926-1951.

- Reset U to 0, the private replay map, and configured/armed PUT flags. State exposes U/`fail_log_put_once`/`log_put_fail_once_armed`; health advertises the knob. Increment U before the existence check; one 503 causes no domain mutation.
- Replay map is **key → fingerprint/log ID**, not cached response-only: on replay, return the current stored log with 200 and no append, including subsequent PUT edits. Exact fingerprint: date; slot or None; timezone trimmed/empty → None; item type/ID; quantity `str(Decimal(amount).normalize())`; unit exactly; notes exactly or None. Ignore JSON key order/server names/nutrients/created ID. Order is attempt counter → known key with same fingerprint gives 200/different fingerprint gives 409 → `fail_once` → create/store key only on success. Successful DELETE releases only that log's key; reset clears the map. Lock all operations; expose no replay keys/payloads.
- Product and seeded `qa-meal-1` single POST both use the correct item/nutrient path. Preserve nil/omitted slot for unslotted copy rather than defaulting it to breakfast; `CreateLogRequest` omits nil slot and encodes nil notes as null. Do not change batch/ad-hoc contracts.

Use actual HTTP through `MockContractTests.request`, with reset/login per case. Exact new names:

| Test | Sequence / exact behavior assertions |
|---|---|
| `test_log_put_attempts_count_success_missing_and_reset` | Slot-only PUT for 001 to lunch returns 200/U = 1; GET 001 confirms same ID/H/100 g/notes/lunch; missing PUT returns 404/U = 2/no domain change; reset/login gives U = 0/original 001 breakfast/count 8/P = 0/D = 0. |
| `test_fail_log_put_once_preserves_row_and_consumes_only_once` | Reset knob true → U = 0/configured true/armed true; PUT 001 returns 503/U = 1/armed false/configured true/row unchanged; identical explicit PUT returns 200/U = 2/lunch/count 8; default reset clears flags/U. |
| `test_health_advertises_log_put_fail_once_capability` | Health returns 200/capability true regardless of the current reset knob. This is external discovery, not an initializer assertion. |
| `test_keyed_product_post_replay_returns_existing_log_once` | Product body K → 201/P = 1/count 9; exact replay returns 200/P = 2/count 9/same ID. PUT changes quantity/slot/notes; replay the **original create body** → 200/P = 3/current edited log/no append. Fresh normalization sub-stories: 100/100.0/1E+2 and padded/canonical timezone replay with 200/same ID; blank/omitted/null timezone normalizes to None; exact notes/unit remain significant. Arm existing `fail_once` through test fixture state under lock without resetting the map: known same key → 200, known conflict → 409, failure knob still armed; unknown key → 503 consumes the knob/count unchanged, retry unknown key → 201. Count every attempt exactly; replay/conflict must not consume the create failure. |
| `test_keyed_post_conflicting_fingerprint_fields_return_409` | Change each **semantically different** field independently in fresh subtests (date/slot/timezone/item type/item ID/amount 125 versus 100/unit/notes, including notes whitespace) after valid K: 409/P = 2/count 9/original row unchanged. Numeric-format-only/timezone-padding changes are not conflicts. Use valid alternatives; never accept 400 validation as proof of 409. |
| `test_failed_keyed_post_does_not_reserve_key` | Reset `fail_once`; K returns 503/P = 1/count 8; Retry same K returns 201/P = 2/count 9; replay returns 200/P = 3/count 9; no mutation before successful create. |
| `test_deleting_keyed_log_releases_key_for_new_create` | K returns 201 → DELETE returns 204/D = 1/count 8; a new POST with the same K/body returns 201/P = 2/count 9/new ID; old ID returns 404. Repeated DELETE returns 404/D = 2 and must not delete/release the new log's entry; replay K returns 200/P = 3/count 9/new ID retained. |
| `test_reset_clears_replay_map_counters_and_failure_flags` | Create K/arm and consume the PUT flag, then reset/login: U/P/D = 0/default flags false/original 8 rows; K again returns 201/P = 1/count 9/new ID, no stale replay or conflict. Preserve epoch/session isolation. |
| `test_keyed_meal_post_and_replay_use_meal_nutrients` | `qa-meal-1`/100 g/K returns 201 then 200/same ID/P = 2/count 9/`item.type` meal/`item.id` qa-meal-1; nutrient values equal meal preview for 100 g, not an invented product snapshot. Delete/release is verified by the generic release test above. |
| `test_unkeyed_and_unslotted_posts_preserve_optional_contract` | Fresh sub-stories: unkeyed identical POST returns 201 twice/distinct IDs/P = 2/count 10. For **product and meal**, keyed POST with absent `meal_slot` → 201/returned `meal_slot is None`; replay with explicit null slot → 200/same ID/None; GET and `/__qa/state` log slot are also None. Reverse null-create/omitted-replay likewise. Null notes stay null. No implicit Breakfast. P = 2/count 9 per keyed pair; keyed/unkeyed creates do not deduplicate each other. Allow None in the `make_log` annotation; do not convert None using `str()`. |

Ten new methods → planned fixture count **40 → 50**. Subtests do not add methods. Concurrent same-key access can be an extra sub-story of the replay test (a barrier starts two requests; statuses 201/200, same ID/count 9/P = 2), not an eleventh method.

#### E. Timings/count

No Swift method/timing/count changes; source count is still 25 if 4a lands before 3, otherwise 27. Script baseline 110 unchanged; Python count 50 is planned, not a run claim.

#### F. Manual QA

None specific; fixtures are verified by HTTP contracts.

### Step 4b — `DiaryRowActions`, immutable intents, live client

#### A. Existing tests

Keep the complete ledger. `LogUndoClientTests` remains the shared delete transport contract. Ordinary `.logged` remains product-only; `.copied` explicitly accepts product **and meal**, never ad-hoc. No changes to `DiaryMutationFanout.swift`, request builders, `Notice.swift`, or other unlisted files are needed.

#### B. New TestStore tests and encoded transport tests

New authorized files: `Tests/DiaryRowActionsTests.swift`, `Tests/DiaryRowActionsClientTests.swift`, plus DiaryTab/WindowRoot tests. Parent entries are `.moveRow(id:to:)`, `.copyRow(id:)`, `.retryRowFailure`, `.dismissRowFailure`, `.stopRowWork`. DiaryDay builds immutable intents; children accept only internal `.move(intent)`/`.copy(intent)`. Completion is `.completed(intentID: I.id, logID: sourceID, result)` (third payload unlabeled in the binding declaration). `inFlight[sourceID]` is `InFlight(intent: ..., awaitingApply: Bool)`, not a bare intent. Copy success/failures remove entries; Move success retains a busy awaitingApply entry until post-scope `.applySavedLog` acknowledgement → `.rowActions(.settled(logID:))`. Neither child owns failure/Retry state. Both have terminal `isStopped`.

1. **`DiaryRowActionsTests.testSingleFlightFailureAndAwaitingApplySettlement`** — Internal `.move(I)` enters a held client for 001. Repeated move/copy on 001 gives one call. Failure removes the entry and emits `.failed(.move(I))`; advance 30 s: no automatic request and no child failure state. Resend identical I as parent Retry would: one further request; success emits `.moved(returned, I)` but retains `inFlight[001].awaitingApply == true`. Duplicate move/copy/completion while awaitingApply starts no HTTP/emits no duplicate success. `.settled(logID: 001)` removes it; settlement of another ID or a still-network-active entry does nothing. Fresh copy sub-story: success removes its entry immediately and emits `.copied(created, J)`.
2. **`DiaryTabTests.testCopyRetryRetainsCapturedIntentAcrossTodayRollover`** — Loaded H/today T; parent `.copyRow(id: 001)` emits `.copy(I)` with captured source 001/H, destination T, actual timezone, slot/item/100 g/notes/K. Hold a duplicate entry: one call. Failure delegates to **parent** `rowFailure = .copy(I)`. Advance 30 s/no auto-retry, then real `.todayChanged(T + 1)` and navigation retain the failure. Parent `.retryRowFailure` clears it and sends identical I: same intent ID/key/destination T/timezone/body, regardless of current Today. Duplicate Retry gives no third call. Success invalidates captured T, not T + 1. A new explicit parent tap after settlement yields J.id ≠ I.id/J.key ≠ K/destination T + 1. Compare the captured timezone; never change OS settings. Encoded-client tests independently prove identical Retry bytes under changed ambient inputs.
3. **`DiaryRowActionsTests.testDifferentRowsAndStaleSameSessionCompletionsAreIndependent`** — Hold move I/001 and copy J/003 concurrently. Move I success retains awaitingApply; `.settled(logID: 001)` permits a fresh move K/001. Inject old I completion while K is held, and correct K.id with wrong log ID: no delegate/entry removal/error. Actual K success and J success settle independently in either order; K remains busy until its own settlement, J removes immediately. Per-source cancellation cannot cancel the other row. Retry intentionally reuses the captured intent ID; do not demand a new ID for copy Retry.
4. **`DiaryRowActionsTests.testExpireIsTerminalForQueuedRequestsAndLateCompletions`** — Hold move/copy, plus an awaitingApply move on a third row. `.expire` sets `isStopped` before cancelling/clearing. Deliver previously produced `.move(I)`/`.copy(J)`, old completion success/401/failure and settlement afterward: zero new calls/entries/delegates. Current pre-expiry 401 emits captured G sessionExpired; ordinary failure emits `.failed(intent)`; sessionChanged drops silently. Only constructing a fresh session State resets stopped state; no retry/action can revive it.
5. **`DiaryTabTests.testParentEntriesRejectStaleMenusBusyRowsAndStoppedWork`** — Hold a real parent `.moveRow(id: 001, to: .lunch)`. Existing editor route `.diary(.diary(.delegate(.openLogEditor(id: 001, date: H, generation: G))))` must not create a path. Parent `.deleteRow(id: 001)`, `.copyRow(id: 001)`, another move and `.retryRowFailure` for busy 001 emit no request actions/no extra HTTP. Parent-delete 003 succeeds independently; while 003 is undoable/committing/awaitingApply, Move/Copy/Delete for 003 are rejected. Fresh guard sub-stories: stale menu ID missing from `displayedDay`, hidden source, disabled/current Move target, Today/ad-hoc/nil-quantity Copy, real session-expired/date-changing transitions, and `.stopRowWork`; disallowed fresh actions give P/D/U = 0 and unchanged children. Retry twice after failure sends one captured child request because the parent clears `rowFailure` once; busy Retry cannot overwrite work. No direct child request is used to test a UI guard. Retry during an active date change is rejected with zero requests; off-date Retry after the load settles sends immediately and does not require the row in `displayedDay` or a matching selected date.
6. **`DiaryTabTests.testMoveFanoutKeepsBusyUntilLocalApplyAndReadsVisibleDateOnce`** — Parent move 001 → Lunch held; not optimistic: breakfast/800/busy 001/no GET. Success retains awaitingApply and busy 001 before delegates/fanout. Receive child `.moved(log, I)` → DiaryDay `.logMoved(log, toSlot: .lunch)` → exact `DiaryMutationDelivery(generation: G, logs: [log])`, latest/H invalidation and `.diary(.diary(.applySavedLog(generation: G, log: mappedReturned, replacingID: 001, onDate: H)))`. DiaryEntries applies first; only the post-scope observer emits `.diary(.rowActions(.settled(logID: 001)))`, also checking `onDate` equals the in-flight move intent's `date`. Assert busy remains true until that action, with the local row already Lunch when released; no wait for the held refresh GET. Insert editor/Delete/Move/Copy attempts between client success and matching settlement: no editor/extra HTTP. Wrong-generation/wrong-row/wrong-date local application must not release 001. After settlement, the editor uses the returned Lunch row. Exactly one H GET, ID 001 once, quantities/notes/other 7 rows preserved, totals 800; no editor.saved envelope/queue/show mutation Notice. Matching highlight and `.logMoved(log, toSlot: .lunch)` are still emitted.
7. **`DiaryTabTests.testMoveHighlightStartsAfterVisibleScrollAndRejectsOldRevision`** — Same real move flow into a distant slot; highlight requested for returned ID/H but no clock expiry before actual `.highlightScrollCompleted(id:revision:)`. Send matching acknowledgement; at 1999 ms still highlighted, at 2 s cleared. A newer move highlight replaces it; old acknowledgement/`clearRevision` cannot clear the newer target. Use the existing highlight mechanism frozen by Step 0, not a new assumed timer implementation.
8. **`DiaryTabTests.testMoveCompletionAfterDateChangeUpdatesOwnerWithoutWrongDayHighlight`** — Hold H move, navigate T/settle read; release H success. H invalidated/applied, T unchanged/no mutation GET/no highlight on T/no Notice. Return H gives one fresh read with 001 at lunch. A prewrite held H fetch returning breakfast cannot override the saved returned row (retire its actual token via fanout); no extra visible-date fetch on unrelated T.
9. **`DiaryTabTests.testHistoricalCopyInvalidatesPreviouslyPopulatedToday`** — Actual load T with 100 kcal row Q (fetch 1), select H's 8 rows (fetch 2); parent-copy 001 → C/T. Exact `logs: [C]` delivery/latest/T invalidation and logCopied delegate; H snapshot/date/macro mode/order/totals 800 unchanged, no H read/highlight, total fetches still 2. Select T while C exists: one authoritative GET for Q + C (fetch 3), both IDs once/200 kcal, invalidated cache not silently reused. Pair with the actual WindowRoot Undo story below rather than inventing a DiaryTab.undo action.
10. **`DiaryTabTests.testAlternatingDeleteMoveDeleteFailuresHaveOneRecoveryOwner`** — Real parent-delete A/commit fails → `rowFailure.delete(A)`; parent-move B fails → `rowFailure.move(B)`; parent-delete C/commit fails → `rowFailure.delete(C)`, each replacing the previous food/operation. Parent `.dismissRowFailure` clears it and **no older error resurfaces**, even after clock/date changes; no writes from dismiss. Repeat a Copy failure; `.retryRowFailure` emits the same captured move/copy intent or deletion `.deleteNow(intent)` and clears exactly once; duplicate Retry gives zero extra calls. Date changes retain failure behind the placeholder only; a stale child completion cannot replace a newer failure. Children have no failure fields/counters/Retry actions.
11. **`DiaryTabTests.testMoveTargetsAndCopyEligibilityMatchEnabledSlotsAndItemReference`** — Behavioral pure projection/table within the allowed test file: all enabled-slot subsets/current-slot/unslotted combinations yield enabled targets minus the current slot, in `MealSlot.allCases` order. Copy requires H ≠ T, `itemReference` and quantity; missing reference (ad-hoc), missing quantity, Today, expired/changing/busy cases reject. Use the predicate actually consumed by the view; if only private view logic exists, combine client-zero parent guard stories with manual menus rather than test a duplicate predicate. Do not add initializer tests.
12. **`WindowRootTests.testCopiedProductAndMealUndoKeepKindAndDeleteCreatedIDOnce`** — Fresh product and meal sub-stories via `.logCopied(log)` delegate; `.copied` toast has exactly “Copied to Today”/Undo. `.undoTapped` enters one held DELETE for created ID/T; duplicate tap gives no second call; source H unchanged. Assert `.copied` kind preserved through undoing, failure Retry and undone. Success 204/404 yields one created ID/T authoritative deletion/Removed/no action, never a source ID deletion. Copied timeout/dismiss itself does **not** delete. Failure requires explicit Retry; no auto-retry. With H visible, no H read.
13. **`WindowRootTests.testMovedAndCopiedToastsCommitReplacedUndoableDelete`** — Parent-delete A, then another row's Move/Copy completes through `.logMoved(log, toSlot:)`/`.logCopied(log)`: `showToast` commits A once; held A settlement never overwrites the replacement. Moved has no Undo/timeout does not delete the moved row; Copy Undo deletes only the created ID independently of A, in both result orders. Restore feedback must use the `pendingRestoreDeletionID` gate/full intent; it cannot commit a newer deletion.

14. **`WindowRootTests.testPopulatedCachedTodayHistoricalCopyReturnAndUndoUseFourReads`** — Full **parent-composed DiaryTab story**, actual nested actions (no fake Undo action): DiaryClient fetch T → Q at 100 kcal (read 1), select H → 8 rows (read 2), parent `.copyRow(id: 001)` → C/T at 100 kcal. Mutation/logCopied follows real child completion; while H is selected, fetch count remains 2/H unchanged. Select T → Q + C (read 3)/200 kcal, proving the previously populated cache was invalidated. Actual host `.undoTapped` DELETEs C/T exactly once; its real authoritative deleted delivery/tombstone refreshes T → Q (read 4)/100 kcal, C absent/Q retained. Fetch dates **exactly `[T,H,T,T]`**, P = 1/D = 1/U = 0, H's 8 rows remain server-side. Use TestClock/held clients so the 6 s toast never expires between navigation and Undo; exhaustively assert nested DiaryTab fanout, not a manual deletion substitute. Reads 1–3 are also covered in DiaryTabTests.testHistoricalCopyInvalidatesPreviouslyPopulatedToday; the host story adds real Undo.
15. **`DiaryTabTests.testEditorPresentationRechecksBusyAndStoppedAfterDiaryApproval`** — Approve idle 001 through the DiaryDay editor route and capture emitted `.delegate(.openLogEditor(...))` before DiaryTab presentation; begin parent move 001 (or `stopRowWork`) before delivering that already-produced delegate. The existing DiaryTab presentation case rechecks busy/stopped/expired state: no editor. Move client success still in awaitingApply also rejects. After real `applySavedLog`/settlement, a fresh editor route opens using the returned current row, never the pre-move snapshot.
16. **`WindowRootTests.testSignOutStopsHeldMoveAndCopyWithoutExpiryFeedback`** — Parent move 001/copy 003 held, plus undoable delete 007/`rowFailure`. `.signOut` → `.diaryTab(.diary(.stopRowWork))` first: `rowWorkStopped` true/`rowFailure` nil/both children expire/`isStopped` true/cancellations observed, zero DELETE for 007; clears toast/pending restore token/network Undo/timers; session client sign-out once and **no sessionExpired delegate from stopRowWork**. Already-produced request/delegate actions delivered afterward cannot restart work/fanout/toast/error; ending-window new handlers reject. The `endSession` variant stops both children too. No successful move/copy feedback while awaiting the authority snapshot.
17. **`DiaryTabTests.testEveryUnauthorizedSourceExpiresAllHeldRowWorkOnce`** — Fresh stories for DiaryEntries, DiaryLatest, DiaryDeletions and DiaryRowActions unauthorized, with actual held move/copy/delete, highlight and `rowFailure`. Shared `expireSession` clears highlight/failure, expires Diary/latest/both mutation children, cancels all and forwards one current-G expiry. Repeated same-G/old-G expiry ignored; old success/failure/started/committed/moved/copied/restored delegates after cleanup give no new error/fanout/feedback. Each child's `isStopped` prevents queued requests emitted before expiry from running afterward. The Step 3 version omits rowActions only because it is not yet implemented.
18. **`DiaryTabTests.testQueuedRowRequestsAndDelegatesCannotRestartAfterCleanup`** — Accept each parent entry (Delete/Move/Copy/Retry) and capture its emitted internal request in a test observer; hold delivery until **after** `.stopRowWork` and child `.expire` have reduced, then deliver it. Assert zero client calls/new records/`inFlight` entries. Repeat unauthorized-expiry ordering. Capture actual previously emitted started/failed/committed/moved/copied/restored delegates from successful/failing child flows; deliver after cleanup at child → DiaryDay and DiaryDay → DiaryTab boundaries. No `rowFailure`/forwarded mutation/route; DiaryTab's new handlers reject while `state.diary.rowWorkStopped` or session-expired, and WindowRoot handlers with ending = true give no toast even if a final tab delegate was already queued. Use a test-only effect-action mailbox/recorder to control ordering with exhaustive receives, not a new production API; no blanket `skipReceivedActions`. Terminal request tests also exist directly in both child suites.

**Production encoded-body/client tests — `DiaryRowActionsClientTests.swift` (not constructors/standalone response decoders):**

19. **`testProductCopyEncodesFullCapturedRequestAndRetryBytesAreIdentical`** — Inject live client transport capture at `CalCoAPIClient.createLogRaw`, using the real encoder's sortedKeys/withoutEscapingSlashes path. Intent: product qa-apple, destination T, London, breakfast, `"125.5"` g, notes containing spaces/unicode/slash, key K. First attempt 503/requestFailed; Retry with the same intent after ambient inputs change returns success. Assert POST `/api/logs`, **identical Data for both bodies**, exact `log_date`, `device_timezone`, slot, item.type/product ID, decimal string/unit/notes/body `idempotency_key`; no source/UI fields. Propagate the FoodLog from `(FoodLog, Int)` for both 201/200. Recording only intent/key is insufficient.
20. **`testMealCopyEncodesMealItemNilSlotAndNullNotesWithStableKey`** — Live copy: qa-meal-1, nil slot/notes, 100 g, captured timezone/key. Assert meal type/ID (not product), omitted `meal_slot`, explicit `notes: null`, destination/timezone/quantity/key; first/Retry bytes identical. Replay 200 returns the same ID. These are real optional-field/item-branch encoding tests, not a hand-written duplicate encoder.
21. **`testMoveEncodesOnlyMealSlotAndPreservesAuthoritativeResponse`** — Live `.move(context, intent)` sends PUT to its captured log ID, body **only** `{"meal_slot":"lunch"}`; no date/quantity/notes/key. Full authoritative FoodLog returned. Omitted fields must not be overwritten.
22. **`testRowActionsLiveClientGuardsSessionBeforeAndAfterBothTransports`** — Move/copy sub-stories: stale account/G before transport → sessionChanged/zero HTTP; switch during held transport → sessionChanged/no success; current 401 → sessionExpired, 503 → requestFailed. Correct owner/context and no client auto-retry.
23. **`testLostCopyResponseRetryReplaysSameBodyWithoutSecondCreatedLog`** — Finite in-memory/loopback transport commits the first create but loses its response. Retrying the identical captured body/key returns 200/same ID: attempts 2/server creates 1. Compose parent `.retryRowFailure` when testing reducer/client together; never use a nonexistent child Retry. Pair with actual live-client encoding, not only an idempotent fake-client closure. No external backend/packages/unlisted builder changes. Python tests independently establish HTTP replay semantics.

#### C. UI journeys and fixture decoder edits — two additions

Existing helper edits from Steps 1/2 are retained; no journey renamed/deleted. Extend payloads `FixtureStatePayload`/`FixtureState:223-299`, CodingKeys, `parseFixtureState:2804-2854` and `MockCounts:5290-5309` with optional U/configured/armed fields. The latest Step 4b explicitly excludes all three new diagnostic fields (`log_put_attempts`, `fail_log_put_once`, `log_put_fail_once_armed`) from `canonicalObject`. Keep exact domain logs/count/portions comparison; separately assert failure flags in relevant fixture tests. Use `XCTUnwrap`, never missing-as-zero. `resetFixture:2734-2765` threads `failLogPutOnce = false`; health preflight must fail clearly for a missing mandatory capability, not skip. No new failure UI methods/count stays 29.

**`testDiaryContextMenuMoveToLunchWritesOncePut`**

1. Reset/launch T → H 800/1200/2000/all 8 rows; navigation adds A +1/C +1; B after H, P = 0/D = 0/U = 0. Reveal the calendar before reading its date.
2. Long-press `diary.log.hist-log-001` (**Step 0 dependent**, nominal 1 s), assert exact Edit/Move to/Copy to Today/Delete labels; open Move to (**Step 0 dependent**) and assert enabled alternatives Lunch/Dinner/Snack/Late-night snack, Breakfast absent, order per the frozen accessible submenu. Tap Lunch once.
3. Immediately observe exactly one visible `"Just logged"` **button** with ID 001 after move scroll (before slow fixture polling consumes 2 s). Assert section membership with frozen section/frame anchors: 001 in Lunch, not Breakfast/not duplicated. Toast exactly “Moved to Lunch”/no Undo.
4. Summary still 800/1200/2000; fixture 001 has H/lunch/100 g, other 7 unchanged/count 8/P = 0/D = 0/U = 1. Exactly A = B.A +1/C = B.C +1/in-flight 0; **no `diary.mutationNotice`**. After 2 s the highlight clears; no duplicate write. Optional same-method Edit check after settlement: menu Edit opens the editor with 100 g, ordinary Back gives zero writes/fetches; root Diary toolbar absent on editor.

**`testDiaryContextMenuCopyToTodayWritesOnceAndUndoDeletes`**

1. Reset/launch T first so T has a previously fetched empty cache; assert 0/2000/2000. Navigate H at 800, count A +1/C +1; B after H. (The nonempty cached-T regression is the stronger TestStore story above.)
2. Long-press 001 (**Step 0 dependent**) → Copy to Today once. Toast exactly “Copied to Today”/Undo. Quickly observe fixture P = 1/D = 0/U = 0/count 9/new ID C with date T/breakfast/100 g; source H's original 8 rows unchanged, H summary 800/date unchanged. A = B.A/C = B.C: no historical GET. Product/meal/notes/body correctness belongs to encoded/fixture tests, not the reduced fixture-state payload.
3. Tap `toast.undo` within 6 s, with no intervening long menu/scroll sequence. Removed/no action, P = 1/D = 1/U = 0/count 8/exact original IDs, no C; A/C unchanged while H selected; no mutation Notice.
4. Next Day → T 0/2000/2000/no C, A = B.A +1/C = B.C +1/in-flight 0, P = 1/D = 1/U = 0/count 8. No vacuous “Copy absent” assertion against empty Today: actual Today/ad-hoc menu hiding is pure eligibility/manual QA; the revised plan names journeys but no longer requires opening an impossible empty-row menu.

Do not insert slow across-day/context-menu checks before the 6 s Undo. Cached **populated** Today invalidation is proved by the deterministic parent story, not by assuming launch-cache plus immediate historical Undo establishes it.

#### D. Fixture/Python

4a must land first for U/replay/meal contracts. No Python edits in 4b; no extra knob/route. Failures/Retry/byte-identical bodies are covered by unit/transport/Python layers without two additional UI methods.

#### E. Timings/count

Add both exact context-menu method keys as `null` in both families; `test_ui_test.py:187` changes 27 → 29. Additive decoder/counter checks do not increase script-test method count. Final measurement is in Step 5; do not publish an optional 31-journey alternative.

#### F. Manual QA

Busy spinner only for move/copy, row tap/swipe/menu disabled but other rows usable; unslotted/disabled-target menus; Today/ad-hoc/nil-quantity copy hiding; meal Copy/Undo; move scroll/highlight contrast; returned date preserved on navigation; Moved toast has no Undo/Copied has Undo; failure Notice routes the correct Retry after day rollover; haptics and VoiceOver; AX3/iPad landscape.

### Step 5 — final guards, docs and measurement

#### A. Existing tests

Keep the full ledger and all new approved stories. Existing 25 journeys, script/design audits and fixture tests survive unchanged except for the named adaptations above. Report measured test totals/revision; baseline 257/110/40 are not final pass claims.

#### B. New TestStore tests

None specifically for documentation/formatting. Close missing behavioral assertions in their owning authorized files, not new source-string/constructor tests.

Orchestrator scratch-copy mutation checks:

1. Remove any `displayedDay` consumer/filter → hidden-row/summary/empty-slot tests fail.
2. Replace per-record commit cancellation with one shared ID/remove the record before its tombstone → out-of-order/held-refetch stories fail.
3. Put the network `pendingUndo` guard before `.deleted` dispatch or disable every toast action → held-log-Undo/local-restore test fails.
4. Remove `showToast` replacement commit/background forwarding → counted trigger stories fail.
5. Omit meal type/key/optional-slot semantics or rebuild Retry with current today/timezone → encoded-byte and rollover tests fail.
6. Remove the busy guard for editor/delete or accept an old intent ID → single-flight/stale stories fail.
7. Move uses the editor Notice path/two reads; Copy refetches H or trusts cached T → exact fanout/cached Today/UI counter tests fail.
8. Omit fixture delete-release/conflicting-fingerprint/no-reservation behavior → Python contracts fail.

#### C. UI/source verification

Orchestrator only: clean build, complete unit/scripts/fixture suite/lint, full 29 critical journeys on four configured simulators, no new skips. Keep the root-only toolbar, loaded sentinel/parser, stable List lookup and frozen Step 0 scroll mechanics. `test_design_system.py` should pass unchanged; no new Ui primitive/domain-specific Ui/Notice tone/status color. If generic feedback mapping trips an audit, change only the rule with a specific reason as authorized by Step 5.

#### D. Fixture/Python

Run the full fixture suite (planned 50 with proposed 10 additions), script suite (baseline 110 unless legitimate added script-test methods), and no external backend. Preserve finite hold/reset isolation; no parked requests at suite end.

#### E. Timings and counts

| Step | UI methods / keys per family | `test_ui_test.py:187` | Required timing update |
|---|---:|---:|---|
| 1 | 25 | 25 | No new keys; preserve measured values until rerun. |
| 2 | 25 | 25 | Same source names; final rerun measures changed helpers. |
| 3 | 27 | 27 | Two new delete names, both families, null initially. |
| 4a | unchanged | unchanged | Python-only, may land before 3. |
| 4b | 29 | 29 | Two new context-menu names, both families, null initially. |
| 5 | 29 | 29 | Replace **every** null with measured positive finite seconds; update metadata/modified-journey durations/suiteRuntimeSeconds from the final four-simulator run. |

`load_test_timings` compares exact source sets before --only-testing. Preserve schema 1/suite; no 0 durations, stale names, one-family updates, or deletion of expected-count/shard uniqueness assertions. Run script tests/dry-run discovery before UI runs.

#### F. Manual-only acceptance

Record revision/device/OS/appearance/text size/orientation and pass/fail/not-run:

- Physical haptics: macro selection; Deleted medium impact despite info tone; Logged/Copied/Moved/Restored/undone success; undoFailed error; undoing nil; one feedback/announcement per toast ID, not repeated redraw.
- VoiceOver rotor Actions includes Delete; long-press context menu/nested Move usable; labels/hints for More/Nutrition/macro toggle; single localized Loading skeleton with ignored decorative children; Undo/dismiss/Retry focus/recovery and announcement order after hide/restore/move.
- AX3, light/dark, iPhone 13 mini and iPad mini portrait/**landscape**: compact summary targets readable, row/Notice names wrap, 44 pt controls, spinner does not obscure title, toolbar absent on pushed editor/report pages.
- Header day swipe versus row/full swipe; List section appearance and virtualization; real distant-row scroll visibility with/without Reduce Motion; 2 s highlight after visible acknowledgement; distinguishable without color.
- Toast above the floating tab bar/last row/Add Food; a sheet can cover it but the timer commits; tab/date/push do not independently commit; timeouts/dismiss/replace/background each commit once.
- Pending/committing delete disables only selected-date Nutrition; another date's report works; success/failure resolves enabling. Retry during an active date change is rejected with zero requests; off-date Retry after the load settles deletes the captured date immediately.
- Actual Today row/ad-hoc/unslotted/meal menu eligibility and enabled-slot order. Copy Retry after midnight still targets the captured destination, not the newly displayed Today.
- Background best-effort/foreground-kill/no-durable-queue limitation recorded honestly. Sign-out/session end drops undoable records without a request; a committing request may already reach the server. Simulator/unit counters cannot establish tactile feedback, real VoiceOver usability, or a suspension-completion guarantee.

The four conflicts raised earlier are resolved in docs/ios-phase5-plan.md (restore payload and token, Retry during date change, move settlement date check, DiaryTab teardown guards).


## Manual QA (orchestrator)

Record pass/fail/not run, device, iOS build, appearance and text size, on
iPhone 13 mini and iPad mini (portrait and landscape), light, dark, AX3:

- Summary: compact card; macro tap toggle with selection haptic; toolbar
  Nutrition and More (Edit goals, Manage meal slots); toolbar absent on
  pushed pages.
- Rows: tap edits; swipe shows Delete; full swipe deletes; context menu items
  and their hiding rules; busy spinner; VoiceOver lists Delete under Actions
  and reaches the context menu.
- Deferred delete: Undo restores; timeout, dismiss, replacement and background
  each commit once (fixture counters); failure Notice with Retry; Nutrition
  disabled while a delete for that day is pending.
- Move and Copy: highlight after move; Copy hidden on Today and for ad-hoc
  rows; Copy Undo deletes the copy.
- Day swipe on the header changes days; row swipes never do.
- Skeleton under a fixed header on date change.
- Toast above the tab bar does not hide the last row; haptic per toast kind.

## Risks

- `List` restyling may change how the cards look; Step 0 decides with
  screenshots, and the fallback needs user approval.
- Every journey runs through the Diary container; Step 2 needs the full suite
  before it is committed.
- Deferred delete is best effort at background and lost if the app is killed
  in the foreground; the row then stays. No durable queue (offline is out of
  scope).
- Context-menu items are matched by English labels in XCUITest.

## Progress

- Plan review round 1: 3 blockers, 10 major, 4 minor. Round 2: 10 resolved,
  6 partial, 1 open, plus 1 blocker, 6 major, 2 minor new; this revision
  addresses them (entry actions, single failure owner, settlement on
  `applyDeletedLog`, teardown, atomic undoable transition, type fixes,
  file scopes, fixture normalization). Round 3: 0 blockers, 3 major (restore metadata and toast ownership, terminal cleanup, move busy until local apply), 1 minor (unslotted fixture POST); addressed in this revision. Test-plan conflicts (4) resolved; Test plan merged.
- Base: day swipe and skeleton committed as `7f15220a` (verified: build,
  257 unit, lint, two journeys on both families). Plan committed `e111c517`.
- Step 4a: committed `0877314a` (50 fixture tests). Review (Sol): APPROVE, 2
  minor; type-only conflict case added in `f49f6ca1` (mutation-checked); the
  plan's fixture command fix is an orchestrator edit.
- Step 1: committed `030b7418` (257 unit, lint; 8 affected journeys pass on
  iPhone 13 mini and iPad mini; one helper fixed by the orchestrator to wait
  for a hittable toolbar button). Review (Sol): APPROVE, 0 findings.
- Models: openai limits were hit; per the user, work continues on
  `opencode-go/deepseek-v4.1-flash#max` (fallback
  `opencode-go/iceman-contributor-free`), with openai Sol used for the
  remaining steps and all reviews once it resets.
- Step 0: done on DeepSeek (worktree spike, not committed). List workable;
  orchestrator checked logs and screenshots; Step 2 frozen from it. Open
  items carried to Step 2: banner/card alignment, refresh cancellation
  (unit tests unchanged), notices inside the List header.
- Step 2: first full run failed 12 executions across 7 methods: a
  `revealDiaryTopControl` gate on the List's own hittability (fixed in the
  helper) and, on iPhone, native toolbar search left over the Diary after Add
  Food (also seen on the old ScrollView). Per the user, Diary Add Food now uses
  the inline `UISearchBar` on every width (Search tab keeps `.searchable`);
  inline resignation is deferred out of `updateUIView` (AttributeGraph cycle).
  Full suite 25/25 per family on four simulators. Review (Sol): APPROVE, 1
  minor (dead `searchPresentationToolbarBehavior`, removed). Orchestrator
  follow-ups after that run: summary and skeleton use
  `secondarySystemGroupedBackground` (the plain colour matched the List
  background and hid the card) and header rows have zero horizontal insets
  (summary as wide as meal cards); verify `all` green and the goal-writeback and
  report journeys pass on both families on the final tree; the next full run is
  Step 3's. Known, pre-existing: empty large-title space above the date row
  (Diary root uses `.navigationTitle("")`); left for Step 5 manual QA.
- Step 3: committed `25fed43b` (Sol). Approved deviations: `DiaryDeletions`
  records are a plain `[Record]` (`IdentifiedArray` would need a new package
  product link in the project), and the header day swipe needs a positive
  `headerBottom` with no +8 spill. The first runs of the two new journeys
  failed: XCTest reports the List as not hittable while a toast is up, so
  `waitForSummary` waited 20 s and the 6 s toast expired first. The helpers now
  check the summary by viewport geometry and read it from one snapshot (Delete
  to Undo is now about 4 s). Review round 1 (Sol): REQUEST CHANGES, 1 major
  (stories 10, 12 and 23 did not exercise the held or overlapping handoffs) and
  1 minor (a clock not connected to the store). Fixed by extending the named
  tests; 4 production mutations each failed their story. Round 2: APPROVE, 0
  findings. Verified on the committed tree: 280 unit tests, 0 warnings, lint;
  both new journeys passed twice in a row on both families; full suite 27/27
  per family on four simulators (14m55s, `p5/ui-step3-full`).
- Step 4b: implemented on DeepSeek (`opencode-go/deepseek-v4.1-flash#max`)
  while Sol was rate-limited. Deviations: `.moveRow(id:toSlot:)` (SwiftLint
  identifier length). `.highlightLog` no longer drops highlights for busy rows,
  so a Move highlight survives awaitingApply, but it still rejects
  deletion-owned IDs. Review round 1 (Sol): REQUEST CHANGES, 4 major (guard and
  settlement stories missing their negative cases, fabricated cleanup
  delegates, UI section checks that could pass vacuously, a lost-response fake
  that ignored requests) and 1 minor (a queued highlight could come back after
  Delete then Undo, fixed in production). Fixed on Sol; 15 production mutations
  each failed their story. Round 2: APPROVE, 0 findings. The first full run
  failed once on iPad (`testDiaryAddFoodBackAndBarcodeLogDismissSearch`), and
  one focused rerun also failed. Both times XCTest waited minutes for the app
  to go idle ("App animations complete notification not received"). It did not
  reproduce in 10 further iPad runs or the next full run. Samples taken outside
  a stall show the main thread idle in `mach_msg`, not looping. Cause unknown;
  carried to manual QA. Verified on the committed tree: 308 unit tests, 0
  warnings, lint, 50 fixture tests, 110 script tests; full suite 29/29 per
  family on four simulators (15m16s, `p5/ui-step4b-full2`).
- Step 5 (Sol): timings refreshed from `p5/ui-step4b-full2`; Phase 5 Done in
  the overhaul plan, QA runbook and design doc updated; Diary root uses an
  inline title with zero List top content margin, which removes the empty
  large-title space. Simulator QA ledger: `/tmp/calco-orch/reports/p5-5.md`.
  Final cold run (`--clean`) on this tree: 29/29 per family on four
  simulators (`p5/ui-p5-final`); 308 unit, 110 script and 50 fixture tests,
  0 warnings, lint clean. Phase 5 is complete.
