# iOS Phase 6: Remaining screens, detailed plan

Parent plan: [ios-overhaul-plan.md](ios-overhaul-plan.md), Phase 6. Base
revision: `54732c41` on `feature/ios-overhaul` (308 unit tests, 110 script
tests, 50 fixture tests, 29 UI journeys per family, 0 app-source warnings,
SwiftFormat 0/168, SwiftLint strict 0). UI devices are now `ios:mini`
(iPhone 13 mini) and `ipados:air` (iPad Air 11-inch M4).

**No backend or API contract changes.** Every delete uses an existing client
(`Library.Client.delete`, `MealsClient.deleteMeal`).

**UI test policy (overrides the parent plan):** per `frontend-ios/AGENTS.md`,
only focused journeys selected with `--only-testing` are run, on one simulator
by default. Phase 6 never runs the full UI suite.

## What already exists (do not rebuild)

| Parent-plan item | Today | Phase 6 work |
| --- | --- | --- |
| Settings drill-downs | One `Form` in `Page/Diary/DiarySettings.swift` with Goals, Meal slots and Account sections, a Save per section. API keys is already a pushed page (`SettingsTab.Path.accountSettings`). | Steps 1a/1b. |
| Library Meals uses system Back | Done in Phase 2 (`testLibraryMealsSegmentHasNoBackAndKeepsState`). | None. |
| Library lists `.searchable` + swipe | Foods has `.searchable`, no swipe. Meals has neither. | Step 2. |
| Pinned primary actions | `MealForm`: toolbar Save, guarded Back, pinned error bar (reference pattern, `Component/Meal/MealForm.swift:1004-1079`). `FoodEditor` Save and AdHoc Review are bottom-of-form buttons. | Step 3. |
| Draft → review → confirm | Assistant draft → "Review and edit" (`assistant.draft.accept`) → pushed `FoodEditor`/AdHoc review → Save / alert confirm. Nothing writes from the preview. | Step 3: titles, pinned composer, shared states. |

## Decisions

### Settings

