# iOS Home Screen widget: Today's calories and macros (detailed plan)

> **Superseded visuals.** The segmented calorie bar, goal tick and medium-only family described below were replaced by the ring design (medium "M1", small "S3"); see `docs/ios-design.md` → Widgets. Data flow, storage and refresh rules here still apply.

Base revision: `0dc124b0` on `main`. Design reference: "Option 3,
segmented calorie bar" from the widget design review. That mockup is
superseded where this document says otherwise (see *Visual spec*).

**No backend or API contract changes.** The widget reads a snapshot the app
writes; the app fetches with the API calls it already uses
(`listLogs(on:)`, `getGoal(on:)`).

**UI test policy:** per `frontend-ios/AGENTS.md`, never run the full native UI
suite. This feature adds no UI journeys; run focused journeys only if you
touch a flow they cover (listed under *Verification*).

## Goal

A `systemMedium` Home Screen widget that shows today's calories against the
calorie goal as one bar, split into protein, carbs and fat contributions, plus
grams left for each macro. It is glanceable, works in light and dark mode and
in the iOS 26 tinted and clear rendering modes, and never shows another
account's data.

Out of scope for v1 (see *Future work*): small widget, Lock Screen
(`accessoryRectangular`) widget, interactive buttons, widget-side network
fetches, Live Activities, watchOS.

## What already exists (reuse, do not rebuild)

| Need | Existing code |
| --- | --- |
| Today's logs + goal | `CalCoDiaryServiceAdapter.fetchDiary(for:)` (`Store/CalCoDiaryServiceAdapter.swift`) returns `DiaryDaySnapshot` (`logs`, `goal: DiaryGoalTargets`). |
| Per-log macros | `DiaryLog.calories/proteinG/carbsG/fatG` (`Data/DiaryModels.swift:109`). Day totals are plain sums, as in `DiaryDay.swift:677-691`. |
| "Today" | `AppRoot.today()` (`App/AppRoot.swift`), `Calendar.current`, `LocalDiaryDate` (`Data/DiaryDate.swift`). |
| Day rollover / foreground | `AppRoot.Action.foreground` and `.calendarDayChanged` (`NSCalendarDayChanged`) in `App/AppRoot.swift`. |
| Mutation hub | Every successful write reaches `DiaryTab.Action.applyAuthoritativeMutation(DiaryMutationDelivery)` (`App/DiaryTab.swift:60`). Search and Library forward theirs through `WindowRoot` (`App/WindowRoot.swift`). Goal saves arrive as `DiaryTab.Action.applySavedGoal(targets:effectiveDate:)`. |
| Session generation guard | `isCurrentGeneration` closure in `App/NativeWindowRuntime.swift`, used to wrap every live client. |
| Macro colors | `macroColor(_:)` in `View/Diary.swift:3`: protein `.pink`, carbs `.green`, fat `.orange`. |
| Localization | The single catalog `Resources/Localizable.xcstrings`. `scripts/test_localization.py` requires every literal key used by production Swift (including widget sources) to exist there. |

## Key constraint: the widget cannot fetch

Auth is a session cookie held in `HTTPCookieStorage.shared` of the app process
(`Api/APIClient.swift:275`), so the extension has no credentials. **The app
pushes; the widget only reads.** The app writes a small JSON snapshot to an
App Group and asks WidgetKit to reload. Edits made on another device (such as
the web app) show up the next time the iOS app is opened. This is an accepted
v1 limitation.

## Decisions

