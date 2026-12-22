# CalCo native client (`frontend-ios`)

Native SwiftUI client for CalCo targeting **iOS 26 and iPadOS 26**. The app uses
Apple frameworks and Swift Package dependencies pinned in
`CalCo.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.
Architecture is The Composable Architecture (`swift-composable-architecture`,
exact, audited in `scripts/dev_simulator.py` `AUDITED_PINS`).

## Requirements

- macOS with **Xcode 27.2** at `/Applications/Xcode.app`.
- Force that Xcode for command-line builds:
  `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`; do not rely on
  global `xcode-select`.
- Minimum deployment target is 26.0. iPadOS is built by the iOS target
  (`TARGETED_DEVICE_FAMILY = 1,2`).
- Use a clean Apple toolchain environment for direct Xcode commands; inherited
  Nix `CC`, `LD`, or `SDKROOT` can break `xcodebuild`.
- The `CalCoWidget` Home Screen widget extension shares an App Group with the
  app (`CALCO_APP_GROUP`: `group.dev.calco.CalCo`; `Test` uses
  `group.dev.calco.CalCo.Test`). The app target depends on and embeds it, and
  automatic signing covers it with the app. Both targets set
  `DEVELOPMENT_TEAM` so automatic signing registers the group on each App ID.
  Sideloaders such as GatePass re-register the group as
  `group.dev.calco.CalCo.<TEAM>` (or `.<TEAM>.<n>`); `AppGroupResolver` reads
  each bundle's `embedded.mobileprovision` at runtime so app and widget agree.

Open the project:

```bash
open -a /Applications/Xcode.app frontend-ios/CalCo.xcodeproj
```

## Development commands (`just`)

Run from the repository root inside `nix develop`.

| Recipe | What it does |
| :--- | :--- |
| `just dev-frontend-ios LABEL` | Build Debug `CalCo` and launch on the chosen iPhone simulator |
| `just dev-frontend-ipados LABEL` | Same on the chosen iPad simulator |
| `just build-frontend-ios-ipa` | Build the signed Release `.ipa` for real devices |
| `just test-frontend-ios` | Run the unit suite on the iPhone simulator, formatted by `xcbeautify` |
| `just test-frontend-ios-ui ios:mini --only-testing CalCoUITests/CalCoCriticalJourneysUITests/testSettingsRootDrillDownsAndSignOutConfirmation` | Run one relevant UI journey on one simulator |
| `just test-frontend-ios-ui-all --only-testing CalCoUITests/CalCoCriticalJourneysUITests/testSettingsRootDrillDownsAndSignOutConfirmation` | Run the selected journey on both families when phone and tablet coverage is needed |
| `just format-frontend-ios` | Format native Swift sources, including tests |
| `just check-frontend-ios-format` | Check Swift formatting without changing files |
| `just check-frontend-ios-lint` | SwiftLint with configured rules (not part of `just check`) |
| `just scan-frontend-ios-unused` | Advisory Outskirts unused-code audit; builds test bundles, does not run them |

Formatting uses SwiftFormat from the pinned Nix shell with `.swiftformat`
(Swift 6.4, 120-char width, excludes `frontend-ios/build`). Lint uses SwiftLint
from the pinned Nix shell with `.swiftlint.yml`. `just check` includes native
format checking, not Xcode builds, native tests, or SwiftLint.

## Build and test commands (iOS)

Run from the repository root.

```bash
# Debug build for iOS Simulator (backend: http://localhost:3001)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project frontend-ios/CalCo.xcodeproj -scheme CalCo \
  -configuration Debug -destination 'generic/platform=iOS Simulator' build

# E2E / Test build (isolated backend: http://127.0.0.1:3002)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project frontend-ios/CalCo.xcodeproj -scheme CalCo-E2E \
  -configuration Test -destination 'generic/platform=iOS Simulator' build