| Question | Decision |
| --- | --- |
| Root | `SettingsTab.Content` root is a `List(.insetGrouped)`, id `settings.root`, title `tab.settings` ("Settings"), inline. Sections: (1) **Diary**: row "Daily Goals" (`settings.goals.title`, `target` icon, id `settings.row.goals`) and row "Meal Slots" (`settings.slots.title`, `list.bullet`, id `settings.row.slots`), both `NavigationLink(value:)`-style rows that push. (2) **Account**: row "API Keys" (`apiKeys.title`, `key`, id `settings.apiKeys.entry`, pushes the existing page), then the read-only `LabeledContent` "Connected to" (`settings.server.connected`) when a server URL exists; footer `apiKeys.description`. (3) **Sign out**: destructive button `auth.signOut`. |
| Root data | The root loads nothing. Rows show no values. |
| Sign out | Tapping `auth.signOut` shows a `confirmationDialog` attached to that button (so the iPad popover anchors to it), `titleVisibility: .visible`, (title new key `settings.signOut.confirmTitle` "Sign out?", message new key `settings.signOut.confirmMessage` "You'll need to sign in again to use CalCo on this device.", destructive button `auth.signOut` with id `settings.signOut.confirm`, cancel `diary.common.cancel`). Only the confirm calls `onSignOut`. View-local state is fine. |
| Reducer split | `DiarySettings` (struct reducer) is replaced by two reducers in `Page/Settings/GoalSettings.swift` and `Page/Settings/MealSlotSettings.swift`. Shared types move to a caseless `public enum DiarySettings` namespace in `Page/Settings/DiarySettings.swift` (moved from `Page/Diary/`): `RequestContext`, `SettingsPhase`, `Lifecycle`, `Failure`, `Client` (+ `live(service:isCurrent:)`, dependency key `diarySettingsClient`), `mapFailure`. The client keeps all four closures and the mandatory `isCurrent` guard; `NativeWindowRuntime` wiring only changes type names if needed. Goals-only types (`GoalSaveState`, `DayReview`, `GoalField`, `GoalTexts`, `GoalReconciliation`, precision helpers) move into `GoalSettings`; slots-only types (`PreferencesSaveState`, `PreferencesReconciliation`) into `MealSlotSettings`. |
| Editor behaviour | Each editor keeps **exactly** today's logic for its half: tokens, context checks (`context == state.requestContext`), lifecycle, validation, exact decimals, unsupported fields, day review (Goals), ambiguous-save reconciliation, empty-slot rejection, authoritative apply. Coupling is removed: each has its own `lifecycle`, `isSaving`, `canEditForm`; `.task` loads only its own phase when idle; `.load` loads only its own data; `expire` expires only itself. Each editor `State` has its own `id: UUID` (the `settingsID` in `RequestContext`), `accountID`, `sessionGeneration`. Goals also has `today`, `timeZone`, `locale`. |
| Editor UI | Goals: a `Form` (id `settings.goals`) with the goal fields, formula text, validation/unsupported/error notices, status + historical-note footer, review-day / reconcile buttons as today. Slots: a `Form` (id `settings.slots`) with toggles, validation/error notices, reconcile button, description footer. **One Save each, in the toolbar** (`.confirmationAction`), ids unchanged (`settings.goals.save`, `settings.slots.save`), showing `ProgressView` + `diary.editor.saving` while saving, disabled unless `canSaveGoals`/`canSavePreferences`. During `goalDayReview == .required` or reconciliation, the toolbar Save is replaced by nothing and the in-form review/reconcile button stays (ids unchanged). Keyboard Done stays on Goals (localization key `diary.editor.keyboardDone`, accessibility id `settings.keyboard.done`). Titles: `settings.goals.title`, `settings.slots.title`. Loading/failure rows keep ids `settings.goals.loading|error|retry`, `settings.slots.loading|error|retry`. |
| Leaving a dirty editor | Same as `MealForm`: when `isLeaveGuarded` (= `hasUnsaved… || isSaving || isAwaitingSavedDelivery`) hide the system Back and show a `.topBarLeading` Back (ids `settings.goals.back`, `settings.slots.back`, label `library.common.back`, `chevron.left`), disabled while `isSaving || isAwaitingSavedDelivery`; if dirty it asks with an alert (title `diary.editor.discard.title`, message **new generic key `editor.discard.message`** "Your changes haven't been saved. Discard them?", destructive `diary.editor.discard.action`, cancel `diary.common.cancel`); confirming sends `closeTapped`, which emits `delegate(.close(settingsID:))`. **The reducer guards `closeTapped`**: ignored while saving or awaiting saved delivery (re-checked when the alert confirms). Clean: the system Back is shown. Never reuse `diary.editor.discard.message` (it says "this log") outside the log editor. |
| Saved-delivery latch | On an authoritative saved result the editor sets `save = .savedPendingDelivery` (replaces the old `.saved`) **before** returning the `goalSaved`/`preferencesSaved` delegate. `isAwaitingSavedDelivery` is true in that state; edits, save, close and `SettingsTab.open` replacement are all blocked by it, so the editor cannot be removed or replaced before `SettingsTab` consumes the delegate. `SettingsTab` consumes it exactly once (forward writeback, remove **only the matching element** by `settingsID` + generation (other editors stay, in order), set notice); nothing is sent to the child after it is removed. |
| Successful save | On an authoritative saved result (direct success **or** reconciliation that confirms the attempt), the editor emits the existing `goalSaved`/`preferencesSaved` delegate. `SettingsTab` forwards the writeback delegate **and** removes that editor from the path (match by element id **and** `settingsID` + generation; ignore mismatches), then sets `state.savedNotice = .goals` / `.mealSlots`. The root shows `Notice(message: settings.saved, tone: .success)` with message id `settings.saved` at the top while `savedNotice != nil`; it is cleared when any editor is pushed. Failures, validation, day review and needs-reconciliation keep the editor open. The `.saved` state and `settings.goals.saved`/`settings.slots.saved` notices are removed. |
| Today change | `SettingsTab` keeps `today`; `todayChanged` updates it and forwards to every `.goals` element in the path. New Goals editors are created with the current `today`. |
| Session expiry | Each editor's `sessionExpired(settingsID:generation:)` is forwarded by `SettingsTab` as today (`delegate(.sessionExpired)`). |
| Diary shortcut (routing rule) | `SettingsTab.open(_ destination:, in state:)`: (1) remove the account page and every **clean, idle** goals/slots editor from the path; keep editors that are dirty, saving or awaiting saved delivery, in their order; (2) the path holds at most one Goals and one Slots editor. If an editor for `destination` remains and is already on top, done; if it remains under the other (protected) editor, remove it and re-append the **same state** on top (new stack element id, same `settingsID` and draft), so neither draft is lost; otherwise push a fresh editor for `destination` on top. The requested destination is therefore always what is shown, and no draft is destroyed (e.g. dirty Goals → Diary → Manage meal slots gives path [Goals(dirty), Slots]; Back from Slots returns to the Goals draft). |
| Diary shortcut (plumbing) | New `public enum SettingsDestination: Equatable, Sendable { case goals, mealSlots }` (in `App/SettingsTab.swift`). `DiaryDay.Content` takes `onOpenSettings: (SettingsDestination) -> Void`; Edit goals passes `.goals`, Manage meal slots passes `.mealSlots`. `DiaryTab.Action.openSettingsTapped(SettingsDestination)`, `Delegate.openSettings(SettingsDestination)`. `WindowRoot` keeps its cleanup (clear API-key clipboards, stop departing barcode, select `.account`) and then calls the `SettingsTab` static helper `open(_:in:)`, which applies the routing rule above. |
| Tab switching | Unchanged: leaving Settings clears the clipboard and keeps the path, so an editor and its draft survive. |
| Identifiers removed | `settings.sheet` (replaced by `settings.root`, `settings.goals`, `settings.slots`), `settings.goals.saved`, `settings.slots.saved`. Grep UI tests for all three. |

