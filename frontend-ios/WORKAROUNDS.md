# Workaround cleanup

These are follow-ups, not changes made by the comment cleanup.

Unless noted, simulator and unit-test results below are from a working tree
based on `02139207`, not an unmodified commit. Local commit `04da1267` contains
the three checked build/test fixes; that exact revision passed 47 script tests,
35 fixture tests, and the audited E2E build, not a fresh UI suite run.

## App

- [x] [`DiaryDay`](Page/Diary/DiaryDay.swift): Replace the unstructured task that shields the diary read from SwiftUI’s `.refreshable` cancellation. Keep the refresh indicator tied to completion and still cancel stale reads on date or session changes. Fixture hold now releases internally with exact-one parked GET / commit / fetch-marker proof; the independent `testNativeDiaryInitialRenderExactSummaryAndControls` passes on iPhone 13 mini and iPad mini. Both hidden AX markers are gone; one real coordinate-based pull remains deliberately (no reliable semantic refresh action). See the build/test item.
- [x] [`LibraryHub`](App/LibraryHub.swift), [`AppRoot`](App/AppRoot.swift), and [`WindowRoot`](App/WindowRoot.swift): Give the hub and Meals unambiguous navigation ownership. Remove the stale path write-back guard and review the legacy pushed route; opening Meals on iPad must not bounce back to the hub. Legacy pushed Meals reducer cases retained for guards/tests; no production callers known. iPad mini and iPhone 13 mini no-bounce UI passed.
- [x] [`MealFlow`](Page/Meal/MealFlow.swift) and [`MealList`](Page/Meal/MealList.swift): Consolidate Back and dismissal guards so nested SwiftUI modifiers cannot override each other. Keep one Back control, preserve dirty-draft confirmation, and keep pending writes alive through parent delivery.
- [x] [`FoodLogCreateAdHoc`](Page/FoodLog/FoodLogCreateAdHoc.swift): Own the confirmation lifecycle without depending on the order of SwiftUI’s alert-binding reset and confirm action. Keep confirmation single-use and make Cancel revoke it.
- [x] [`DiarySettings`](Page/Diary/DiarySettings.swift): Make Save read the committed field values without relying on the order of focus loss and a newly scheduled main-actor task.
- [x] [`Diary`](View/Diary.swift): Make `AdaptiveLabeledRow` own horizontal fit measurement instead of relying on each caller to pin its labels to their intrinsic widths. Keep the vertical fallback at narrow widths and large text sizes.
- [x] [`SettingsApiKeys`](Page/Settings/SettingsApiKeys.swift): Remove the need to synchronize `keys` with `listPhase` manually after revoke. A revoked key should disappear immediately.
- [x] [`FoodShow`](Page/Food/FoodShow.swift) and [`MealFlow`](Page/Meal/MealFlow.swift): Review the unchecked journal reference and the manual Sendable case paths. Prefer an actor-safe dependency and generated paths when the toolchain supports them without changing settlement or routing.
- [ ] [`WindowRoot`](App/WindowRoot.swift): Check whether the reducer still needs its separate switch to avoid type-checker limits. Simplify only if it compiles without changing action order. (Untouched/unverified; outside the current Meals keyboard follow-up.)
- [x] [`LogSubmissionService`](Store/LogSubmissionService.swift), [`LogSubmission`](Data/LogSubmission.swift), [`FoodDetail`](Data/FoodDetail.swift), and [`MealService`](Data/MealService.swift): Retire source-compatibility parameters, initializers, and default methods once the remaining callers and test doubles migrate. Keep persisted journal decoding compatible. (Compatibility cleanup complete: source-compat params/defaults removed; DiaryLatest migrated; persisted journal decoding stays compatible.)
- [x] [`CalCoMealsServiceAdapter`](Store/CalCoMealsServiceAdapter.swift): Use a structured missing-component error instead of inferring it from the text of a 404. Keep recipe repair and deletion available. Old-server narrowly scoped structured-error fallback intentionally retained.