| Question | Decision |
| --- | --- |
| Families | `.systemMedium` only (`supportedFamilies([.systemMedium])`). |
| Widget kind | `"dev.calco.widget.daySummary"`, constant `CalCoWidgetKind.daySummary` in shared code. |
| Display name / description | `widget.daySummary.name` "Today", `widget.daySummary.description` "Calories and macros for today." |
| Shared storage | App Group `UserDefaults(suiteName:)`, one key `widget.daySummary.v1` holding JSON-encoded `WidgetDaySummary`. Group ID comes from build setting `CALCO_APP_GROUP` exposed as Info.plist key `CALCOAppGroup` in **both** app and widget Info.plists. |
| App Group IDs | Debug/Release: `group.dev.calco.CalCo`. Test: `group.dev.calco.CalCo.Test` (Test already uses the distinct bundle ID `dev.calco.CalCo.Test`; keep test data isolated). |
| Widget bundle IDs | `dev.calco.CalCo.Widget` (Debug/Release), `dev.calco.CalCo.Test.Widget` (Test). They must be prefixed by the host app's ID. |
| Snapshot payload | Totals and targets only, never food names. See *Shared model*. |
| Account isolation | The snapshot is **deleted** (and timelines reloaded) whenever the app leaves the signed-in state: sign out, session expiry, account switch. Writes are generation-guarded so a late response from an old session can't write. |
| Refresh triggers (app) | (1) entering signed-in state (login or restore), (2) `.foreground`, (3) `.calendarDayChanged`, (4) any `applyAuthoritativeMutation` whose dates include today (editor mutations included), (5) `applySavedGoal` whose `effectiveDate <= today`, (6) scene moving to `.background` **only** if a refresh is pending/in flight (no extra fetch otherwise). |
| Refresh mechanics | One process-wide `WidgetSummaryRefresher` actor. A new request cancels the in-flight one (latest wins). It fetches today with the existing adapter, builds the summary, writes it only if it changed, then calls `WidgetCenter.shared.reloadTimelines(ofKind:)`. Failures leave the previous snapshot untouched, except that unauthorized clears it. |
| Timeline (widget) | Two entries: `now` with the stored summary, and the next local midnight with a "new day" entry (zero eaten, same targets). Policy `.after(nextMidnight)`. A summary whose `date != today` at render time is always shown as the new-day state. |
| Calorie bar scale | Full bar width = `max(calorieTarget, eatenKcal)`. If there's no target (0), scale = `eatenKcal` and there's no goal tick. Empty day with no target: empty track. |
| Segment widths | The filled length equals `eatenKcal / scale`. It is split between protein, carbs and fat in proportion to their Atwater energy (`4·P`, `4·C`, `9·F`). If all three macros are 0 but kcal > 0, draw one neutral `.secondary` segment. Segments are drawn in order: protein, carbs, fat. Minimum visible width is 2 pt for a non-zero segment. |
| Goal tick | Drawn only when target > 0 **and** eaten > target. It sits at `target / eatenKcal` of the width, as a 2 pt `.primary` rule that is 4 pt taller than the bar. Under goal, the end of the track is the goal and no tick is needed. |
| Over goal | Header right text becomes "180 over" in `.red`. The segments keep their macro colors (the word "over" carries the meaning, not color alone). |
| Macro stats | Each of the three columns shows the name in macro color; value "48 g left", or "12 g over" (red) when eaten > target, or "48 g" eaten when target is 0; caption "368 kcal" (Atwater energy). |
| Legend | **Changed from the mockup.** No separate legend row with color dots, because dots alone convey meaning by color, which `docs/ios-design.md` forbids. The kcal caption sits under each labeled macro column instead, and columns follow the same order as the bar segments. |
| Number format | `Int(value.rounded())` formatted with `.number` in the user's locale (grouping, e.g. "1,560"). Negative/non-finite values clamp to 0 (`NutritionMath.safeAmount` semantics). |
| No snapshot | Placeholder state: "Open CalCo to see today" (`widget.daySummary.signedOut`), with no numbers. |
| Placeholder (gallery) | `placeholder(in:)` and the gallery snapshot use fixed sample data (1,560 / 2,200, P 92/140, C 150/250, F 48/70) rendered with `.redacted(reason: .placeholder)` only in `placeholder`. |
| Tap | v1: `widgetURL(URL(string: "calco://diary/today"))`, handled by the app to select the Diary tab and today's date. This is Step 6 and can ship after Steps 1-5 if needed. |
| Rendering modes | Use the system widget background: `containerBackground(.background, for: .widget)`. In `.accented`/vibrant modes, mark the header number and the bar `widgetAccentable()`. Labels carry meaning everywhere. |
| Accessibility | The whole widget is one element: `accessibilityElement(children: .ignore)` with label built from `widget.daySummary.a11y.*` keys, e.g. "Today. 1,560 of 2,200 calories, 640 left. Protein 92 of 140 grams, 48 left. Carbs ... Fat ...". |
| Dynamic Type | Widgets scale text; cap with `.dynamicTypeSize(...DynamicTypeSize.xxLarge)` on the root so the three columns never truncate numbers; labels may truncate with `.minimumScaleFactor(0.8)` first. |

## Visual spec (systemMedium, ~338 × 158 pt on iPhone)