### Library

| Question | Decision |
| --- | --- |
| Foods swipe | Trailing `.swipeActions(allowsFullSwipe: false)` with a destructive **Delete** (`trash`, label `library.detail.delete` text, id `library.row.<id>.delete`). It sends `Library.Action.deleteRequested(id:)`. No context menu. |
| Foods delete flow | Reducer-owned, mirroring `CustomFoodShow`: `listDelete: ListDelete?` with phases `confirming(id)`, `deleting(id, requestID, context)`. Alert uses `library.detail.delete.confirmTitle|confirmMessage|confirmAction` with ids `library.list.delete.confirm.action` / `library.list.delete.confirm.cancel`. Confirm calls `libraryClient.delete(context, id)` once. Result checks request id + full context. Success or 404: remove the row locally, clear state, emit `.deleted(id:generation:)`. 401: emit session expiry. Uncertain: keep the row, set `refreshError` to `library.delete.uncertain` (new key, "We couldn't confirm the delete. Pull to refresh to check.") and send `.refresh` (authoritative list); never retry the DELETE. Other failures: set `deleteError` to the message. Errors from deletes live in a separate `deleteError: String?` (Notice with dismiss, id `library.list.delete.error`) that a refresh does **not** clear; it clears on dismiss or the next `deleteRequested`. Uncertain therefore sets `deleteError` (not `refreshError`) before sending `.refresh`. **Concurrency:** on confirm, invalidate any in-flight load (clear `loadRequestID` so its completion is ignored) and while a delete is confirming/deleting/delivering, the reducer ignores `load`, `refresh`, `openDetail`, `openCustomFoodEditor`, `openCreation` and `deleteRequested` (not just the view). **Delivery latch:** on success/404 the state becomes `delivering(id)` and returns `.delegate(.deleted)`; the row is removed and the state cleared when Library processes its own `.delegate(.deleted)` action (same pattern as `MealList.pendingDeliveryRequestID`). |
| Meals search | `MealList.State.searchText`; `.searchable(placement: .navigationBarDrawer(displayMode: .always), prompt: meals.list.search.placeholder)` (new key "Search meals"). Filter by name, localized case-insensitive, trimmed; empty query shows all. Loaded-but-no-match shows `ContentState(kind: .empty(...), placement: .row)` with title `meals.list.search.empty` (new key "No matching meals"), id `meals.list.search.empty`; clearing the search field restores the list. Applies in every host (Library, Diary/Search sheets). |
| Meals swipe | Trailing: destructive **Delete** (id `meals.list.row.<id>.delete`, label `meals.detail.delete`) and **Edit** (id `meals.list.row.<id>.edit`, label new key `meals.list.edit` "Edit", `pencil`). Edit sends the existing `openEditor(id:name:...)` delegate (pushes `MealForm` in `.edit`). Quick-add plus button unchanged. No context menu. |
| Meals delete flow | Reducer-owned in `MealList`: `pendingDelete` with `confirming(mealID)` / `deleting(mealID, requestID)` / `delivering(mealID, requestID)`. Same concurrency rules as Foods: confirm invalidates in-flight loads; while any phase is active the reducer ignores `onAppear`/`refresh` loads, `openMeal`, `createMeal`, edit, `quickAdd` and `deleteRequested`; `quickAdd` in flight also blocks `deleteRequested`. Delete errors go to a separate `deleteError` (Notice, id `meals.list.delete.error`, dismissable) that refresh does not clear. Alert reuses `meals.detail.delete.confirmTitle|confirmMessage|confirmAction` with ids `meals.list.delete.confirm.action` / `.cancel`. Confirm calls `mealsClient.deleteMeal(mealID, context.requestContext(requestID:))`; result checks account/generation/owner/requestID. Success or 404: state → `delivering`, emit **new** `MealList.Delegate.deleted(mealID:generation:presentationID:)`; when MealList processes its own `.delegate(.deleted)` it removes the meal from the loaded list and clears `pendingDelete`. 401: session expiry delegate. Failure/cancel: `deleteError` with the message, no retry. `isWriteInFlight` includes deleting **and** delivering, so the sheet host stays locked through the handoff. `MealFlow` handles the new list `.deleted` by forwarding `delegate(.deleted)` and `.list(.refresh)` **without popping**. |
| Fixture | Add `custom_food_delete_attempts` and `meal_delete_attempts`: incremented under the fixture lock for every **authenticated** DELETE to `/api/foods/custom/<id>` / `/api/meals/<id>` (including 404), reset by `/__qa/reset`, exposed in `/__qa/state`, with fixture tests (success and 404 both increment; unauthenticated does not). Add both as optional fields to the Swift `MockCounts` decoder. Journeys assert deltas, not absolute totals. |
| Touch targets | Meal quick-add plus and every changed icon-only control get an accessibility label and a ≥ 44 × 44 pt hit region. |