## Build and tests

### Current scope and remaining acceptance

The final Xcode 27.2 combined run below supersedes the earlier migration,
runner, text-entry and nutrient-candidate blockers. Its passes apply to the
identified snapshot, not to future edits. The broad checklist entries below
retain their history; their remaining work is split here:

- [x] Migrate and audit the Xcode 27.2 dependency graph; build fresh products.
- [x] Verify ordinary iOS text replacement, Diary PNG export, and Library
  nutrient leaf selectors in the combined candidate on both minis.
- [x] Fix and verify the full Meals create/edit/delete keyboard journey,
  including Done after name and numeric entry, ingredient selection, Save,
  persisted readback, and exact write counts on both minis. The focused
  no-write clear/retype test is not acceptance of this journey.
- [ ] Replace the remaining switch/dialog and Meals nutrient fallbacks only
  after replacement-only acceptance, including compact popovers, duplicate
  accessibility elements, and floating tab bars. Implemented in the
  semantic-selector follow-up below: replacement-only portrait runs pass on
  both minis, with three selected journeys also passing on iPad landscape.
  This broad item stays open for the remaining landscape-readiness failures.
- [ ] Verify macOS screenshot/text helper replacements. Deferred: macOS UI
  runner attempts and permission changes require separate approval.

The macro bypass and guarded credential paste path are conditional retained
exceptions, not mandatory deletions: no supported replacement has been
demonstrated. Preserve the exact graph audit and paired build flags, and the
credential privacy guarantees. No credentialed tests are part of this follow-up.

### Historical checklist

- [ ] [`dev_simulator.py`](scripts/dev_simulator.py): Replace the per-build macro validation bypass with a supported approval workflow if one is available. Until then, keep the reviewed package graph and resolved-file enforcement paired. No supported unattended approval workflow remains, so the bypass stays. The audited exact-v3 pin check now fails closed on schema drift, duplicate/malformed pins, or a changed identity/version/revision/kind/location, and is still paired with resolved-file-only resolution; it does not approve macros.
- [x] [`AppRootTests`](Tests/AppRootTests.swift) and [`LibraryTests`](Tests/LibraryTests.swift): Remove hardcoded Meals stack IDs and synthetic intermediate delete state if the real transitions can be asserted without weakening TestStore exhaustivity. Verified on the HEAD `02139207` working tree: 253 independent unit tests pass on each macOS and iOS Simulator destination, and the reviewer confirms exhaustivity is intact (Meals detail ID comes from the peeked stack element ID; delete/dismissal is driven through real transitions in a separate store instead of a synthetic intermediate state).
- [x] [`DiaryDay`](Page/Diary/DiaryDay.swift) and [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift): Replace the 1×1 accessibility markers and coordinate-based pull-refresh proof where reliable semantic controls exist. Preserve proof that a real read starts, stays pending, and settles. Implemented under that explicit condition: both hidden AX markers are gone. Targeted frozen working-tree checks based on HEAD (not a full green suite), each passing on iPhone 13 mini and iPad mini: initial genuine pull (`finalmarker`), Meals +1 (`backreadiness`), metadata +0 with single Save (`single-save`), and preferences (`finalmarker`). One real native pull gesture is deliberately retained: no reliable semantic refresh action exists, so it is not replaced with a toolbar control. Earlier hold-expiry / one-extra-GET failure notes are superseded.
- [ ] [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift): Selector replacements are implemented and pass four targeted journeys on both minis in portrait. The final follow-up below supersedes the earlier full-row-switch, Meals nutrient-ID and Library container/title blockers. Native child switches and unique action/text leaves replace those fallbacks without weakening persisted-write or layout assertions. The broad item remains open because the full landscape matrix still fails on field/Diary-control readiness; it is not missing selector implementation.
- [ ] [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift): Simplify screenshot readiness and text entry when XCUITest offers reliable APIs. Remove synchronous polling fallbacks, stale window-query workarounds, and delete-by-character-count only when their replacements work across supported platforms. The `diary-today-initial` PNG was exported on iPhone 13 mini and iPad mini. Select All plus one software Delete passed Library CRUD in isolated runs on both devices. An isolated iPad Meals probe also passed exact numeric and alphabetic clear/retype after scrolling the focused field above the keyboard. The integrated conditional scroll needs its own run; the probe did not cover Save or full Meals CRUD, which still has a separate keyboard Done failure. macOS UI is deferred and synchronous polling is retained.
- [x] [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift) and [`NativeCompletionQAMockServer`](UITests/NativeCompletionQAMockServer.py): Make batch fixture IDs independent of the changing collection length and make meal preview and persisted nutrition agree. Keep tests asserting the authoritative saved rows. Verified on the HEAD `02139207` working tree: 33 fixture tests pass, and batch/retry/meal authoritative-row journeys pass on both iPhone 13 mini and iPad mini. Fixture meal preview and persisted readback agree, and assertions still use the authoritative saved rows.
- [ ] [`CalCoSmokeUITests`](UITests/CalCoSmokeUITests.swift): Replace the pasteboard, gesture retry, and paste-prompt sequence if a private native credential-entry path becomes available. Keep credentials out of typing logs, screenshots, attachments, and pasteboard readback. No private native credential-entry path is available; credential entry is unchanged.

