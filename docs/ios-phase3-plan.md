# iOS Phase 3: design system, detailed plan

Parent plan: [ios-overhaul-plan.md](ios-overhaul-plan.md), Phase 3. Base
revision: `fbe132fd` on `feature/ios-overhaul`. Orchestration notes, the
inventory and the reviews are in `/private/tmp/calco-orch/p3/`
(not committed). The baseline on `fbe132fd` is 221 unit tests passing, with
two warnings in test sources and none in app sources.

Phase 3 adds a small set of shared SwiftUI primitives under `frontend-ios/Ui/`,
moves the region-level loading, error, empty and notice views, and the pinned
action bars, onto them, and deletes the per-screen copies. It is a presentation
refactor: **no reducer, action, state, API, navigation or localization-key
changes.**

## Decisions (after the plan review)

| Question | Decision |
| --- | --- |
| Pin FoodShow Log, FoodEditor Save and AdHoc Review? | **No.** Pinning changes how these screens are used. FoodShow logging becomes a portion sheet in Phase 4. Pushed editors get a trailing toolbar Save in Phase 6, per `docs/ios-design.md`. Phase 3 only migrates the existing pinned bars. |
| `MacroSummary` | **Deferred to Phase 4.** Its only caller would be FoodShow's live nutrition, and the Phase 4 portion sheet is its second user. |
| Skeleton loading | **Deferred to Phase 5** (Diary skeleton rows are its first user). |
| Toast host (overlay, Undo, timer) | **Deferred to Phase 4.** `Notice` already supports one action and a dismiss, so the toast will host a `Notice`. |
| Macro colours | Change to the design doc: protein pink, carbs **green**, fat **orange** (today carbs are blue and fat is yellow). The mapping stays in `View/Diary.swift` (`macroColor`) because it uses the domain type `DiaryMacroKind`; `Ui/` stays generic. |
| Error styling | Errors stop being plain red text: a red warning icon next to `.primary` text, so the meaning doesn't depend on colour alone. Success, warning and info notices follow the same icon-plus-text pattern. |
| Retry prominence | Kept per site through `UiAction.prominence`. |
| Swift mode | The project is Swift **5.0** language mode (`Config/Common.xcconfig`). Don't change it. A clean Debug build must still show 0 app-source warnings. |

## Ground rules (read before touching code)

1. **Do not change reducers, `State`, `Action` or the catalog.** Only edit
   SwiftUI `Content` views and their private view helpers, plus the files your
   step lists explicitly. If an instruction seems to need a reducer change,
   stop and report it.
2. **Accessibility identifiers move 1:1.** If an identifier was on a `Text` or
   `Label`, it goes on the primitive's message leaf (`messageIdentifier:`). If
   it was on a container (`HStack`, `VStack`, `Section`, `GroupBox`), it goes on
   the primitive that replaces that container (`.accessibilityIdentifier(...)`
   at the call site). If it was on a `Button`, it goes on the `UiAction`
   (`identifier:`). The per-site table in each step says which. Never add an
   identifier that didn't exist, and never drop one.
3. **Keep accessibility labels and values.** Keep every existing
   `.accessibilityLabel`, `.accessibilityValue`, `.accessibilityElement(...)`,
   `.accessibilityHidden` and `.accessibilityIdentifier` modifier that is not
   on a replaced view, in the same place.
4. **Keep structure.** Keep the same `Form`/`List`/`Section`/`ScrollView`
   boundaries, the same `if`/`switch` branches, the same actions sent, the same
   disabled conditions and the same outer frames/padding. A `Form` row that
   held a message and a separate `Button` row keeps them as separate rows. Don't
   put two tappable controls into one `Form` row.
5. **Primitives take already-localized `String`s.** `Ui/` files contain no
   `String(localized:` and no `import ComposableArchitecture`.
6. **Naming:** no `View`/`Feature` suffix on app types. Source basenames must be
   unique.
7. **Concurrency:** no `@unchecked Sendable`, `nonisolated(unsafe)`,
   `@preconcurrency` or `@Sendable` on UI callbacks. Callbacks are
   `@escaping @MainActor () -> Void`. At call sites write
   `{ store.send(.retry) }`. Don't pass a method reference.
8. **Format only the files you changed:**
   `swiftformat <file> <file> ... --config .swiftformat`.
9. **Table shorthand.** In the step tables, `ContentState(.failed(...))` means
   `ContentState(kind: .failed(message: ..., retry: ...))`, and a bare dotted
   key like `diary.retry` used as a title means
   `String(localized: "diary.retry")`. Quoted strings such as `"diary.retry"`
   in an `identifier:` are accessibility identifiers and stay literal. Always
   write the full, labelled Swift form.
10. **Do not commit, do not run UI tests, and do not touch the `CalCo UI *`
   simulators.** The orchestrator runs UI tests and commits.

## Commands

Run from the repository root. `<DD>` and `<LOG>` are given in your task.
`<SIM>` is the iPhone 17 simulator `D899DC34-E202-42C9-A40A-D84CE4501AD8`.
Simulators must be addressed by `id=`; `name=` lookups fail here.

```bash
PYTHONPATH=frontend-ios/scripts python3 -c \
  'import dev_simulator; raise SystemExit(0 if dev_simulator.audited_pins_match() else 1)' \
  || { echo "pin audit failed"; exit 1; }
/usr/bin/env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer /usr/bin/xcodebuild \
  -project frontend-ios/CalCo.xcodeproj -scheme CalCo -configuration Debug \
  -destination 'platform=iOS Simulator,id=<SIM>' \
  -derivedDataPath <DD> \
  -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation \
  -only-testing:CalCoTests test > <LOG> 2>&1
status=$?
grep -E '(warning|error):' <LOG> | grep '/frontend-ios/' | grep -v SourcePackages | sort -u
grep -E 'Executed [0-9]+ tests' <LOG> | tail -1
echo "xcodebuild exit $status"
```

Pass condition: `xcodebuild exit 0`, no warning or error lines from
`frontend-ios/` sources, and `Executed 221 tests, with 0 failures`.

```bash
python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'
swiftformat frontend-ios --config .swiftformat --lint
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer PATH="/usr/bin:$PATH" \
  swiftlint lint --config .swiftlint.yml --strict
```

If `swiftformat`/`swiftlint` are not on `PATH`, run them through
`nix develop -c <command>`.

## The primitives (exact code)

Create these files verbatim in `frontend-ios/Ui/`. Supporting types may share a
file with the primitive they serve; that is the only exception to "one type per
file".