### Editors and assistant

| Question | Decision |
| --- | --- |
| Custom-food edit | Becomes a push. `Library` gets `editor: FoodEditor.State?` (+ `.editor` action, `.ifLet`). The detail's `.edit(id, generation)` delegate creates the editor state locally (mode `.edit(id:)`, fresh presentation UUID, current log context) instead of emitting `openEditor`. The editor's `navigationDestination(isPresented:)` is attached **inside** the detail destination so Back returns to the detail. On the editor's saved delegate (generation/presentation match) Library clears `editor` and sends `.foodSaved(id:)` (clears detail and refreshes: same end state as today). The nested Boolean destination is accepted on the condition that the focused UI journeys pass on **both** devices for: clean Back to detail, dirty Back → discard, save → Foods root, and a tab round trip with the editor open. If any of these misbehave the fallback is a typed Foods `StackState` path in `LibraryTab` (orchestrator decides). Session expiry forwards. Manual **create** stays a sheet (`openCustomFoodEditor` → `openEditor(.create)` → `LibraryTab` sheet). |
| FoodEditor Save | Move `library.editor.save` to a toolbar `.confirmationAction` button (progress + `diary.editor.saving` while saving), disabled by `!canSubmit`. Delete the bottom button; keep the error / saved-id feedback in the form. |
| FoodEditor leaving | Leave guard = `hasUnsavedChanges || isSaving || savedFoodID != nil` (a saved editor waits for its parent to remove it). Pushed (Library edit, assistant review): MealForm pattern, custom Back id `library.editor.back`, discard alert (title `diary.editor.discard.title`, message `editor.discard.message`, action `diary.editor.discard.action`), confirm sends a new `discardTapped` action → `delegate(.discarded)`; Library clears `editor`; `CustomFoodCreate` sets `isReviewPresented = false`. Sheet root (manual create): `FoodEditor.Content(isSheetRoot: true)` shows a Cancel (`.cancellationAction`, id `library.editor.cancel`, `diary.common.cancel`) with the same discard guard; confirm emits `discarded`, `CustomFoodCreate` turns it into `delegate(.finished)`. `CustomFoodCreate.isSheetDismissalLocked` also covers the editor's `hasUnsavedChanges \|\| isSaving`. **Reducer guards:** `discardTapped` is ignored while `isSaving` or `savedFoodID != nil`. **Assistant re-entry:** when the assistant-review editor is discarded (or the review is popped while the editor is clean), `CustomFoodCreate` clears `editor`, `acceptedDraft` and `isReviewPresented` together (only when no write is in flight), so the same draft can be reviewed again with "Review and edit". The same applies to an assistant-review AdHoc, which also gets a guarded Back (id `library.adHoc.back`, generic discard alert) so a dirty AdHoc draft is never dropped by Back without confirmation. |
| FoodEditor dirty tracking | Fix gaps: serving add/remove/update call `markDirty`; scalar field actions are ignored when `!isFormEditable`. The icon-only serving remove button gets a localized label (new key `library.editor.serving.remove` "Remove serving") and a 44 pt hit region. |
| AdHoc Review | The `library.adHoc.review` button moves into `.safeAreaInset(edge: .bottom, spacing: 0) { PinnedActionBar { … PinnedActionLabel(title: library.adHoc.review) } }`, disabled `!canReview`. Errors/logged feedback stay in the form. Review alert and all its guards unchanged. |
| Assistant review labels | The editor opened from an assistant draft is titled new key `library.editor.review.title` "Review Custom Food" (via a `FoodEditor.State` flag set by `CustomFoodCreate` for assistant review). AdHoc opened from an assistant draft keeps "Ad-Hoc Food". Draft button text stays "Review and edit". |
| Assistant composer | Move the composer (+ its `Divider`) into `.safeAreaInset(edge: .bottom)` of the transcript scroll view so it stays above the keyboard; keep ids `assistant.composer`/`assistant.send`, focus and unread-response behaviour. |
| Assistant states | Replace the hand-built disabled status (`assistant.status.disabled`), availability failure (`assistant.status.failed` + `assistant.status.retry`), request failure (`assistant.error` + `assistant.retry`) and sending row (`assistant.sending` + `assistant.cancel`) with `ContentState`/`Notice` (+ `UiAction`), keeping every id on the same kind of element and the same actions. |