### Pending simulator verification

The audited E2E build from `04da1267` with UITest blob
`c44f0b921539cd14eb9be4502da9495de95ae944` succeeded. The iPad mini run
(`ipad-focused.xcresult` under `calco-direct.xog6Ln` in the OpenCode temp
directory) never reached `testFocusedMealsEditMenuClearBothKeyboardTypes`:
XCTest could not connect to `com.apple.instruments.deviceservice.lockdown`
and reported “The test runner hung before establishing connection.” This
is a runner failure, not a result for the text-clearing assertions. No
iPhone retry or nutrient-cell run followed.

The follow-up text change routes ordinary iOS replacements through the same
edit-menu clear helper rather than Command-A. The focused test also checks
replacement values that differ from the originals. This is newer than the
iPad attempt above and still needs device acceptance; secure fields do not
use this helper.

The first leaf-ID prototype dropped some layout assertions. A revised
isolated candidate (`calco-nutrient-strict/nutrient-selectors.patch` in the
OpenCode temp directory) scopes the IDs to Library custom-food detail and
requires 12 unique visible text leaves, exact labels and values, the existing
column order, spacing and overlap checks, and distinct row bands. It leaves
the other `NutritionTable` callers on their existing accessibility behavior.
The audited arm64 E2E build passed (UITest blob
`715870ee9e3b1182ff84e2dcaf6287c478f9da2d`); the matching test products and
fixture-only `runner/run.xctestrun` are saved alongside the patch. The
candidate is not integrated: `testLibraryCustomFoodEditDeleteMetadataOnly`
must still pass on both simulators before the fallback can be replaced.

### Handoff follow-up