### `Ui/UiAction.swift`

```swift
import SwiftUI

/// A button that a primitive renders on the caller's behalf.
struct UiAction {
    enum Prominence {
        case prominent
        case bordered
        case borderless
        case plain
    }

    let title: String
    let identifier: String?
    let prominence: Prominence
    let isDisabled: Bool
    let perform: @MainActor () -> Void

    init(
        _ title: String,
        identifier: String? = nil,
        prominence: Prominence = .bordered,
        isDisabled: Bool = false,
        perform: @escaping @MainActor () -> Void,
    ) {
        self.title = title
        self.identifier = identifier
        self.prominence = prominence
        self.isDisabled = isDisabled
        self.perform = perform
    }
}

struct UiActionButton: View {
    let action: UiAction

    var body: some View {
        styled(Button(action.title) { action.perform() })
            .disabled(action.isDisabled)
            .accessibilityIdentifier(ifPresent: action.identifier)
    }

    @ViewBuilder
    private func styled(_ button: Button<Text>) -> some View {
        switch action.prominence {
        case .prominent: button.buttonStyle(.borderedProminent)
        case .bordered: button.buttonStyle(.bordered)
        case .borderless: button.buttonStyle(.borderless)
        case .plain: button.buttonStyle(.plain)
        }
    }
}

extension View {
    /// Applies an accessibility identifier only when one is given.
    @ViewBuilder
    func accessibilityIdentifier(ifPresent identifier: String?) -> some View {
        if let identifier {
            accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}
```

### `Ui/ContentState.swift`

A region's loading, failed-with-retry or empty state. It adds **no**
accessibility element or identifier of its own: the caller attaches the
container identifier exactly where the old container had it.

```swift
import SwiftUI

struct ContentState: View {
    enum Kind {
        case loading(message: String?)
        case failed(message: String, retry: UiAction?)
        case empty(title: String, message: String?, systemImage: String, action: UiAction?)
    }

    enum Placement {
        /// Centered in the region; the caller keeps the outer frame and padding.
        case region
        /// One leading-aligned `Form`/`List` row. Only for `.loading`.
        case row
    }

    let kind: Kind
    var placement: Placement = .region
    /// Identifier for the message text (loading label or failure message).
    var messageIdentifier: String?

    var body: some View {
        switch kind {
        case let .loading(message):
            loading(message)
        case let .failed(message, retry):
            VStack(spacing: 16) {
                Label {
                    Text(message)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
                .accessibilityIdentifier(ifPresent: messageIdentifier)
                if let retry {
                    UiActionButton(action: retry)
                }
            }
            .frame(maxWidth: .infinity)
        case let .empty(title, message, systemImage, action):
            ContentUnavailableView {
                Label(title, systemImage: systemImage)
            } description: {
                if let message {
                    Text(message)
                }
            } actions: {
                if let action {
                    UiActionButton(action: action)
                }
            }
        }
    }

    @ViewBuilder
    private func loading(_ message: String?) -> some View {
        switch placement {
        case .region:
            if let message {
                ProgressView(message)
                    .accessibilityIdentifier(ifPresent: messageIdentifier)
            } else {
                ProgressView()
            }
        case .row:
            HStack(spacing: 8) {
                ProgressView()
                if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier(ifPresent: messageIdentifier)
                }
            }
        }
    }
}
```

### `Ui/Notice.swift`

An inline status message: a validation/save error, a saved/deleted
confirmation, a warning, or a dismissible banner. With no action and no
dismiss it renders **one** `Label` leaf, with no spacer and no container. With
an action or dismiss it renders the same `HStack` + `.contain` shape as today's
`DiaryDay.noticeRow`.

```swift
import SwiftUI

struct Notice: View {
    enum Tone {
        case success
        case info
        case warning
        case error
    }

    let message: String
    let tone: Tone
    let systemImage: String?
    let font: Font
    let messageIdentifier: String?
    let action: UiAction?
    let dismiss: UiAction?
    /// `true`: dismiss is an "xmark" icon (title becomes its VoiceOver label).
    /// `false`: dismiss is a text button.
    let dismissAsIcon: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        message: String,
        tone: Tone = .info,
        systemImage: String? = nil,
        font: Font = .footnote,
        messageIdentifier: String? = nil,
        action: UiAction? = nil,
        dismiss: UiAction? = nil,
        dismissAsIcon: Bool = true,
    ) {
        self.message = message
        self.tone = tone
        self.systemImage = systemImage
        self.font = font
        self.messageIdentifier = messageIdentifier
        self.action = action
        self.dismiss = dismiss
        self.dismissAsIcon = dismissAsIcon
    }

    var body: some View {
        if action == nil, dismiss == nil {
            leaf
        } else {
            let stacked = dynamicTypeSize.isAccessibilitySize
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                leaf
                if !stacked {
                    Spacer(minLength: 8)
                }
                if let action {
                    UiActionButton(action: action)
                }
                if let dismiss {
                    dismissButton(dismiss)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    private var leaf: some View {
        Label {
            Text(message)
                .foregroundStyle(textColor)
        } icon: {
            Image(systemName: systemImage ?? defaultImage)
                .foregroundStyle(iconColor)
        }
        .font(font)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier(ifPresent: messageIdentifier)
    }

    @ViewBuilder
    private func dismissButton(_ dismiss: UiAction) -> some View {
        if dismissAsIcon {
            Button {
                dismiss.perform()
            } label: {
                Image(systemName: "xmark")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(dismiss.isDisabled)
            .accessibilityLabel(dismiss.title)
            .accessibilityIdentifier(ifPresent: dismiss.identifier)
        } else {
            UiActionButton(action: dismiss)
        }
    }

    private var defaultImage: String {
        switch tone {
        case .success: "checkmark.circle.fill"
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch tone {
        case .success: .green
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }

    private var textColor: Color {
        switch tone {
        case .success, .info: .secondary
        case .warning, .error: .primary
        }
    }
}
```

### `Ui/PinnedActionBar.swift`

```swift
import SwiftUI

/// The screen's primary action, outside the scroll content and above the keyboard.
/// Use as `.safeAreaInset(edge: .bottom, spacing: 0) { PinnedActionBar { ... } }`.
struct PinnedActionBar<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }
}

/// Full-width label for a pinned primary button, with an optional busy spinner.
struct PinnedActionLabel: View {
    let title: String
    var isBusy = false

    var body: some View {
        HStack(spacing: 8) {
            if isBusy {
                ProgressView()
                    .accessibilityHidden(true)
            }
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }
}
```