# Unit tests (derived data: frontend-ios/build/unit-tests)
just test-frontend-ios
just test-frontend-ios --only-testing MealsTests   # one suite; repeatable
just test-frontend-ios ipados:air                  # on the iPad simulator
```

`just test-frontend-ios` applies the package macro audit policy below and exits
with `xcodebuild`'s status. Pass `--raw` for unformatted output or `--dry-run`
to print the command.

If an incremental build has signing/linker issues or stale package intermediates,
retry with a fresh `-derivedDataPath` and keep old outputs until the clean build
passes. Keep unit-test outputs separate from app-only dev builds.

### Build an installable IPA

```bash
just build-frontend-ios-ipa
```

This archives the shared `CalCo` scheme in `Release` for `generic/platform=iOS`,
signs it automatically with the Crocodile Pie personal team (`CR2269QVDK`), and
writes `frontend-ios/build/ipa/CalCo.ipa` and `CalCo.xcarchive`. There is no
unsigned build mode; the team is fixed in `scripts/build_ipa.py` (`TEAM`).

The default export method is `debugging` for a development-signed app. Use
`--export-method release-testing` for ad-hoc/registered-device distribution, or
`app-store-connect` for the App Store; supported methods depend on the archive
and account type.

Signed builds use automatic signing and `xcodebuild -exportArchive`, so the
Xcode account must be able to create or download the provisioning profile. iOS
apps are packaged as `.ipa`; `.ipk` is not an iOS app format. Use `--dry-run`
(or `CALCO_IOS_IPA_DRY_RUN=1`) to inspect the archive and export commands
without running them.

## Package macro audit policy

TCA/transitive dependencies include Swift macros. Command-line builds may need
`-skipMacroValidation`, but only with the audited lockfile policy:

- `scripts/dev_simulator.py` audits `Package.resolved` as canonical v3 and
  checks exact `AUDITED_PINS` (identity, kind, location, version, 40-hex
  revision, format/origin hash, no duplicates).
- Pass `-skipMacroValidation` **only** together with
  `-onlyUsePackageVersionsFromResolvedFile` in the same invocation.
- A changed/missing/malformed pin or envelope leaves macro validation enabled;
  review and update `AUDITED_PINS` in the same reviewed change.
- Never pass `-skipMacroValidation` alone, and never skip validation for an
  unaudited or unreviewed graph. Leave both flags out and let Xcode validate or
  approve in IDE.

Audited direct build example:

```bash
PYTHONPATH=frontend-ios/scripts python3 -c \
  'import dev_simulator; raise SystemExit(0 if dev_simulator.audited_pins_match() else 1)' &&
  /usr/bin/env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer /usr/bin/xcodebuild \
    -project frontend-ios/CalCo.xcodeproj -scheme CalCo \
    -configuration Debug -destination 'generic/platform=iOS Simulator' \
    -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation build
```

## API base URL configuration

`CALCO_API_BASE_URL` is a per-configuration build setting baked into Info.plist
as `CALCOAPIBaseURL`. Runtime override: `CALCO_API_BASE_URL` env var wins over
the baked value.

| Configuration | Default | ATS |
| :--- | :--- | :--- |
| `Debug` | `http://localhost:3001` | HTTP allowed only for `localhost`/`127.0.0.1` |
| `Test` | `http://127.0.0.1:3002` | Same localhost-only exception |
| `Release` | empty by default (user enters HTTPS URL) | HTTPS only; no ATS exception |

Release must be HTTPS. Do not add an ATS exception for plain HTTP. The login
screen has an editable Server field; edits are saved as preference, normalized
for requests, and prefilled on relaunch. Bare hosts default to HTTPS; localhost
`127.0.0.1`/`::1` default to HTTP. Session cookies use the shared URLSession
cookie store; API key secrets are in-memory only and must never be written to
source/config/logs/screenshots.

### Simulator vs. real device

- **Simulator:** `localhost` is the Mac running Xcode, so `http://localhost:3001`
  reaches `just dev-backend` (bound to `0.0.0.0:3001`). The `Test` configuration
  reaches the isolated E2E backend at `http://127.0.0.1:3002`.