On Xcode 26.6 (`17F113`), the working tree based on `04da1267` passed
58 script tests and 35 synthetic-fixture tests. The exact-v3 pin audit
accepted the checked-in lockfile (`f05bc32ab9423f5a0369c0cfca883c3bb2e29e6d`);
script tests verified fail-closed behavior and that the bypass and
resolved-file-only flags are paired. `xcodebuild -help` and Apple's
[CI package guidance](https://developer.apple.com/documentation/xcode/building-swift-packages-or-apps-that-use-them-in-continuous-integration-workflows)
did not identify a supported unattended macro-approval replacement. The
README's direct-build example now uses a clean Apple toolchain environment.

Artifacts are relative to `${TMPDIR%/}/opencode/calco-handoff.mMTuy2`
unless otherwise noted.

| Destination and check | Source | Result and evidence |
| --- | --- | --- |
| iOS Simulator arm64 E2E build-for-testing, fresh Derived Data | Text snapshot, UITest blob `66f1e4985242cb5614666bb0f257c9a84aa2e959` | **Built**, `ios-build.log` |
| iPhone 13 mini, iOS 26.5, `testLibraryCustomFoodEditDeleteMetadataOnly` | Isolated nutrient snapshot, UITest blob `715870ee9e3b1182ff84e2dcaf6287c478f9da2d` | Fixture health passed; **blocked before assertions**, `iphone-nutrient.xcresult` and `iphone-nutrient.log` |
| iPhone 13 mini, iOS 26.5, `CalCoTests` only | Fresh build of the text snapshot above | **Blocked before assertions**, `iphone-units.xcresult` and `iphone-units.log` |
| macOS arm64 Debug, `CalCoTests` only, fresh Derived Data | Current working tree, including existing experiments | **253 passed**, `macos-units.xcresult` and `macos-units.log` |
| macOS arm64 Test, `CalCoTests` only, saved result | Text snapshot above | **253 passed**, sibling `calco-text-replacement.BHIXhX/macos-unit.xcresult` |

The working-tree macOS run included `MealForm.swift` blob
`c104fce0c2b2228ca94d556d41a70505ae94022e` and `NutritionTable.swift` blob
`1bd448b3600261b72b00013ee4edfa64ae48746f`; the text snapshot used the
committed versions of both files.

Both iPhone attempts reproduced the earlier iPad connection error
(`com.apple.instruments.deviceservice.lockdown`; “The test runner hung
before establishing connection”). Read-only host logs from the iPhone and
iPad attempts (`dtservicehub-amfi.log` and `ipad-dtservicehub-amfi.log`)
confirm that macOS 27.2.1 (`26B131`) rejects Xcode 26.6's `DTServiceHub`:
“disallowed without correct `com.apple.private.amfi.version-restriction`
entitlement version.” This matches a
[reported Xcode/macOS compatibility failure](https://github.com/callstack/agent-device/issues/3449).
[Apple's support matrix](https://developer.apple.com/xcode/system-requirements/)
lists Xcode 26.6 for macOS 26.x only. No compatible alternate Xcode was
found locally. Resume with Xcode 27.2 on this host or the pinned Xcode 26.6
on a supported macOS 26.x host, with the two required simulators. Rebuild
the identified snapshots with the selected toolchain. No additional iPad retry
was made. The latest text UI tests and
`diary-today-initial` export did not run on either mini; the isolated
nutrient test did not run on iPad or reach assertions on iPhone. The
nutrient patch was not merged. Switch and dialog fallbacks, macOS screenshot
polling, and the unverified `MealForm.swift` experiment were left unchanged.
A macOS unit pass is not verification of the iOS keyboard experiment.

Apple's public XCUIAutomation API does not document a credential-entry
replacement with the required logging and capture guarantees. The guarded
paste path was left unchanged; no credentialed or macOS UI tests ran.
All four checklist items remain open.

### Xcode 27.2 recheck

Xcode 27.2 (`27B52`) passed first-launch checks on macOS 27.2.1, and both
required iOS 26.5 simulators booted normally. Xcode 27.2 successfully ran
`WindowTypedNavigationTests/testSelectTabResetsDestinationStackAndPresentation`
on the iPhone 13 mini using the saved Xcode 26.6 text-snapshot products
(`calco-xcode27-runner.MjDQIZ/iphone-runner-probe.xcresult`, under the OpenCode
temp directory). This verifies runner startup, not UI acceptance.

A fresh build with Xcode 27.2 stopped at the resolved-file gate before
compiling. Its Swift 6.4 manifests select `swift-issue-reporting` instead
of `xctest-dynamic-overlay`. An isolated resolution-only probe replaced
that pin with `swift-issue-reporting` 2.1.2 at
`b23bb4493c439d3e05152bc167014235ba3d47fc`; all other pin tuples were
unchanged (`calco-xcode27-text.AA9Okl/resolve-probe.log`, under the OpenCode
temp directory). The project lockfile and macro audit are unchanged. A
fresh Xcode 27.2 build needs a reviewed dependency migration; the existing
26.6 products can be tested without relaxing the audit.
An isolated build with the newly resolved file and macro validation enabled
reached Xcode's “must be enabled” errors for the five existing package macros
(`validation-on-probe.log` alongside `resolve-probe.log`). No trust settings
were changed, and no bypass was run against the new graph.

Xcode 27.2 executed the saved Xcode 26.6 UI products against the synthetic
fixture on both iOS 26.5 minis. Results below are under
`calco-xcode27-runner.MjDQIZ`:

| Snapshot | Check | iPhone 13 mini | iPad mini (A17 Pro) |
| --- | --- | --- | --- |
| Text `66f1e4985242cb5614666bb0f257c9a84aa2e959` | `CalCoTests` only | 253 passed; `iphone-units.xcresult` | 253 passed; `ipad-units.xcresult` |
| Text `66f1e4985242cb5614666bb0f257c9a84aa2e959` | `testNativeDiaryInitialRenderExactSummaryAndControls` | Passed; `iphone-diary/diary-today-initial.png` | Passed; `ipad-diary/diary-today-initial.png` |
| Text `66f1e4985242cb5614666bb0f257c9a84aa2e959` | `testLibraryCustomFoodEditDeleteMetadataOnly` | Passed | Passed |
| Text `66f1e4985242cb5614666bb0f257c9a84aa2e959` | `testFocusedMealsEditMenuClearBothKeyboardTypes` | Failed: full-container swipes did not reveal the focused numeric field above the keyboard | Failed: long press could not hit the focused numeric field |
| Strict nutrient `715870ee9e3b1182ff84e2dcaf6287c478f9da2d` | `testLibraryCustomFoodEditDeleteMetadataOnly` | Passed | Passed |

See `iphone-text.xcresult`, `ipad-text.xcresult`, `iphone-nutrient.xcresult`,
and `ipad-nutrient.xcresult` and their adjacent logs. Both exported images
were verified as PNGs. The text failures happened before the Meals edit-menu
selection; the passing Library flow does not establish Meals coverage.
The nutrient candidate passed in isolation only. Port only its nutrient
changes and rerun the combined build once a fresh build is available.
The separate Meals Done failure, switch/dialog fallbacks, and macOS
screenshot polling were not changed by these runs.

### Xcode 27.2 migration and combined candidate

`Package.resolved` and `AUDITED_PINS` now select the Swift 6.4 graph
described above. The regression suite rejects the old issue-reporting
pin rather than treating either graph as interchangeable. A fresh audited
arm64 iOS E2E build passed (`calco-x27-combined.Vfu6oD/ios-build.log`),
and a fresh macOS Debug build and unit-only run passed all 253 tests
(`calco-x27-macos.7NRqmq/macos-units.xcresult`). The validation-on probe
and Xcode 27.2 help still expose no supported unattended approval
replacement. Device Hub’s secure keyboard mode is not a public
XCUITest password-entry API; the guarded credential path is unchanged.

The previously isolated nutrient changes now live in the working tree,
scoped to Library custom-food detail. The combined test candidate moves
the Meals form by dragging inside the visible area above the keyboard,
not by swiping the form’s full frame. The first focused run passed on
iPad and reached both numeric replacements on iPhone before failing
to reach the name field (`calco-x27-combined.Vfu6oD/focused/`).

**Final combined run:** The iPhone 13 mini and iPad mini each passed all
253 native unit tests and four targeted UI tests, with no failures or
skips. Both ran iOS 26.5 with the Xcode 27.2 E2E build and the synthetic
loopback fixture. UITest blob: `d95ff10e577333b924c68255ec57880ec107b247`.
The numeric field serves as the scroll anchor when SwiftUI has unloaded
the name field; the focused test passed twice on each device.

- `testFocusedMealsEditMenuClearBothKeyboardTypes` verified clear,
  different replacement values, and no persisted writes.
- `testLibraryCustomFoodEditDeleteMetadataOnly` verified integrated
  nutrient leaf IDs, exact values and layout, and Library CRUD.
- `testNativeDiaryInitialRenderExactSummaryAndControls` verified genuine
  pull-to-refresh and exported `diary-today-initial` on both devices.
- `testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections`
  verified the existing switch path without removing its fallback.

Result bundles, logs and PNGs are under
`${TMPDIR%/}/opencode/calco-x27-combined.Vfu6oD/final/`. The audited
rebuild log is `focused-v3-build.log` in the parent directory.
The working tree also passed 59 script tests, 35 fixture tests, SwiftFormat
and SwiftLint. This completes the iOS text/screenshot and Library nutrient
portions. The broader checklist items stay open for macOS UI, the separate
full Meals keyboard Done issue, and any verified replacements for the
remaining switch/dialog fallbacks. No macOS UI or credentialed tests ran.

### Full Meals keyboard follow-up

The saved combined products reproduced the full Meals CRUD failure on iPad:
the decimal pad appeared as a floating numeric popover, while the app's
keyboard Done accessory was outside its actionable surface. Moving Done to
the navigation bar did not make it actionable through that popover.

The current candidate retains the iPhone decimal pad and uses the standard
numbers-and-punctuation keyboard on iPad for recipe total and component
amounts. One focus-conditional keyboard Done clears the owning SwiftUI focus
binding; the earlier global UIKit first-responder experiment is removed.
The ordinary edit-menu clear helper is retained. Its scroll readiness now
uses the actual accessory-toolbar bounds as well as the keyboard bounds:
on iPad the accessory overlapped a field that XCTest still called hittable,
so a fixed 56-point inset could not prove the field was exposed.

The full CRUD test additionally requires keyboard/focus dismissal after name,
total and component entry and after editing the name, with exact retained
values. The fixture state now exposes saved meals; create/edit assertions
check the saved name, total quantity, component identity and quantity, and
delete must restore the original meal ID set. Exact POST/PUT/DELETE counts
and unchanged Diary logs remain required. The fixture contract test covers
this saved-state readback through create, update and delete.

**Final acceptance:** The numbers-and-punctuation candidate passed on iPhone
13 mini and iPad mini (A17 Pro), each running iOS 26.5 with Xcode 27.2 and the
synthetic loopback fixture at `127.0.0.1:3932`. Both devices passed 253 native
unit tests and all three selected UI tests, with zero failures or skips:

- `testMealsRecipeCreateIngredientEditDeleteMetadataOnly`
- `testFocusedMealsEditMenuClearBothKeyboardTypes`
- `testLibraryCustomFoodEditDeleteMetadataOnly`

Full Meals CRUD then passed a second independent run on each device using the
same products. The macOS Debug build and unit-only run passed 253 tests.
The final source also passed 59 script tests, 35 fixture contract tests,
SwiftFormat and SwiftLint. No full critical-journey suite, macOS UI,
credentialed tests, or additional orientation matrix ran.

Tested working-tree source blobs (not an unmodified commit):

| File | Blob |
| --- | --- |
| `Component/Meal/MealForm.swift` | `19bdc5ae2d1a06c2e0799eaa6f68b204ee1859a1` |
| `UITests/CalCoCriticalJourneysUITests.swift` | `78df7d9b999a57f1709c0b10424846e5709c7578` |
| `UITests/NativeCompletionQAMockServer.py` | `34e6ed7f945d6ab0d7187ddbd92f8f9210032005` |
| `UITests/NativeCompletionQAMockServerTests.py` | `c31e49dda162301a5265c00e8ea96da8c931ec93` |

Artifacts are under `${TMPDIR%/}/opencode/calco-meals.uTHTCh`:
`final/{iphone,ipad}.xcresult`, `repeat/{iphone,ipad}.xcresult`,
`macos-units.xcresult`, adjacent logs, `ios-verified-build.log`,
`macos-verified-build.log`, `quality-*.log`, and `ios-source-blobs.txt`.
The audited builds retained the exact-pin gate and paired package flags.
This closes the scoped Meals keyboard follow-up only; semantic-selector
cleanup, `WindowRoot`, macOS UI, macro approval and credential entry remain
outside this change.

### Semantic-selector follow-up

Working-tree source based on `97839b53`, not an unmodified commit:

- Settings switches are resolved through the uniquely identified row to its
  unique native Switch leaf, even when that child has no identifier. The old
  trailing-edge coordinate fallback is removed. The app's original Toggle
  rendering and accessible labels are unchanged.
- Meals log preview now uses `meals.log.nutrients.<code>.<column>` text-leaf IDs.
  It shares Library's exact name/amount/unit, column-order, spacing, overlap
  and distinct-row-band checks; authoritative saved-row assertions remain.
- Library confirm and Cancel use unique button IDs directly, with no container
  type, label, geometry, or Escape fallback. Ancestor aliases are excluded;
  distinct matching leaves fail rather than being coalesced by their frames.
  The confirmation title and cancel/no-write/exact-delete assertions remain.
- Diary's existing confirm ID is no longer restricted to a Sheet container,
  allowing the same semantic action query in native popovers.

The native-switch child is important: the identified SwiftUI wrapper can span
the entire row and does not reliably toggle when tapped. Attempts to resize
the app row or hide its duplicated label were discarded after combined tests
exposed this; no production settings-layout workaround remains.

**Final portrait acceptance:** The source below passed all 253 native unit
tests and four selected UI journeys on each iPhone 13 mini and iPad mini
(A17 Pro), with zero failures or skips. Both used iOS 26.5, Xcode 27.2
(`27B52`) and the synthetic loopback fixture at `127.0.0.1:3932`:

- `testLibraryCustomFoodEditDeleteMetadataOnly`
- `testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections`
- `testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce`
- `testNativeDiaryEditorDeleteHistoricalRowAppliesOnce`

The macOS Debug build and unit-only run also passed all 253 tests.

The same snapshot's iPad landscape run passed Library CRUD/confirm/Cancel,
Diary historical deletion and Meals preview/logging, including a semantic
settings-switch change. The floating top tab bar is visible in the exported
iPad attachments. Its preferences journey failed later on `diary.manageSlots`
hittability. All four iPhone landscape journeys failed on existing
field/Diary-control readiness before completing selector acceptance.
These are real failures, not skips; the landscape matrix is not accepted.

Landscape launch also reproduced fixture password-focus failures before
assertions. For layout-only runs, the opt-in UI-runner environment combination
`CALCO_VISUAL_ORIENTATION=landscape` and `CALCO_VISUAL_ROTATE_AFTER_LOGIN=1`
signs into the synthetic fixture in portrait, then rotates and checks the app
frame. It does not verify landscape sign-in, modify private credential entry,
or change the default orientation path.

| File | Blob |
| --- | --- |
| `Page/Meal/MealShow.swift` | `d90bc1c0cd2ce3e5eb5cd165289a9eb973c93d4b` |
| `UITests/CalCoCriticalJourneysUITests.swift` | `8c5dad13db1677f91f358cdde976c177e228fc96` |

Artifacts are under `${TMPDIR%/}/opencode/calco-selectors.MxHNnS`:
`accepted-portrait/{iphone,ipad}.xcresult` (257 passed each),
`native-portrait/` (earlier
all-green snapshot), `rotated-landscape/` (current landscape failures and iPad
passes), `landscape-ipad-attachments/`, `macos-units-rotated-selectors.xcresult`
(253 passed), `ios-rotated-selectors-build.log`,
`macos-rotated-selectors-build.log`, corresponding source-blob records,
and `quality-*.log` (59 script tests, 35 fixture tests, SwiftFormat, SwiftLint).
The audited build keeps the exact-pin gate and paired package flags.
No full critical-journey suite, macOS UI, or credentialed tests ran.