### `Ui/MacroBar.swift`

Replaces `BriefCapsuleProgressStyle` (same drawing). Callers keep their outer
`ProgressView(value:)` and its identifier and label modifiers.

```swift
import SwiftUI

/// A capsule progress bar for calorie and macro progress.
struct MacroBarStyle: ProgressViewStyle {
    let color: Color
    var height: CGFloat = 7

    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { proxy in
            let clamped = min(max(configuration.fractionCompleted ?? 0, 0), 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.18))
                Capsule()
                    .fill(color)
                    .frame(width: proxy.size.width * clamped)
            }
        }
        .frame(height: height)
    }
}
```

### `Ui/NutritionSummaryRow.swift`

Title, optional badge, optional subtitle and optional trailing value. It has no
accessibility modifiers: callers keep their `Button`, `.accessibilityElement`,
`.accessibilityLabel` and `.accessibilityIdentifier`.

```swift
import SwiftUI

struct NutritionSummaryRow<Badge: View>: View {
    let title: String
    let subtitle: String?
    let trailing: String?
    let emphasizeTrailing: Bool
    let alignment: VerticalAlignment
    private let badge: Badge

    init(
        title: String,
        subtitle: String? = nil,
        trailing: String? = nil,
        emphasizeTrailing: Bool = false,
        alignment: VerticalAlignment = .firstTextBaseline,
        @ViewBuilder badge: () -> Badge,
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
        self.emphasizeTrailing = emphasizeTrailing
        self.alignment = alignment
        self.badge = badge()
    }

    var body: some View {
        HStack(alignment: alignment, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                badge
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(emphasizeTrailing ? .subheadline.weight(.semibold) : .caption)
                    .foregroundStyle(emphasizeTrailing ? Color.primary : Color.secondary)
                    .monospacedDigit()
            }
        }
    }
}

extension NutritionSummaryRow where Badge == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        trailing: String? = nil,
        emphasizeTrailing: Bool = false,
        alignment: VerticalAlignment = .firstTextBaseline,
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            trailing: trailing,
            emphasizeTrailing: emphasizeTrailing,
            alignment: alignment,
            badge: { EmptyView() },
        )
    }
}
```

### Call-site examples

```swift
// Region failure with a prominent Retry; the container id stays where it was.
ContentState(kind: .failed(
    message: message,
    retry: UiAction(
        String(localized: "diary.retry"),
        identifier: "diary.retry",
        prominence: .prominent,
    ) { store.send(.diary(.retry)) },
))
.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
.padding()
.accessibilityIdentifier("diary.error")

// Form loading row.
ContentState(kind: .loading(message: String(localized: "foodDetail.loading")), placement: .row)
    .accessibilityIdentifier("foodDetail.loading")

// Leaf error with the id on the message (was Text(...).foregroundStyle(.red).accessibilityIdentifier(id)).
Notice(message: error, tone: .error, messageIdentifier: "library.editor.error")

// Dismissible banner (was DiaryDay.noticeRow).
Notice(
    message: notice.message,
    tone: .success,
    messageIdentifier: "diary.mutationNotice",
    dismiss: UiAction(
        String(localized: "diary.common.dismiss"),
        identifier: "diary.mutationNotice.dismiss",
    ) { store.send(.diary(.clearMutationNotice)) },
)
.accessibilityValue(notice.title)
```