## Resolved test-plan questions

1. Multi-protected routing: see the routing rule (re-append the same state; no editor is ever destroyed by the shortcut).
2. Saved delivery removes only the matching element; other editors keep their order.
3. Meals uncertain/failed delete sets `deleteError` and does **not** auto-refresh (Foods does). Neither ever re-sends DELETE.
4. Where a Decision row has an earlier and a later clause, the later (concurrency/latch) clause wins: success stays `delivering` until the own delegate; all delete errors use `deleteError`.
5. Payload-less delegates (`FoodEditor.discarded`, list `deleted`) only settle a matching `delivering` record; don't invent payload guards.
6. A Meals delete error with an empty message uses a new key `meals.list.delete.failed` ("Couldn't delete this meal. Try again.").
7. `ui_test_timings.json` gets `null` entries for new methods only; historical device metadata is not relabelled.

## Ground rules (every subagent)

Read `/private/tmp/calco-orch/BRIEF.md` (hard rules, verify command, report
format), `frontend-ios/AGENTS.md`, `docs/ios-design.md` and this file.
Decisions above win over anything else. Stay in your step's file list.

## Steps

Steps run sequentially (they share `Localizable.xcstrings` and the UI test
file). Each step: implementer → test-quality + adversarial review → fixes →
orchestrator diff review, focused UI journeys, commit. **Steps 1a and 1b are
one acceptance and commit boundary**: no UI journeys run between them.