- **Real iPhone/iPad:** `localhost` is the device itself. Use the Mac's LAN
  address (e.g. `http://192.168.1.20:3001`) on the same network, with the port
  allowed by the Mac's firewall. The ATS exception is deliberately narrow: add
  that specific LAN IP to `NSExceptionDomains` in `Config/Info-Debug.plist` (or
  `Info-Test.plist`) for device testing only, and never carry it into Release.
- A runtime `CALCO_API_BASE_URL` override changes the requested URL but not
  ATS; host exceptions always come from the active Info.plist.

## Source layout

Source discovery is automatic via Xcode synchronized folders: add `.swift`
files under the folders below without editing `project.pbxproj`. Do not add a
second `@main`; keep the app entry point in `App/CalCoApp.swift`.

| Path | Contents |
| :--- | :--- |
| `App/` | App entry, session/navigation composition, including `PaneLayout` (`stack`/`sidebar`/`twoPane`) |
| `Api/`, `Data/`, `Store/` | Network, models, service adapters |
| `Page/` | SwiftUI screens, with their reducer in the same file when needed |
| `Component/` | Stateful child reducers/forms |
| `View/` | Shared domain presentation |
| `Ui/` | Generic design primitives: `ContentState`, `Notice`, `PinnedActionBar`/`PinnedActionLabel`, `MacroBarStyle`, `MacroSummary`, `NutritionSummaryRow`, `Sidebar.swift` (`SidebarSplit`, `sidebarListStyle`/`sidebarSelection`), `TwoPane.swift` (`TwoPane`), `AdaptiveWidth.swift` (`adaptiveContentWidth` via content margins, `centeredContentWidth` for non-scrolling status content), and the shared `UiAction` button model |
| `Lib/` | Formatting, coding, platform utilities |
| `Shared/` | Pure models/layout shared by app and widget (`WidgetDaySummary`, `WidgetDayLayout`, `MacroPalette`, `WidgetSummaryStore`) |
| `Widget/` | `CalCoWidget` extension: bundle, `systemSmall`/`systemMedium` widget, provider and day-summary UI |
| `Resources/` | `Localizable.xcstrings`, `Assets.xcassets` |
| `Tests/` | Unit tests (`CalCoTests`) |
| `UITests/` | Black-box UI tests (`CalCoUITests`, `CalCo-E2E` scheme only) |
| `Config/` | xcconfigs and Info.plists |

Conventions: match web domain vocabulary and folder responsibilities. Keep a
page's TCA reducer and `Content` view in one file when a reducer is needed.
No `Feature`/`View` suffixes on app-owned types; keep Swift source basenames
unique within a target.

Settings is a root list of Daily Goals, Meal Slots and API Keys drill-downs,
server information and confirmed Sign out. Goals and slots load independently.
Each editor has one toolbar Save and a guarded Back with discard confirmation.
Library Foods and Meals are searchable and confirm swipe Delete; Meals also
offers swipe Edit. Custom-food edit pushes from detail; Manually and Using AI
creation are pages in Library (pushed on iPhone, in the detail pane on
iPad). Ad-hoc logging from Diary/Search stays a sheet. The assistant
custom-food review is titled "Review Custom Food", and its
composer stays above the keyboard. Ad-hoc Review is pinned above the keyboard.
Search's toolbar plus menu offers Manually and Using AI for ad-hoc logs in
every scope; ad-hoc logs can optionally be saved to My Foods.

## Tests

### Unit tests

`Tests/` is a synchronized folder for `CalCoTests` (Swift Testing, hosted). Most
tests use `@testable import CalCo`; no network or database required. Keep
unit-test derived data separate from app-only builds.

Tests run in parallel in one process, so:

- Suites that use `TestStore` or `@Dependency` take
  `@Suite(.isolatedDependencies)` (`Tests/DependencyIsolation.swift`).
- Suites that stub a static `URLProtocol` handler are also `.serialized`.
- Use `try #require(...)`, not `!`: a crash takes down the host app and every
  test still running.

Select one test with its parentheses, quoted for the shell:
`'-only-testing:CalCoTests/NoticeTests/statusTonesUseTheStatusTokens()'`.

### UI tests (`CalCo-E2E`)