`Notice`'s initializer takes its arguments in the order `message, tone,
systemImage, font, messageIdentifier, action, dismiss, dismissAsIcon`.
`ContentState`'s memberwise initializer takes `kind, placement,
messageIdentifier`. Any defaulted argument can be left out, but the ones you
pass must stay in that order.

## Inventory ledger

Every inventory group (`/private/tmp/calco-orch/p3/inventory.md`) has a
disposition. **M** = migrate in the given step, **R** = retain as is (with
the reason), **D** = deferred to a later phase.

| Group | Disposition |
| --- | --- |
| A region/row loaders (all 28 sites) | M (steps 2–5), except the cases below |
| A: `SessionStatus` root restoring (AppRoot) | R: root session state, not a region |
| A: MealList refresh overlay (small spinner over rows) | R: an overlay, not a region state |
| A: BarcodeScan.Content loader | Deleted with the dead view (step 1) |
| A2 in-button busy spinners (13) | R: button labels; Phase 4/6 redesign these actions. Exceptions: MealLog and API-key create move to `PinnedActionLabel(isBusy:)` (step 4/5) |
| Other indeterminate spinners: assistant sending, search quick-add progress, LogEntry busy row, API-key revoking, API-key create overlay | R, except the LogEntry busy row, which goes inside `PinnedActionBar` (step 2) |
| B errors: region failures with Retry | M → `ContentState(.failed)` |
| B errors: Form/List rows (message row + separate Retry row) | M → `Notice(tone: .error)` for the message. The Retry `Button` row is left as is |
| B errors: red validation/save footnotes | M → `Notice(tone: .error)` |
| B: AuthRestoreFailure, CalCoApp config error, AdminUnsupported, SessionStatus.unavailable | R: full-screen root states |
| B: assistant request error box, assistant status failed | M → see step 3 (box kept, message styled) |
| C empty: `ContentUnavailableView` sites | M → `ContentState(.empty)` |
| C: Diary empty slot text, Library empty/search-empty, search idle prompt, MealForm search empty | R: plain list/row text inside populated layouts (Library ids are tested as plain text) |
| C: Nutrition report empty callouts, CustomFoodShow removed | R: domain report / single status line |
| D notices: Diary `noticeRow` ×3, saved ticks, quick-add banners, red/orange/green status lines | M → `Notice` |
| D: assistant intro/barcode/draft notes, new-response button, FoodEditor barcode notice, Search logging context, Diary Settings goal status, MealForm total helper/unit fallback, API-key storage warnings, uncertain-create block (except its error line), NutritionDetailsReport coverage/guidance, AdminUnsupported | R: explanatory copy or domain displays, not status notices |
| E pinned bars: LogEntry, MealShow open-log, MealLog, API-key create, MealForm error bar | M → `PinnedActionBar` |
| E: FoodShow Log, FoodEditor Save, AdHoc Review, UsersLogin Sign In, API secret Done | R/D: Phase 4 (FoodShow) and Phase 6 (editors). Login and secret Done stay in the form |
| F macro: Diary calorie and macro bars | M → `MacroBarStyle`; colours updated |
| F: FoodShow live nutrition | D → `MacroSummary` in Phase 4 |
| F: NutritionTable, NutrientEditor, Diary Settings goal fields, Barcode/assistant tables, NutritionDetailsReport | R: shared domain views already, or editable fields |
| G rows: Diary log rows, MealShow component rows, MealForm ingredient results | M → `NutritionSummaryRow` |
| G: SearchResultRow, recents, Library rows, MealList rows | R: no trailing value, different shape (Phase 4/6 rework them) |

Update the parent plan's Phase 3 text to match these deferrals when Phase 3
is marked done (step 6).

## Steps

The orchestrator runs the steps strictly in order. Each step is one commit
after review and its UI gate.

### Step 1: `Ui/` group, primitives, Diary macro bars, dead code

Files: the six new `Ui/*.swift`, `CalCo.xcodeproj/project.pbxproj`,
`View/Diary.swift`, `Page/Diary/DiaryDay.swift` (bar style call sites only),
`Component/BarcodeScan.swift`, `Tests/DiaryRefreshCancellationTests.swift`,
`frontend-ios/README.md`, `frontend-ios/AGENTS.md`.

1. Create the six files in "The primitives" verbatim.
2. `project.pbxproj`: three insertions, nothing else.
   - In the `PBXFileSystemSynchronizedRootGroup` section, after the `View`
     entry (`1A000000000000000000000C`), add:
     ```
     		1A00000000000000000000F1 /* Ui */ = {
     			isa = PBXFileSystemSynchronizedRootGroup;
     			path = Ui;
     			sourceTree = "<group>";
     		};
     ```
     First check that `grep -c 1A00000000000000000000F1` returns 0.
   - In the main `PBXGroup` `children` list, add `1A00000000000000000000F1 /* Ui */,`
     right after the `View` child line.
   - In the **CalCo** native target's `fileSystemSynchronizedGroups`, add
     `1A00000000000000000000F1 /* Ui */,` right after
     `1A000000000000000000000C /* View */,`. Do **not** touch the `CalCoTests`
     or `CalCoUITests` targets.
   - Run `plutil -lint frontend-ios/CalCo.xcodeproj/project.pbxproj`.
3. `View/Diary.swift`: delete `BriefCapsuleProgressStyle`. In `macroColor`,
   change carbs to `.green` and fat to `.orange`.
4. `DiaryDay.swift`: replace the two
   `.progressViewStyle(BriefCapsuleProgressStyle(fraction: f, color: c, height: h))`
   with `.progressViewStyle(MacroBarStyle(color: c, height: h))`. Change
   nothing else around them (outer `ProgressView(value:)`, identifier, label).
5. `Component/BarcodeScan.swift`: delete the `extension BarcodeScan { struct Content ... }`
   that starts at the `struct Content: View` near line 213, and the
   `private struct BarcodeKeyboardModifier` near line 442. Keep the reducer,
   models and client. Remove `import SwiftUI` only if nothing else in the file
   needs it. Don't delete catalog keys.
6. `Tests/DiaryRefreshCancellationTests.swift`: fix the unused `oldToken`
   (around line 288) and `token` (around line 394) warnings by replacing the
   binding with `_`. Don't change test logic.
7. README source-layout table: add the row
   `| \`Ui/\` | Generic design primitives (ContentState, Notice, PinnedActionBar, MacroBarStyle, NutritionSummaryRow) |`
   after the `View/` row. In `frontend-ios/AGENTS.md`, replace the sentence
   "Add a `Ui/` group only when there are actual generic design primitives to
   put in it." with "`Ui/` holds generic design primitives with no domain
   types. Use them for loading, error, empty, notice and pinned-action UI
   instead of hand-built copies, and add a primitive only once it has more
   than one user."

Accept: build and unit tests pass with **0** warnings (including the two test
warnings), and `plutil -lint` passes. UI gate: the Diary summary journey.

### Step 2: Diary screens

Files: `Page/Diary/DiaryDay.swift`, `Page/Diary/DiarySettings.swift`,
`Page/FoodLog/FoodLogEntry.swift`.

`DiaryDay`:

| Site (today) | Replace with |
| --- | --- |
| `loadingView` (VStack id `diary.loading`) | `ContentState(kind: .loading(message: String(localized: "diary.loading")))` keeping `.frame(maxWidth: .infinity, maxHeight: .infinity)`, `.padding()` and `.accessibilityIdentifier("diary.loading")` on the result. Keep the `Spacer()` behaviour by using `alignment: .top` in the frame. |
| `errorView` (VStack id `diary.error`, button id `diary.retry`, prominent) | `ContentState(.failed(message:, retry: UiAction(diary.retry, identifier: "diary.retry", prominence: .prominent) { store.send(.diary(.retry)) }))`, same frame/padding, `.accessibilityIdentifier("diary.error")` |
| `sessionExpiredView` | `ContentState(kind: .empty(title: diary.sessionExpired.title, message: diary.error.sessionExpired, systemImage: "person.crop.circle.badge.exclamationmark", action: nil))` + `.accessibilityIdentifier("diary.sessionExpired")` |
| `noticeRow(refresh error)` | `Notice(message:, tone: .warning, messageIdentifier: "diary.refreshError")` followed by `.accessibilityElement(children: .contain)` and `.accessibilityIdentifier("diary.refreshError")`. Today the row is a `.contain` group even without a dismiss, and a `Notice` with no controls is only a bare `Label`, so the wrapper keeps that grouping |
| `noticeRow(mutation notice)` | The call-site example above, then `.accessibilityValue(notice.title)` |
| `noticeRow(latest error)` | `Notice(message:, tone: .error, messageIdentifier: "diary.latestError", dismiss: UiAction(diary.common.dismiss, identifier: "diary.latestError.dismiss") { same if/else sends })` |
| Delete `noticeRow` | — |
| Latest review sheet error (Label id `diary.latest.error`) | `Notice(message:, tone: .error, messageIdentifier: "diary.latest.error")` |
| Diary log row label (inside the Button id `diary.log.<id>`) | Replace only the label's `HStack` with `NutritionSummaryRow(title: log.title, subtitle: log.quantity?.described, trailing: caloriesText(log.calories), emphasizeTrailing: true)`, keeping `.frame(minHeight: 44)` and `.contentShape(Rectangle())` on it. The `Button`, `.buttonStyle(.plain)`, `.disabled`, `.accessibilityElement(children: .combine)` and identifier stay. |