```
┌──────────────────────────────────────────────┐
│ 1,560 / 2,200 kcal                  640 left │  header
│ [pink████][green██████][amber███]░░░░░░░░░░░ │  12 pt bar, 6 pt radius
│                                              │
│ Protein        Carbs          Fat            │  .caption2 semibold, macro color
│ 48 g left      100 g left     22 g left      │  .headline number + .caption2 "g left"
│ 368 kcal       600 kcal       432 kcal       │  .caption2 .secondary
└──────────────────────────────────────────────┘
```

- Padding: system widget content margins (don't add your own outer padding).
- Header: eaten number `.title2.bold()` with `.monospacedDigit()`, then
  "/ 2,200 kcal" `.subheadline` `.secondary`. Trailing "640 left" or
  "180 over" `.subheadline` `.secondary` (red when over). With no target:
  "1,560 kcal" and no trailing text.
- Bar: 10 pt below the header, full width, track
  `Color.secondary.opacity(0.2)`, segments separated by a 1.5 pt gap
  (draw as an `HStack(spacing: 1.5)` inside a clipped `Capsule`, or with
  `Canvas`). The goal tick is not clipped.
- Stats: `Grid` with three equal columns, pinned to the bottom
  (`Spacer(minLength: 8)` above).
- Colors: reuse the shared `MacroPalette` (Step 2) so app and widget can't drift.
- Dark mode: system background; no custom colors other than the macro palette and red.

States to render in previews (each is a test case in Step 5):
1. Typical under goal (sample data above).
2. Over goal (2,380 / 2,200; carbs 262/250 → "12 g over").
3. Empty new day (0 / 2,200, all "N g left", kcal captions "0 kcal").
4. No goals set (targets all 0): "1,560 kcal", no tick, stats show grams eaten.
5. Kcal logged but no macros (one neutral segment).
6. No snapshot (signed out).
7. Stale snapshot from yesterday → renders as state 3 with stored targets.

## Shared model

New synchronized folder **`Shared/`**, a member of both the app target and the
widget target. It must be pure Foundation/SwiftUI/WidgetKit: **no TCA, no app
types**.

```swift
// Shared/WidgetDaySummary.swift
public struct WidgetDaySummary: Codable, Equatable, Sendable {
    public static let schemaVersion = 1
    public let version: Int            // == schemaVersion; decode failure or mismatch => treat as absent
    public let date: String            // "YYYY-MM-DD", local diary date (LocalDiaryDate.formatted)
    public let generatedAt: Date
    public let eaten: Macros
    public let target: Macros          // 0 means "no target"
    public struct Macros: Codable, Equatable, Sendable {
        public let kcal: Double, proteinG: Double, carbsG: Double, fatG: Double
    }
}

// Shared/WidgetSummaryStore.swift
public struct WidgetSummaryStore: Sendable {
    public static let key = "widget.daySummary.v1"
    public init?(appGroup: String?)            // nil if group missing/unavailable
    public func load() -> WidgetDaySummary?
    public func save(_ summary: WidgetDaySummary) -> Bool   // returns true if value changed
    public func clear() -> Bool                             // returns true if something was removed
    public static func appGroupFromInfoPlist(_ bundle: Bundle = .main) -> String?  // reads "CALCOAppGroup"
}

// Shared/WidgetDayLayout.swift: pure layout math, the thing to unit test
public struct WidgetDayLayout: Equatable, Sendable {
    public enum Status: Equatable, Sendable { case noTarget, under(leftKcal: Double), over(byKcal: Double) }
    public struct Segment: Equatable, Sendable { public let macro: WidgetMacro?; public let fraction: Double } // nil macro = neutral
    public struct Stat: Equatable, Sendable {
        public enum Value: Equatable, Sendable { case left(Double), over(Double), eaten(Double) }
        public let macro: WidgetMacro; public let value: Value; public let kcal: Double
    }
    public let status: Status
    public let segments: [Segment]        // fractions of full bar width, sum <= 1
    public let goalTickFraction: Double?  // only when over goal
    public let stats: [Stat]              // protein, carbs, fat
    public static func make(summary: WidgetDaySummary?, today: String) -> WidgetDayLayout?  // nil => signed-out state
}

// Shared/MacroPalette.swift
public enum WidgetMacro: String, CaseIterable, Sendable { case protein, carbs, fat }
public enum MacroPalette { public static func color(_ macro: WidgetMacro) -> Color }  // .pink/.green/.orange

// Shared/CalCoWidgetKind.swift
public enum CalCoWidgetKind { public static let daySummary = "dev.calco.widget.daySummary" }
```

Rules for `make`: if `summary == nil` or `summary.version != schemaVersion`,
return nil. If `summary.date != today`, use zero eaten with the same targets.
Clamp every input with `max(0, x)` and treat non-finite values as 0. Apply the
scale, segment, tick and stat rules from *Decisions* exactly.

## Implementation steps

Do them in order and keep each step buildable. Commit per step
(conventional commits, e.g. `feat(ios-widget): ...`).

### Step 0: Signing spike (do first, abort early if it fails)

The IPA is signed with automatic signing for team `CR2269QVDK`
(`scripts/build_ipa.py`). Confirm that this team can provision **App Groups**
and a widget extension: add the capability in a scratch branch and run
`just build-frontend-ios-ipa --dry-run`, then a real device build. If App
Groups are unavailable to the team, stop and report back. The fallback
(a widget without shared data) is not useful, so the plan needs a decision.

### Step 1: Project, targets, entitlements

Hand-edit `frontend-ios/CalCo.xcodeproj/project.pbxproj`, following its
existing conventions (synthetic 24-hex IDs `1A00…`, synchronized root groups).
Pick unused IDs and grep before you use one.

1. New synchronized root groups: `Shared` and `Widget` (both in `mainGroup`
   children).
2. New target **`CalCoWidget`**, `productType = "com.apple.product-type.app-extension"`,
   product `CalCoWidget.appex`; `fileSystemSynchronizedGroups = (Shared, Widget)`.
   Frameworks: `WidgetKit.framework`, `SwiftUI.framework`. No SwiftPM packages.
3. App target: add `Shared` to its `fileSystemSynchronizedGroups`; add an
   **Embed Foundation Extensions** copy-files phase (`dstSubfolderSpec = 13`)
   embedding `CalCoWidget.appex`; add a target dependency on `CalCoWidget`.
4. Localization: the widget must bundle `Resources/Localizable.xcstrings`
   (single catalog rule). Add the `Resources` group to the widget target with a
   `PBXFileSystemSynchronizedBuildFileExceptionSet` that excludes
   `Assets.xcassets` from the widget (the widget doesn't need the app icon).
   If the exception set proves fragile, the alternative is to add
   `Localizable.xcstrings` as a plain file reference to the widget's
   Resources phase. Don't create a second catalog.
5. Build configurations for the widget (Debug/Release/Test), using the same
   xcconfigs as the app (`Config/Debug.xcconfig` etc.):
   `PRODUCT_BUNDLE_IDENTIFIER` per *Decisions*, `INFOPLIST_FILE = Widget/Info.plist`,
   `CODE_SIGN_ENTITLEMENTS = Widget/CalCoWidget.entitlements`,
   `SKIP_INSTALL = YES`, `APPLICATION_EXTENSION_API_ONLY = YES`,
   same deployment target and device family, `SWIFT_VERSION` as app.
   Exclude `Info.plist` and `.entitlements` from the synchronized group's
   build phases (exception set) so they aren't copied as resources.
6. xcconfigs: add `CALCO_APP_GROUP = group.dev.calco.CalCo` to Debug and
   Release, and `group.dev.calco.CalCo.Test` to Test.
7. Entitlements: new `Config/CalCo.entitlements` for the app
   (`CODE_SIGN_ENTITLEMENTS` on all three app configs) and
   `Widget/CalCoWidget.entitlements`, both with
   `com.apple.security.application-groups = [$(CALCO_APP_GROUP)]`.
8. Info.plists: add `<key>CALCOAppGroup</key><string>$(CALCO_APP_GROUP)</string>`
   to `Config/Info-{Debug,Release,Test}.plist`. Create `Widget/Info.plist` with
   `NSExtension → NSExtensionPointIdentifier = com.apple.widgetkit-extension`,
   the same `CALCOAppGroup` key, and standard bundle keys
   (`CFBundleDisplayName` "CalCo").
9. Extend the app's "Validate Release API base URL" script phase (or add a
   sibling check): in Test, fail if `CALCO_APP_GROUP` equals the Debug/Release
   group.
10. Schemes: `CalCo` and `CalCo-E2E` build the widget implicitly through the
    target dependency. Don't add a widget scheme to `xcshareddata` unless
    needed for debugging (Xcode creates a local one).
11. `scripts/build_ipa.py`: automatic signing should cover the extension.
    Confirm in Step 0 and update the dry-run expectations in
    `scripts/test_build_ipa.py` only if its output changes.
12. `scripts/test_design_system.py` and `test_e2e_configuration.py` parse the
    project. Run them and fix any assumption that there are exactly three
    targets, rather than weakening the assertions.

Acceptance: the Debug simulator build succeeds; `CalCo.app/PlugIns/CalCoWidget.appex`
exists; `codesign -d --entitlements - ` on both shows the right group.

### Step 2: Shared code

Create the files from *Shared model* in `frontend-ios/Shared/`. Then:

- Change `macroColor(_:)` in `View/Diary.swift` to delegate to
  `MacroPalette.color(_:)` (map `DiaryMacroKind` → `WidgetMacro`). This keeps
  one source for the colors; existing behavior is unchanged.
- `WidgetDaySummary` gets an app-only convenience initializer in **app code**
  (`Store/WidgetSummaryMapping.swift`, not in `Shared/`):
  `init(snapshot: DiaryDaySnapshot, generatedAt: Date)`, which sums logs and
  maps `DiaryGoalTargets`.

### Step 3: App-side refresher and triggers

1. `Store/WidgetSummaryRefresher.swift`: `actor WidgetSummaryRefresher` with
   `static let shared`. API:
   ```swift
   func refresh(
       today: LocalDiaryDate,
       fetch: @Sendable (LocalDiaryDate) async throws -> DiaryDaySnapshot,
       isCurrent: @Sendable () async -> Bool,
   ) async
   func clear() async
   ```
   `refresh` cancels the previous task, then fetches. After the fetch it checks
   `Task.isCancelled` and `await isCurrent()`, builds the summary, and calls
   `store.save`. If the value changed, it calls
   `WidgetCenter.shared.reloadTimelines(ofKind: CalCoWidgetKind.daySummary)`.
   On `DiaryServiceError.unauthorized` it calls `clear()`. Other errors are
   logged with `NSLog("[CalCo][Widget] …")` and otherwise ignored. `clear`
   cancels in-flight work, calls `store.clear()`, and reloads if something was removed.
   If `WidgetSummaryStore(appGroup:)` is nil (missing entitlement), every call
   is a logged no-op. It must never crash.
2. TCA dependency `widgetSummaryClient` (`Store/WidgetSummaryClient.swift`,
   following the existing client pattern, e.g. `DiaryEntries.Client`):
   ```swift
   struct WidgetSummaryClient: Sendable {
       var refresh: @Sendable (_ today: LocalDiaryDate, _ generation: UInt64) async -> Void
       var clear: @Sendable () async -> Void
   }
   ```
   `testValue`: both closures record calls or are unimplemented, matching the
   codebase's convention for test doubles. `previewValue`: no-op.
3. Wire live in `App/NativeWindowRuntime.swift` next to `diaryClient`.
   `refresh` calls `WidgetSummaryRefresher.shared.refresh(today:fetch:isCurrent:)`
   with `fetch = diaryService.fetchDiary(for:)` and
   `isCurrent = { await MainActor.run { isCurrentGeneration(generation) } }`.
   Skip wiring entirely under `isHostedUnitTest` (no live calls in unit tests).
4. Triggers (send as fire-and-forget `.run` effects; they never block UI):
   - `AppRoot`: when the session subscription moves the phase to `.signedIn`;
     on `.foreground` and `.calendarDayChanged` while signed in (alongside the
     existing `.dayChanged`, even if the date didn't change). Pass the
     window's session generation. **Check the field name** in
     `WindowRoot.State`/`DiaryTab.State`; it is the same generation
     `DiaryMutationDelivery.generation` uses.
   - `AppRoot`: when the phase leaves `.signedIn` for any reason (the
     "signed-in window disappearing (logout/account switch)" branch near
     `App/AppRoot.swift:117`, and the `.signedOut`/expiry transitions), call
     `widgetSummaryClient.clear()`.
   - `DiaryTab.applyAuthoritativeMutation(delivery)`: if
     `delivery.affectedDates.contains(state.today)` or
     `delivery.editor?.date == state.today`, call refresh. **Audit all write
     paths** reach this action: grep `applySavedLog`, `applyDeletedLog`,
     `LogUndoClient`, `DiaryRowActionsClient`, and `DiaryLatest` submissions.
     Any path that applies a mutation to today without this action (e.g. undo
     of a delete, move, copy-to-today, or a repeat from Latest) needs its own
     trigger. List what you found in the PR description.
   - `DiaryTab.applySavedGoal(targets, effectiveDate)`: if
     `effectiveDate <= state.today`, refresh.
   - `AppRoot.Content`: on `scenePhase == .background`, wrap any in-flight
     refresh in `UIApplication.shared.beginBackgroundTask` so it can finish.
     Implement this inside the refresher (`refresh` begins the task, ends it in
     `defer`). Do not start a new fetch on background.
5. Multiple windows (iPad): each window has its own store and may trigger a
   refresh; the shared actor coalesces them (latest wins). Nothing else to do.

### Step 4: Widget extension

Files in `frontend-ios/Widget/` (they keep the repo's naming: domain-qualified,
no `View` suffix):

- `CalCoWidgetBundle.swift`: `@main struct CalCoWidgetBundle: WidgetBundle`
  containing `DaySummaryWidget()`.
- `DaySummaryWidget.swift`: `StaticConfiguration(kind: CalCoWidgetKind.daySummary, provider: DaySummaryProvider())`,
  `.configurationDisplayName`, `.description`, `.supportedFamilies([.systemMedium])`,
  `.contentMarginsDisabled()` **not** used (keep system margins).
- `DaySummaryProvider.swift`: `TimelineProvider` with entry
  `DaySummaryEntry { date: Date; layout: WidgetDayLayout? ; isPlaceholder: Bool }`.
  `getTimeline` loads the store, computes today with `Calendar.current`, and
  builds the entries from *Decisions → Timeline*. The date helpers duplicate
  just the `yyyy-MM-dd` formatting (don't import app code), or move a tiny
  formatter into `Shared/` and have `LocalDiaryDate.formatted` keep its own
  implementation.
- `DaySummaryContent.swift`: the SwiftUI rendering from *Visual spec*, split
  into `DaySummaryHeader`, `DaySummaryBar`, `DaySummaryStats`,
  `DaySummarySignedOut`. Include `#Preview(as: .systemMedium)` timelines for
  all seven states.
- Add every new localization key to `Resources/Localizable.xcstrings` with an
  English value. Keys: `widget.daySummary.name`, `.description`,
  `.signedOut`, `.kcalOfTarget` ("%@ / %@ kcal"), `.kcal` ("%@ kcal"),
  `.left` ("%@ left"), `.over` ("%@ over"), `.gramsLeft` ("%@ g left"),
  `.gramsOver` ("%@ g over"), `.grams` ("%@ g"); reuse the existing
  `diary.macro.protein|carbs|fat` keys ("Protein", "Carbs", "Fat") for the macro
  names; and `widget.daySummary.a11y.*` for the VoiceOver
  sentence parts.

### Step 5: Tests

Unit tests go in `Tests/` (the `CalCoTests` target, `@testable import CalCo`;
`Shared/` compiles into the app so it's reachable). Follow `docs/testing.md`:
behavior, not construction.

- `WidgetDayLayoutTests.swift`: the seven states; segment fractions sum to
  `eaten/scale`; Atwater split proportions; tick only when over, at
  `target/eaten`; no-target scale; neutral segment; stale date → zero eaten
  with targets kept; version mismatch → nil; negative/NaN inputs clamp.
- `WidgetSummaryStoreTests.swift`: round-trip with a unique throwaway suite
  name (`UserDefaults(suiteName: "test.\(UUID())")`, removed in teardown);
  `save` returns false for an identical value; `clear` on empty returns false;
  corrupt JSON loads as nil.
- `WidgetSummaryMappingTests.swift`: snapshot → summary sums logs, maps goals.
- `WidgetSummaryTriggerTests.swift` (TCA `TestStore`): a mutation touching
  today calls `refresh` once with the right generation; a mutation on another
  date doesn't; a goal saved for a future date doesn't; foreground and
  day-change refresh; a sign-out/expiry transition calls `clear`. Use the
  existing test support (`DiaryTestSupport.swift`, `AppRootTests.swift`) for
  store setup.
- Refresher behavior (`WidgetSummaryRefresherTests.swift`): with an
  injectable store and reload hook (give the actor an internal init taking
  `store` and `reload: @Sendable () -> Void`): a stale generation doesn't
  write; a second refresh cancels the first (the first's late result doesn't
  write); unauthorized clears; an unchanged value doesn't reload.
- No widget UI tests (XCUITest can't drive the Home Screen reliably). Use
  previews plus the manual QA below.

### Step 6: Tap to open today (optional for first merge)

- Register URL scheme `calco` (`CFBundleURLTypes`) in the three app Info.plists.
- `AppRoot.Content`: `.onOpenURL { url in store.send(.openURL(url)) }`; route
  `calco://diary/today` to `WindowRoot` → select `.diary` tab and
  `DiaryTab`/`DiaryEntries.selectDate(today)`, reusing the existing tab
  selection path. Ignore it when not signed in, so login shows as usual.
- The widget sets `.widgetURL(URL(string: "calco://diary/today"))`.
- Test: a reducer test that `openURL` selects the diary tab and today; unknown
  URLs are ignored.

### Step 7: Docs

- `docs/ios-design.md`: add a short "Widgets" section covering the
  labels-not-color rule, the macro palette source, and the push-only data
  model.
- `docs/features.md`: list the widget.
- `frontend-ios/README.md`: note the App Group and widget target under
  Requirements/Build.

## Verification

Run from the repo root inside `nix develop`:

```bash
python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'
just check-frontend-ios-format          # run just format-frontend-ios first
just check-frontend-ios-lint
# Debug simulator build (includes widget)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project frontend-ios/CalCo.xcodeproj -scheme CalCo -configuration Debug \
  -destination 'generic/platform=iOS Simulator' build
# E2E/Test build (checks Test app group/bundle IDs)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project frontend-ios/CalCo.xcodeproj -scheme CalCo-E2E -configuration Test \
  -destination 'generic/platform=iOS Simulator' build
# Unit tests (README command, -only-testing:CalCoTests)
just build-frontend-ios-ipa --dry-run
```

Focused UI journeys, only if Step 3 or 6 changed the flows they cover (one
simulator, `ios:mini`, `--only-testing` per method): the settings sign-out
journey (`testSettingsRootDrillDownsAndSignOutConfirmation`), plus the
diary swipe-delete journey
(`testDiarySwipeDeleteCommitsImmediatelyAndFailureOffersRetry`).

### Manual QA (record against the tested revision)

On an iPhone simulator with `just dev-backend` + `just dev-frontend-ios ios:mini`:

1. Sign in, then add the CalCo widget (medium). It shows today's totals and matches the diary hero.
2. Log a food for today → background the app → widget updates within a few seconds.
3. Log a food for yesterday → widget unchanged.
4. Delete today's log, undo it, move it to another slot, and copy yesterday's
   to today: the widget is correct after each.
5. Raise the goal in Settings (effective today) → widget target updates.
6. Go over the goal → "N over" in red, goal tick visible, macro "g over".
7. Sign out → widget shows "Open CalCo to see today". Sign in as a different
   user → that user's numbers only.
8. Change the simulator date past midnight (or wait) → widget shows 0 eaten
   with targets, without opening the app.
9. Dark mode, tinted Home Screen, clear mode, largest Dynamic Type allowed:
   nothing truncates numbers, and meaning is readable without color.
10. VoiceOver on the widget reads the full sentence.
11. (Step 6) Tap the widget while viewing another day/tab → Diary today opens.
12. iPad: repeat 1-2 with two app windows open.

## Risks and open questions

- **App Groups on the signing team** (Step 0). Blocking if unsupported.
- **pbxproj hand-editing.** The project uses synthetic IDs and project
  scripts parse it. Validate by opening the project in Xcode once and
  confirming Xcode doesn't rewrite it unexpectedly; if it normalizes the
  file, commit that normalization separately.
- **Freshness.** Changes from other devices appear only when the iOS app
  runs. If that's unacceptable, see *Future work*.
- **Kcal vs Atwater mismatch.** Logged energy can differ from `4P+4C+9F`
  (fiber, alcohol, rounding). The bar length always follows logged kcal and
  the segments show proportions only; the kcal captions show Atwater values
  and may not sum to the header. This is intentional; mention it in the PR.

## Future work

- `systemSmall` (vertical-bars variant) and `accessoryRectangular` Lock
  Screen widget reusing `WidgetDayLayout`.
- Widget-side fetch using a scoped, read-only API key stored in a shared
  Keychain access group (the app already manages API keys), for cross-device
  freshness. Needs a backend read-only scope first.
- Interactive "Log" button (App Intent) opening the log sheet.