`UITests/` is a black-box target wired only into the shared `CalCo-E2E` scheme.
The app under test is `dev.calco.CalCo.Test` with default backend
`http://127.0.0.1:3002`. A runner may inject loopback-only `CALCO_E2E_BASE_URL`
(localhost/127.0.0.1/::1, no userinfo/query/fragment); non-loopback URLs are
rejected before launch.

The supported device labels are `ios:mini` (iPhone 13 mini) and `ipados:air`
(iPad Air 11-inch M4). Run only focused journeys, selecting individual methods
with `--only-testing` as below; never run the full UI suite or select a whole
target or class. Repeat selectors for multiple relevant journeys. Use one
simulator by default, and both families only when the change needs phone and
tablet coverage. The default uses one worker per device and does not create clones.
An explicit `--shards-per-device N` splits each requested device family
across N simulators (default 1), balancing the selected tests longest-first
using `scripts/ui_test_timings.json`. Each shard gets a distinct fixture port,
Derived Data directory, `.xcresult`, and test selector; the runner passes
`CALCO_FIXTURE_PORT` via `TEST_RUNNER_CALCO_FIXTURE_PORT` (default 3932).
Additional same-model simulators are created once with names such as
`CalCo UI ios-mini 2` and reused by UDID on later runs. Use `--delete-clones`
to explicitly remove runner-owned simulators after a run. The `CalCo UI `
prefix is reserved for runner shards; cleanup only removes canonical names
`CalCo UI {target}-{label} {shard}` with shard numbers of 2 or greater. Do not
use the reserved prefix for personal simulators.
Test builds reuse `frontend-ios/build/ui-tests`; use `--clean` to remove only
that cache. Runs share an exclusive build lock; a waiting run reports the lock
and Ctrl-C cancels the wait. Device workers within one run stay parallel. Extra
xcodebuild test selectors are forwarded, for example:

```bash
just test-frontend-ios-ui ios:mini --only-testing CalCoUITests/CalCoCriticalJourneysUITests/testNativeFirstLoginShowsDiaryAndDismissesSavePasswordPrompt
```

The screenshot tours in `CalCoVisualCaptureUITests` run only when named. The
runner then sets `CALCO_VISUAL_QA=1`; screenshots are attachments in the
`.xcresult`:

```bash
just test-frontend-ios-ui ios:mini --only-testing CalCoUITests/CalCoVisualCaptureUITests/testLargestTextTour
```

Build for testing:

```bash
DERIVED="${TMPDIR%/}/calco-e2e-derived"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project frontend-ios/CalCo.xcodeproj -scheme CalCo-E2E \
  -configuration Test -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$DERIVED" build-for-testing
```

Default smoke (no credentials):

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project frontend-ios/CalCo.xcodeproj -scheme CalCo-E2E \
  -configuration Test -destination 'platform=iOS Simulator,name=iPhone 13 mini' \
  -derivedDataPath "$DERIVED" \
  -only-testing:CalCoUITests/CalCoSmokeUITests/testLaunchShowsLoginOrDiary \
  test-without-building
```

The smoke test accepts only sign-in form or loaded diary; error/expired/loading
states fail.

### Credentialed E2E essentials

Credentialed runs require iOS Simulator, a seeded normal user, and the fixture
food on the isolated backend. Credentials must never be committed, placed in a
scheme, or placed in xcconfig.

- Keep a private JSON file outside the repo (`{"username":"...","password":"..."}`).
- Copy the built xctestrun into a private `0700` dir (`0600` file), symlink
  `Test-iphonesimulator`, and inject `CALCO_E2E_CREDENTIALS_JSON` only into the
  `CalCoUITests` runner environment via `plistlib`. Do not add it to scheme or
  `UITargetAppEnvironmentVariables`.
- Password entry uses the simulator shared pasteboard and Cmd+V; it never calls
  `typeText`. The test verifies the secure field changed and is masked, clears
  pasteboard on every exit path, and skips if any step cannot be verified. The
  "Save Password?" sheet is dismissed with Not Now.

See [Native Design](../docs/ios-design.md) and [QA runbook](../docs/qa-runbook.md).