`DiarySettings`:

| Site | Replace with |
| --- | --- |
| loading row helper (ids `settings.goals.loading`, `settings.slots.loading` on the row) | `ContentState(kind: .loading(message: settings.loading), placement: .row)` + the same `.accessibilityIdentifier(...)` |
| load-failure helper (message `Text` id `settings.goals.error`/`settings.slots.error`, bordered Retry `settings.goals.retry`/`settings.slots.retry`) | Keep the helper's `VStack(alignment: .leading)` and its Retry `Button` exactly. Replace only the red `Text` with `Notice(message:, tone: .error, font: .body, messageIdentifier: <same id>)` |
| red footnote helper (unsupported, validation, save error; ids on the Text) | `Notice(message:, tone: .error, messageIdentifier: <same id>)` |
| saved Labels `settings.goals.saved` / `settings.slots.saved` (green semibold footnote) | `Notice(message: settings.saved, tone: .success, font: .footnote.weight(.semibold), messageIdentifier: <same id>)` |
| in-button saving helper | Retain |

`FoodLogEntry`:

| Site | Replace with |
| --- | --- |
| `diary.editor.error` Label + separate Retry Button `diary.editor.retry` | Keep the Retry `Button` as it is. Replace the Label with `Notice(message:, tone: .error, messageIdentifier: "diary.editor.error")` |
| `diary.editor.sessionExpired` | `Notice(message:, tone: .error, systemImage: "person.crop.circle.badge.exclamationmark", messageIdentifier: "diary.editor.sessionExpired")` |
| `diary.editor.saved` / `diary.editor.deleted` | `Notice(message:, tone: .success, messageIdentifier: <same id>)` |
| `actionBar` busy row (`diary.editor.progress`, combined) | `PinnedActionBar { HStack(spacing: 10) { ProgressView(); Text(busyMessage)...; Spacer(minLength: 0) } }` + `.accessibilityElement(children: .combine)` + `.accessibilityIdentifier("diary.editor.progress")` applied to the `PinnedActionBar` |
| `actionBar` Save (`diary.editor.actions` container, `diary.editor.save` button) | `PinnedActionBar { saveButton }` + `.accessibilityElement(children: .contain)` + `.accessibilityIdentifier("diary.editor.actions")`. In `saveButton`, replace the label `Text` with `PinnedActionLabel(title: String(localized: "diary.editor.save"))`. Keep `save()`, `.disabled(!store.canSave)` and the identifier. Keep the `if store.isBusy ... else if store.canEdit, showsBottomSave` branching. Remove the `usesAccessibilityLayout` `VStack` only if it held nothing but `saveButton`. |
| toolbar Save fallback, delete button, Back | Retain |

### Step 3: Food and library screens

Files: `Page/Food/FoodSearch.swift`, `Page/Food/FoodShow.swift`,
`Component/FoodLogForm.swift`, `Component/FoodEditor.swift`,
`Page/CustomFood/CustomFoodShow.swift`, `Page/FoodLog/FoodLogCreateAdHoc.swift`,
`Page/Library.swift`, `Component/FoodAssistant.swift`.

`FoodSearch`:

| Site | Replace with |
| --- | --- |
| `searchLoading`-style centered loader (ids `search.loading`, `search.recents.loading`, `search.barcode.loading` on the region) | `ContentState(kind: .loading(message: search.loading))` + the same outer padding/frame + the same id |
| inline loader `search.loading.inline` (small spinner + footnote) | Retain (small inline status beside the field) |
| catalog error (region id `search.error`, prominent Retry `search.retry` → `.searchSubmitted`) | `ContentState(.failed(message:, retry: UiAction(search.retry, identifier: "search.retry", prominence: .prominent) { ... }))` + outer padding + `.accessibilityIdentifier("search.error")` |
| barcode error (region `search.error`, conditional prominent Retry `search.retry` → `.barcode(.retrySubmitted)`) | Same, with `retry: isRetryable ? UiAction(...) : nil` |
| recents error (secondary label + bordered Retry `search.recents.retry`) | `ContentState(.failed(message:, retry: UiAction(search.retry, identifier: "search.recents.retry", prominence: .bordered) { store.send(.history(.refreshRecents)) }))` |
| `search.empty` (magnifier + text) | `ContentState(kind: .empty(title: search.empty.noResults, message: nil, systemImage: "magnifyingglass", action: nil))` + `.accessibilityIdentifier("search.empty")` |
| barcode idle `ContentUnavailableView` (`search.barcode.idle`) | `ContentState(.empty(title: search.barcode.title, message: search.barcode.prompt, systemImage: <same>, action: nil))` + id |
| barcode not-found `ContentUnavailableView` + prominent Create (`search.barcode.notFound`, `search.barcode.create`) | `ContentState(.empty(..., action: UiAction(search.barcode.create, identifier: "search.barcode.create", prominence: .prominent) { ... }))` + `.accessibilityIdentifier("search.barcode.notFound")`. If today the Create button sits **outside** the `ContentUnavailableView`, keep it outside and pass `action: nil`. |
| quick-add success row (`search.quickAdd.added` on the **HStack**, × no id) | `Notice(message: <same copy>, tone: .success, dismiss: UiAction(search.common.dismiss) { store.send(.quickAddFeature(.dismissMessage)) })` + `.accessibilityIdentifier("search.quickAdd.added")` on the `Notice` |
| quick-add failure row (`search.quickAdd.error` on the HStack) | Same shape, `tone: .error`, `.accessibilityIdentifier("search.quickAdd.error")` |
| quick-add progress, `search.idle` prompt, `search.loggingContext` | Retain |

`FoodShow`:

| Site | Replace with |
| --- | --- |
| loading row (`foodDetail.loading` on the HStack) | `ContentState(kind: .loading(message: foodDetail.loading), placement: .row)` + id |
| failed `Section { Text(red); Button(foodDetail.retry) }` | Keep the `Section` and the Retry `Button` as is. Replace `Text(message).foregroundStyle(.red)` with `Notice(message: message, tone: .error, font: .body)` |
| `foodDetail.submit.error` red Text | `Notice(message:, tone: .error, font: .body, messageIdentifier: "foodDetail.submit.error")` |
| `foodDetail.submit.success` green Text | `Notice(message:, tone: .success, font: .body, messageIdentifier: "foodDetail.submit.success")` |
| Log button, live nutrition, last-used notice | Retain (Phase 4) |