### Step 1a: Settings drill-downs (app + unit tests)

Files: `Page/Diary/DiarySettings.swift` (moved to `Page/Settings/DiarySettings.swift`),
new `Page/Settings/GoalSettings.swift`, `Page/Settings/MealSlotSettings.swift`,
`App/SettingsTab.swift`, `App/DiaryTab.swift`, `App/WindowRoot.swift`,
`Page/Diary/DiaryDay.swift` (callback only), `App/NativeWindowRuntime.swift`
(type names only), `Resources/Localizable.xcstrings`, `Tests/DiarySettingsTests.swift`
(split into `Tests/GoalSettingsTests.swift` + `Tests/MealSlotSettingsTests.swift`),
`Tests/SettingsTabTests.swift`, `Tests/WindowRootTests.swift`, `Tests/DiaryTabTests.swift`,
and the Xcode project only if a synchronized group needs it (it should not).

Everything in Decisions → Settings. Every existing `DiarySettingsTests` test
keeps its assertion in the reducer that now owns it (the sibling-loading test
becomes one independent-load test per editor).

### Step 1b: Settings UI tests

Files: `UITests/CalCoCriticalJourneysUITests.swift`, `UITests/CalCoSmokeUITests.swift`,
`scripts/ui_test_timings.json`, `scripts/test_ui_test.py` (count).

- Navigation helpers: Edit goals → Goals editor; Manage meal slots → Slots
  editor; anything that read goals **and** slots on one page now visits both
  (open Goals via Diary More → Edit goals, read, Back; open Slots via Diary
  More → Manage meal slots, read, Back). Replace `settings.sheet` waits with
  `settings.goals` / `settings.slots` / `settings.root`.
- After Save: wait for `settings.root` and `settings.saved` instead of
  `settings.goals.saved`/`settings.slots.saved`.
- `testAPIKeySecretSceneAndDiscardGuards`: reach API keys from the root row
  (`settings.apiKeys.entry`) by opening the Settings tab root, not by
  scrolling the goal editor; the dirty-draft part opens Edit goals, types,
  switches to Diary and back to the Settings tab and expects the Goals editor
  with the draft (no alert).
- Smoke `requireFreshLogin`: go to the Settings tab, tap `auth.signOut`, then
  `settings.signOut.confirm`.
- New journey `testSettingsRootDrillDownsAndSignOutConfirmation`: Settings tab
  root shows the rows and server; Goals and Slots push and Back without
  changes; Sign out → Cancel stays signed in; Sign out → confirm shows login.
  Add its timing entries and bump the count.

### Step 2: Library lists

