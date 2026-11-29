# Native unused-code cleanup — 2026-11-29

Follow-up to the [initial audit](native-unused-code-audit-2026-11-29.md).
The initial audit remains historical; the generated `build/outskirts/findings.*`
files now describe the cleaned candidate.

## Outcome

The conservative cleanup reduces Outskirts findings from **563 to 364**:

| Finding | Before | After |
| --- | ---: | ---: |
| Redundant public accessibility | 308 | 222 |
| Unused Swift declarations | 134 | 25 |
| Unused localization keys | 93 | 93 |
| Used only by tests | 19 | 19 |
| Assigned but never read | 9 | 5 |
| **Total** | **563** | **364** |

Net Swift reduction: **1,209 lines** (119 added, 1,328 removed). Counts include
members disappearing with unused parent declarations and access-scope changes;
they are not a count of independently fixed bugs.

## What changed

- Removed unused ad-hoc API wrappers/request models and daily-summary models.
  Active typed submission transport and its wire encoding remain unchanged.
- Removed unused bootstrap/no-argument logout, log-create and log-read wrappers.
  Live cookie-aware logout and current API routes remain intact.
- Removed unused navigation transitions/layout scaffolding and the obsolete
  `FoodSearchResults` / `SearchLoadState` cluster.
- Removed unused explicit DTO constructors, keeping decoding/encoding logic,
  coding keys, stored payload fields, and constructors actually used by tests.
- Removed unused nutrition helpers, assistant projection/decoding conveniences,
  and diary client factories. The production guarded clients remain intact.
- Removed the obsolete Library test doubles and unused test helpers, but **no
  native unit-test methods**.
- Removed the unused `APIKeyClient.now`, `MealsClient.timezoneIdentifier`,
  `AssistantMultipartBody.conversationJSON`, and `SearchResultRow.isSelected`
  storage, including the now-unused injection/call-site arguments.
- Made app-only service adapters and shared presentation types internal instead
  of public. Public protocol contracts and reducer APIs remain available.

No dependency pins, project membership, localization keys, accessibility
identifiers, backend behavior, migration history, or global Xcode settings changed.
The pre-existing web version-file change is untouched.

## What remains

This is not a zero-warning baseline, and no suppressions were added:

- **222 access-scope suggestions:** remaining models, helpers and interfaces.
  Narrowing these requires checking their surrounding public signatures and
  protocol conformances; it is not dead-code deletion.
- **93 localization candidates:** preserved, including dynamically supplied keys
  and bundle-related names. The scanner still warns about dynamic keys in the
  food editor and a test helper.
- **19 test-only declarations:** retained test seams, fixtures, and navigation/
  journal helpers. No tests were deleted just to make production look reachable.
- **5 write-only fields:** session-authority retention, mutation generation, and
  three UI-harness fields. Lifetime/security/harness behavior needs a separate
  decision rather than blind removal.
- **25 unused Swift items:** remaining legacy protocol requirements/defaults,
  session reset registration, delegate/navigation cases, small convenience
  helpers, and test-harness declarations. These were not auto-deleted merely
  because they are reported; the full current report lists every location.

## Verification

- SwiftFormat applied; SwiftLint: **0 violations**.
- Python helper/localization tests: **47/47 passed**.
- iOS Simulator and native macOS `CalCo-E2E` / `Test` builds: **passed**.
- Fresh merged Outskirts scan: **passed** index freshness and coverage checks,
  **364 findings**.
- Retained native unit suites: **225/225 passed on each platform**, 0 failures,
  0 skips. iOS destination: pinned iPhone 13 mini
  `18DD023D-9987-4B6C-9370-FF39B66325C0`; macOS: native arm64 `My Mac`.
  Both used `CalCo-E2E` / `Test`, `test-without-building`,
  `-only-testing:CalCoTests` and `-parallel-testing-enabled NO`.

Result bundles:

- `frontend-ios/build/outskirts/cleanup-units-ios-20261129-183504.xcresult`
- `frontend-ios/build/outskirts/cleanup-units-macos-20261129-183504.xcresult`

Existing upstream dependency-scan and UI-test compiler warnings remain build
diagnostics, not suppressed findings. No UI acceptance or Release build result is
claimed.

## Reproduce

```sh
just scan-frontend-ios-unused
```

Complete current reports:

- [Readable findings](../frontend-ios/build/outskirts/findings.md)
- [Raw JSON](../frontend-ios/build/outskirts/findings.json)
- [Saved pre-cleanup JSON](../frontend-ios/build/outskirts/findings-before-cleanup.json)

These are ignored local build outputs, not committed baselines.