`FoodLogForm`: the red validation caption → `Notice(message:, tone: .error,
font: .caption, messageIdentifier: <the identifier it uses today>)`. Read
how the host passes the identifier (`foodDetail.amount.error` /
`diary.editor.validation`) and keep exactly that mechanism. This one change
also affects FoodLogEntry and MealLog.

`FoodEditor`, `CustomFoodShow`, `FoodLogCreateAdHoc`, `Library`:

| Site | Replace with |
| --- | --- |
| loading rows (no ids, or `library.loading` on the row) | `ContentState(kind: .loading(message: <key>), placement: .row)` + the existing id, if there is one |
| load failure `Text(red)` + Retry button | Keep the Retry `Button` (and its id `foodDetail.retry` in Library, none elsewhere). Replace the red `Text` with `Notice(message:, tone: .error, font: .body)`. Keep `library.adHoc.error` on whatever element carries it today |
| `library.editor.error`, `library.adHoc.formError` (red Text with id) | `Notice(message:, tone: .error, font: .body, messageIdentifier: <same id>)` |
| `library.detail.delete.error` red Text + `Dismiss` text button (no id) | Keep the Dismiss `Button` as is. Replace the red Text with `Notice(message:, tone: .error, font: .body, messageIdentifier: "library.detail.delete.error")` |
| Library `refreshError` orange Text | `Notice(message:, tone: .warning, font: .body)` |
| AdHoc saved-food log failure: orange Text + Retry (`library.adHoc.retry`) | Keep the Retry `Button`. Replace the orange Text with `Notice(message:, tone: .warning, font: .body)` |
| `library.editor.saved`, `library.adHoc.savedFood`, `library.adHoc.logged` plain Text | Retain (plain confirmation text with the id) |
| `library.empty`, `library.search.empty` | Retain |
| FoodEditor Save, AdHoc Review | Retain (Phase 6) |

`FoodAssistant`:

| Site | Replace with |
| --- | --- |
| status loading (`assistant.status.loading`, full-frame) | `ContentState(kind: .loading(message: assistant.status.loading))` keeping the same outer frame/padding and id |
| status failed (`assistant.status.failed`, headline + secondary + bordered Retry `assistant.status.retry`) | Retain (it has a separate heading) |
| status disabled (`assistant.status.disabled`) | Retain (custom left-aligned explanation) |
| request error box (`assistant.error`, `assistant.retry`) | Retain the `GroupBox` and its title. Replace only the secondary message `Text` with `Notice(message:, tone: .error)` |
| composer error (`assistant.composer.error`, red caption) | `Notice(message:, tone: .error, font: .caption, messageIdentifier: "assistant.composer.error")` |

### Step 4: Meal screens

Files: `Page/Meal/MealList.swift`, `Page/Meal/MealShow.swift`,
`Component/Meal/MealForm.swift`.

| Site | Replace with |
| --- | --- |
| MealList / MealShow / MealForm body loader `ProgressView(String(localized: key))` | `ContentState(kind: .loading(message: String(localized: key)))`, keeping the same outer frame. It is already a labeled, centered `ProgressView` |
| MealForm failure (`meals.editor.error` Label, prominent Retry `meals.editor.retry` → `.reload`) | `ContentState(.failed(message:, retry: UiAction(meals.editor.retry, identifier: "meals.editor.retry", prominence: .prominent) { store.send(.reload) }), messageIdentifier: "meals.editor.error")`, inside the same `ScrollView` and frame. Check where `meals.editor.error` sits today: on the Label → `messageIdentifier`; on the container → `.accessibilityIdentifier` on the `ContentState` |
| MealShow failure (`meals.detail.error`, prominent Retry `meals.detail.retry`) | Same pattern. Keep the missing-components message selection, the snapshot footer and the delete section exactly |
| MealList failure (`meals.list.error`, prominent Retry `meals.list.retry`, secondary Add → `.createMeal` with no id, disabled as today) | `ContentState(.failed(...))` for the message + Retry. Keep the Add `Button` right after it in the same container, with the same style and `.disabled` |
| MealList empty `ContentUnavailableView` (`meals.list.empty`) + prominent Add (`meals.list.empty.add`, `.disabled(isQuickAddInFlight)`) | `ContentState(kind: .empty(title:, message:, systemImage: "fork.knife", action: UiAction(meals.list.add, identifier: "meals.list.empty.add", prominence: .prominent, isDisabled: <same condition>) { store.send(.createMeal) }))` + `.accessibilityIdentifier("meals.list.empty")`. Leave the toolbar Add (`meals.list.add`) alone |
| MealList quick-add message (`meals.list.quickAdd.message` on the HStack, × no id) | `Notice(message:, tone: <.success for .added, .error for .failed>, dismiss: UiAction(meals.common.dismiss) { store.send(.dismissQuickAddMessage) })` + `.accessibilityIdentifier("meals.list.quickAdd.message")`. If the view can't tell `.added` from `.failed` without a reducer change, use `.info` for both and report it |
| MealList transient error (`meals.list.refreshError` on the HStack, Retry no id → `.refresh`) | `Notice(message:, tone: .error, action: UiAction(meals.list.retry, prominence: .borderless) { store.send(.refresh) })` + `.accessibilityIdentifier("meals.list.refreshError")` |
| MealList degraded badge (`meals.list.missing.<id>`, orange caption Label) | `Notice(message: meals.list.missing, tone: .warning, systemImage: "exclamationmark.triangle.fill", font: .caption, messageIdentifier: "meals.list.missing.\(meal.id)")` |
| MealList refresh overlay | Retain |
| MealShow component row | `NutritionSummaryRow(title: name, subtitle: quantity ?? unknownQuantity, trailing: kcal, alignment: .top) { if component.missing { Notice(message: meals.detail.missingBadge, tone: .warning, systemImage: "exclamationmark.triangle.fill", font: .caption) } }`. Keep the row's `.accessibilityElement(children: .combine)`, id and explicit `.accessibilityLabel` exactly (the explicit label overrides the combined children, so the badge and the unknown-quantity text stay out of it) |
| MealShow missing-components warning (`meals.detail.missing`), delete error (`meals.detail.delete.error`) | `Notice(message:, tone: .error, messageIdentifier: <same id>)` |
| MealShow open-log bar (`meals.detail.openLog`) | Keep the `if` predicate. `PinnedActionBar { Button { ... } label: { PinnedActionLabel(title: meals.detail.log) } .buttonStyle(.borderedProminent).disabled(...).accessibilityIdentifier("meals.detail.openLog") }` |
| MealLog bar (`meals.detail.log`) | `PinnedActionBar { Button { focusedField = nil; store.send(.logMeal) } label: { PinnedActionLabel(title: meals.detail.log, isBusy: store.isLogging) } ... }` keeping the disabled condition and id |
| MealLog load failure (red Label + Retry → `.retryLoad`) | Keep the Retry `Button`. Replace the Label with `Notice(message:, tone: .error)` |
| MealLog `meals.detail.log.error` | `Notice(message:, tone: .error, messageIdentifier: "meals.detail.log.error")` |
| MealLog preview loading / failure / nutrition table | Retain (the table is tested leaf-by-leaf) |
| MealLog fallback notice (`info.circle` Label) | `Notice(message:, tone: .info)` |
| MealForm ingredient result label (Button id `meals.editor.component.<row>.result.<product>`) | Replace only the label's `HStack` with `NutritionSummaryRow(title: product.name, subtitle: brand (if non-empty), trailing: kcal)`, keeping `.contentShape(Rectangle())` and `.padding(.vertical, 6)` |
| MealForm `row.isResolvingName` and `row.searchState == .loading` small spinners | `ContentState(kind: .loading(message:), placement: .row)` with `.font(.footnote)` and `.controlSize(.small)` applied at the call site |
| MealForm `meals.editor.component.<id>.missing`, search failed (red footnote Labels) | `Notice(message:, tone: .error, messageIdentifier: <same id or nil>)` |
| MealForm `errorBar` (`meals.editor.message`) | `if let message = store.displayErrorMessage { PinnedActionBar { Notice(message:, tone: .error, messageIdentifier: "meals.editor.message") } }`. With no message, the inset is empty, as today |
| MealForm search empty, total helper, unit fallback, toolbar Save | Retain |