Files: `Page/Library.swift`, `Page/Meal/MealList.swift`, `Page/Meal/MealFlow.swift`,
`Resources/Localizable.xcstrings`, `Tests/LibraryTests.swift`, `Tests/MealsTests.swift`,
`Tests/LibraryTabTests.swift`, `UITests/NativeCompletionQAMockServer.py`,
`UITests/NativeCompletionQAMockServerTests.py`, `UITests/CalCoCriticalJourneysUITests.swift`,
`scripts/ui_test_timings.json`, `scripts/test_ui_test.py`.

Everything in Decisions → Library. New journey
`testLibrarySwipeDeleteAndMealSearch`: Foods swipe Delete → Cancel writes
nothing → swipe Delete → confirm deletes once (attempt counter +1); Meals
search filters to the fixture meal and to "no matches"; Meals swipe Edit
pushes the editor (Back without changes); Meals swipe Delete → confirm deletes
once, the list stays at root.

### Step 3: Editors and assistant

Files: `Component/FoodEditor.swift`, `Page/Library.swift`, `App/LibraryTab.swift`,
`Page/CustomFood/CustomFoodCreate.swift`, `Page/CustomFood/CustomFoodShow.swift`
(only if needed for the edit route), `Page/FoodLog/FoodLogCreateAdHoc.swift`,
`Component/FoodAssistant.swift`, `Resources/Localizable.xcstrings`, related unit
tests (`LibraryTests`, `LibraryTabTests`, `CustomFoodCreateTests`, **new
`Tests/FoodEditorTests.swift` (mandatory)**), `UITests/CalCoCriticalJourneysUITests.swift`.

Everything in Decisions → Editors and assistant. UI test edits: drop
"reveal `library.editor.save` by scrolling" loops where Save is now in the
toolbar; `testLibraryCustomFoodEditDeleteMetadataOnly` edit path now goes
detail → pushed editor → Save → Foods root (same end state), and before the
saving edit it also covers: Edit → clean system Back returns to the detail;
Edit → type → custom Back → Discard returns to the detail with no write;
Edit → switch to Diary and back to Library → editor still shown.
`testLibraryManualAndAssistantCreationRequireExplicitConfirm`: after the first
"Review and edit", type a change, Back → Discard, tap "Review and edit" again
and get the editor (no food POST until Save).

### Step 4: Guards, docs

Files: `scripts/test_design_system.py` (+ its rules), `docs/ios-design.md`,
`frontend-ios/README.md` (if it describes Settings), `docs/ios-overhaul-plan.md`
(Phase 6 Done), this file (Progress).