### Step 5: Settings, nutrition and auth

Files: `Page/Settings/SettingsApiKeys.swift`, `Page/NutritionDetails.swift`,
`Page/Users/UsersLogin.swift`.

| Site | Replace with |
| --- | --- |
| API keys `.idle` and `.loading` rows (identical, `settings.apiKeys.loading`) | One `case .idle, .loading:` in the **view** switch only → `ContentState(kind: .loading(message: apiKeys.loading), placement: .row)` + id |
| `settings.apiKeys.refreshing` | `ContentState(kind: .loading(message: apiKeys.refreshing), placement: .row)` with `.font(.footnote)` + id |
| list failure (Text id `settings.apiKeys.error`, separate Retry `settings.apiKeys.retry`) | Keep the Retry `Button`. Replace the Text with `Notice(message:, tone: .error, font: .body, messageIdentifier: "settings.apiKeys.error")` |
| empty `ContentUnavailableView` (`settings.apiKeys.empty`) | `ContentState(.empty(...))` + id |
| red footnotes `settings.apiKeys.notice`, `.revoke.error`, `.create.nameError`, `.create.error`, `.create.uncertain.refreshError`, `.secret.copyError` | `Notice(message:, tone: .error, messageIdentifier: <same id>)` |
| `settings.apiKeys.limit` (orange footnote Label) | `Notice(message:, tone: .warning, systemImage: <same symbol>, messageIdentifier: "settings.apiKeys.limit")` |
| `settings.apiKeys.secret.warning` (orange semibold subheadline Label) | `Notice(message:, tone: .warning, systemImage: <same symbol>, font: .subheadline.weight(.semibold), messageIdentifier: "settings.apiKeys.secret.warning")` |
| `settings.apiKeys.secret.copied` (green semibold footnote Label) | `Notice(message:, tone: .success, font: .footnote.weight(.semibold), messageIdentifier: "settings.apiKeys.secret.copied")` |
| expired badge (red semibold caption) | `Notice(message:, tone: .error, systemImage: <same symbol>, font: .caption.weight(.semibold))` |
| `createSubmitBar` (`settings.apiKeys.create.submitBottom`) | `PinnedActionBar { Button { isNameFocused = false; store.send(.submitCreate) } label: { PinnedActionLabel(title: <submitting ? submitting : submit>, isBusy: store.createState == .submitting) } .buttonStyle(.borderedProminent).frame(maxWidth: .infinity).disabled(...).accessibilityIdentifier("settings.apiKeys.create.submitBottom") }`. Keep the overlay and modifier order around the form. Don't add an alias for the stale `.create.submit` test selector |
| uncertain-create block, storage notes, revoking row, secret Done | Retain |
| Nutrition loading (`nutrition.loading`) | `ContentState(kind: .loading(message: NutritionDetailsCopy.loading))` with the same 48-pt padding and id |
| Nutrition failure (`nutrition.error` region, prominent `nutrition.retry`) | `ContentState(.failed(..., retry: UiAction(nutrition.retry, identifier: "nutrition.retry", prominence: .prominent) { ... }))`, keeping the id on the same element as today. The large icon above becomes the primitive's inline icon |
| Nutrition session expired | `ContentState(.empty(...))` + `nutrition.sessionExpired` |
| `auth.login.error` (red Text in the footer) | `Notice(message:, tone: .error, messageIdentifier: "auth.login.error")` |
| `NutritionDetailsReport`, AuthRestoreFailure, AdminUnsupported, SessionStatus, CalCoApp config error | Retain |

### Step 6: Regression guard and docs

- Add `frontend-ios/scripts/test_design_system.py` (rules in the test plan
  below).
- Update `docs/ios-overhaul-plan.md`: mark Phase 3 done, record the deferrals
  (MacroSummary and toast → Phase 4, skeleton → Phase 5, editor pinning →
  Phase 4/6), and record verification against the tested revision.

## Test plan

The full analysis is in `/private/tmp/calco-orch/p3/test-plan.md`. It was
written against the first draft, so where it mentions `MacroPalette`,
`MacroSummary` or FoodShow pinning, this section wins.

### No new Swift unit tests

The primitives hold no domain logic. Tone-to-icon tables, clamping and
optional-identifier forwarding are presentation details that fall below the
`docs/testing.md` bar. Hosted unit tests render `Color.clear`, so rendering and
accessibility are covered by the UI journeys and the manual pass. All 221
existing tests must stay green.

### Source audit: `frontend-ios/scripts/test_design_system.py` (step 6)

Stdlib `unittest` only, modelled on `scripts/test_localization.py`. Strip
block and line comments first, keeping newlines so line numbers stay right.
"Hosts" means the `*.swift` files under `App/`, `Component/`, `Page/` and
`View/`. Each rule is its own test method, and failures list
`path:line: token`.

1. `test_empty_states_use_content_state`: `\bContentUnavailableView\b`
   does not appear in hosts.
2. `test_retired_helpers_stay_deleted`: `\bBriefCapsuleProgressStyle\b`
   and `\bnoticeRow\s*\(` do not appear in hosts or `Ui/`, and
   `Component/BarcodeScan.swift` doesn't contain `struct Content`.
3. `test_status_colours_come_from_notice`: in hosts, the count of
   `\.foreground(?:Style|Color)\(\s*(?:Color)?\.(?:red|green|orange)\s*\)`
   per file must not exceed the allowlist `STATUS_COLOUR_ALLOWLIST: dict[str, int]`.
   Every entry has a comment with its reason (destructive delete label,
   uncertain-create heading, and so on). A file not in the allowlist allows 0.
   An entry whose count is higher than the actual count also fails, so the
   allowlist can't go stale. Step 6 fills it from the real post-migration
   sources, and the orchestrator reviews each entry.
4. `test_ui_primitives_are_reused`: for each of `ContentState`, `Notice`,
   `PinnedActionBar`, `PinnedActionLabel`, `NutritionSummaryRow` and
   `UiAction`, the pattern `\bNAME\s*\(` appears in at least **2 distinct
   host files**. `MacroBarStyle` needs at least 2 call sites (it has one host
   file, `DiaryDay`). Every `Ui/*.swift` file must be listed here, so a new
   primitive with no users fails.
5. `test_ui_is_generic`: no `Ui/*.swift` contains `String(localized`,
   `import ComposableArchitecture`, `StoreOf` or `DiaryMacroKind`.
6. `test_ui_group_is_app_only`: in `project.pbxproj`, exactly one
   `PBXFileSystemSynchronizedRootGroup` has `path = Ui;`. Its 24-hex ID appears
   in the main group's `children`, in the `CalCo` target's
   `fileSystemSynchronizedGroups`, and in neither `CalCoTests` nor
   `CalCoUITests`.

**Mutation checks** (run by the orchestrator on a scratch copy and then
discarded): add `ContentUnavailableView` to `FoodSearch`; reinsert
`BriefCapsuleProgressStyle`; add `Text("x").foregroundStyle(.red)` to a
non-allowlisted file and one more to an allowlisted file; delete
`NutritionSummaryRow` from two of its three hosts; add an unused
`Ui/Probe.swift`; add `String(localized: "x")` to a `Ui` file; drop `Ui` from
the CalCo target list; add `Ui` to `CalCoTests`. Each must fail exactly the
intended test.

### UI gates per step (orchestrator; run one at a time)

`P=CalCoUITests/CalCoCriticalJourneysUITests`

- **Step 1**, ios:mini: `testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt`,
  `testNativeDiaryLatestBreakfastSubmitHoldsThenCommitsExactBatch`.
- **Step 2**, ios:mini: `testNativeDiaryLatestBreakfastFailOnceThenExplicitRetryCommits`,
  `testNativeDiarySettingsGoalWritebackUpdatesTodayWithoutFetch`,
  `testNativeDiarySettingsPreferencesWritebackKeepsHistoryAndHidesEmptyTodaySections`,
  `testNativeDiaryEditorSaveFreshQuickAddedRowAppliesOnce`,
  `testNativeDiaryEditorDeleteHistoricalRowAppliesOnce`. ipados:mini:
  `testNativeDiaryEditorSaveFreshQuickAddedRowAppliesOnce`.
- **Step 3**, ios:mini: `testFoodDetailExplicitLogFromHistoricalDiaryWritesOnceAndRefreshes`,
  `testSearchBarcodeNutritionAndRecentsJourney`,
  `testLibraryManualAndAssistantCreationRequireExplicitConfirm`,
  `testLibraryCustomFoodEditDeleteMetadataOnly`,
  `testNativeDiaryAddFoodQuickAddReturnsToHistoricalDayWithOneWriteAndRead`.
  ipados:mini: `testNativeDiaryLibraryMetadataSaveDoesNotRefreshOrMutateDiary`.
- **Step 4**, ios:mini: `testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce`,
  `testMealsRecipeCreateIngredientEditDeleteMetadataOnly`,
  `testLibraryMealsSegmentHasNoBackAndKeepsState`. ipados:mini:
  `testNativeDiaryMealsMutationRefreshesHistoricalOwnerExactlyOnce`,
  `testFocusedMealsEditMenuClearBothKeyboardTypes`.
- **Step 5**, ios:mini: `testAPIKeySecretSceneAndDiscardGuards`,
  `testDiaryHistoricalNutritionDetailsReportOpensAndReturnsWithExactHistory`,
  `testNativeDiaryLatestBreakfastRead401ThenRealRelogin`. ipados:mini:
  `testAPIKeySecretSceneAndDiscardGuards`.
- **Final**: `just test-frontend-ios-ui-all` (21/21 per family).

The positive `diary.mutationNotice` contract (one static text, plus a parent
`otherElements` whose value is the title) is covered by the two editor
journeys in step 2. The exact `diary.latest.error` static text is covered by
the fail-once Latest journey.

### Manual pass (orchestrator)

Follow section 4 of the test-plan file. Use the fixture on a separate port
(`--port 3940`) and its QA hooks (`log_post: fail_once`, `fail_batch_once`,
held `logs-get`) to produce failures, on iPhone 13 mini and iPad mini, in light
and dark mode and at AX3. Don't take screenshots of credentials, the Save
Password prompt or the API-key secret. Any state that can't be produced is
recorded as not run, with the reason.

## Verification (orchestrator)

After each step: the reviewer's findings are fixed, the build and unit tests
are green with 0 warnings, and the step's UI gate passes on `ios:mini` (and
`ipados:mini` for steps 2, 4 and 5, which touch pinned bars).

After step 6, on the final revision:

1. Clean Debug build with 0 warnings from app sources.
2. Unit tests pass (221 or more).
3. Script tests, SwiftFormat lint and SwiftLint strict pass.
4. `just test-frontend-ios-ui-all` passes 21/21 per family.
5. Manual simulator pass, with screenshots in `/private/tmp/calco-orch/p3/screens/`.
6. `grep` confirms no `BriefCapsuleProgressStyle`, `noticeRow` or
   `BarcodeScan.Content`, and that `ContentUnavailableView` appears only in `Ui/`.