- Design-system audit: each of `library.editor.save`, `settings.goals.save`,
  `settings.slots.save` occurs exactly once in app sources and that occurrence
  is inside a `ToolbarItem(placement: .confirmationAction)` block (check on
  raw source with string literals intact; the existing masked representation
  can't see identifiers). Include positive and negative fixture snippets,
  one where the Save lives in a helper property called from the `Form`.

## Verification per step

- Implementer and reviewer: `verify.sh … all` → `OVERALL rc=0`, 0 app-source
  warnings, unit count reported.
- Orchestrator: reads the full diff, then runs focused journeys:
  - 1: `testNativeDiarySettingsGoalWritebackUpdatesTodayWithoutFetch`,
    `testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections`,
    `testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce`,
    `testNativeDiaryLatestBreakfastRead401ThenRealRelogin`,
    `testAPIKeySecretSceneAndDiscardGuards`,
    `testSettingsRootDrillDownsAndSignOutConfirmation` on `ios:mini`; the new
    journey also on `ipados:air`.
  - 2: `testLibrarySwipeDeleteAndMealSearch`,
    `testMealsRecipeCreateIngredientEditDeleteMetadataOnly`,
    `testLibraryMealsSegmentHasNoBackAndKeepsState`,
    `testLibraryCustomFoodEditDeleteMetadataOnly` on `ios:mini`; the new one
    also on `ipados:air`.
  - 3: `testLibraryCustomFoodEditDeleteMetadataOnly`,
    `testLibraryManualAndAssistantCreationRequireExplicitConfirm`,
    `testNativeDiaryLibraryMetadataSaveDoesNotRefreshOrMutateDiary`,
    `testSearchBarcodeFoundOpensPortionAndUnknownOffersAdHocActions` on
    `ios:mini`; the first two also on `ipados:air`.
- Manual simulator look at the changed screens (light/dark, AX3) at the end,
  including VoiceOver labels of toolbar Save/Back and the pinned Review, the
  sign-out dialog on iPad, and Meals search inside the Diary Meals sheet on
  iPad (keyboard dismissal, no-results, Close while searching).

## Progress

- [x] Step 1a + 1b (one commit). Settings root of drill-downs; `GoalSettings` /
  `MealSlotSettings` split from `DiarySettings`; saved-delivery latch;
  guarded Back/close; Diary shortcut routes via `SettingsTab.open`; guarded
  multi-level pop; owner-keyed editor effect cancellation; sign-out
  confirmation. Editor effects are owned by the editor's `settingsID`, not
  its stack element, so re-appending a protected editor keeps its request.
  Verified: 324 unit tests, 0 app-source warnings, SwiftFormat 0/171,
  SwiftLint 0, 110 script + 50 fixture tests; focused UI journeys on
  iPhone 13 mini 7/7 (goal writeback, preferences writeback, meals fanout,
  library metadata, 401 relogin, API keys, new root/sign-out journey) and the
  new journey on iPad Air 1/1. On iOS 26 the anchored sign-out dialog shows
  no Cancel button on iPhone; it is dismissed by tapping outside.
- [x] Step 2. Foods swipe Delete and Meals search + swipe Edit/Delete, all
  reducer-owned with a `delivering` latch; confirm invalidates in-flight
  loads; delete errors persist through refresh; quick-add and delete exclude
  each other; fixture delete-attempt counters. Implemented on the fallback
  model, reviewed on `sol` (5 findings fixed). Verified: 339 unit tests,
  0 warnings, SwiftFormat 0/171, SwiftLint 0, 110 script + 53 fixture tests;
  UI on iPhone 13 mini 4/4 (new swipe/search journey, meal recipe CRUD,
  Meals segment, custom-food CRUD) and the new journey on iPad Air 1/1.
  iOS 26 note: the drawer search shows Close on iPhone; on iPad the search
  bar keeps focus after the keyboard hides until the next touch.
- [x] Step 3. Custom-food edit pushes from the detail (create stays a sheet);
  FoodEditor toolbar Save, guarded Back/Cancel and discard; dirty tracking
  for servings; assistant review titled "Review Custom Food"; discarding an
  assistant review lets the same draft be reviewed again; assistant AdHoc
  review has a guarded Back (review finding); AdHoc Review pinned above the
  keyboard; assistant composer pinned, states on `ContentState`/`Notice`.
  Orchestrator fixes found in UI runs: the AdHoc form got a keyboard Done
  (decimal pads had no way to dismiss, so the keyboard covered the form on
  iPhone mini), and its screen identifier moved onto the `Form` because it
  overrode the pinned Review button's identifier. Verified: 354 unit tests,
  0 warnings, SwiftFormat 0/172, SwiftLint 0, 110 script + 53 fixture tests;
  UI on iPhone 13 mini 4/4 (custom-food edit/delete, manual + assistant
  create, library metadata, barcode ad-hoc) and iPad Air 3/3.
- [x] Step 4. Five design-system guards (editor Save ids only in a
  confirmation toolbar button, never in a Form or its helpers; Settings root
  has no Save; three scanner self-tests). Docs: `ios-design.md`, README
  (focused UI selection), parent plan Phase 6 Done. Orchestrator mutation
  check: a Save button put back in the FoodEditor form fails the guard.
