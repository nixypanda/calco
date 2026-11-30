# Handoff: iOS build and test workarounds

**Status:** The three checked items are in the local baseline commit.
See [`WORKAROUNDS.md`](WORKAROUNDS.md) for acceptance of the uncommitted
follow-ups. Read the root and native `AGENTS.md` and the native `README.md` first.

**Follow-up:** The fresh audited iOS test build passed, as did 58 script tests,
35 fixture tests, and 253 macOS unit tests. The iPhone 13 mini reproduced the
earlier iPad XCTest connection failure for both the isolated nutrient UI test
and the unit-only run. No simulator assertions ran. See
[the follow-up evidence](WORKAROUNDS.md#handoff-follow-up). macOS 27.2.1
rejects the `DTServiceHub` shipped with Xcode 26.6; use Xcode 27.2 on this host.

**After the Xcode update:** Fresh Xcode 27.2 builds now work with the
migrated and audited lockfile. The strict nutrient candidate passed on both
minis in isolation and was integrated without replacing the newer text work.
The final build passed 253 unit tests and four targeted UI tests on each
mini, including the focused Meals keyboard test and Diary screenshot export.
See [the migration results](WORKAROUNDS.md#xcode-272-migration-and-combined-candidate)
for evidence from the combined candidate.

**Meals keyboard follow-up:** Full Meals CRUD now passes twice on each mini.
The final source also passed 253 units and the focused Meals and Library
metadata UI regressions on each mini, 253 macOS units, 59 script tests,
35 fixture tests, SwiftFormat and SwiftLint. See
[the source-specific acceptance](WORKAROUNDS.md#full-meals-keyboard-follow-up).
This is targeted acceptance, not a full UI-suite or macOS UI pass.

## Scope and constraints

Work directly, without subagents. Preserve existing assertions and the mixed working tree, including the unrelated `frontend-web/public/version.json` change. No new commits or pushes without authorization. Do not change permissions, Xcode trust, or OS settings; request approvals; use real credentials; or run macOS UI tests. Normal boot of an existing simulator is allowed, but a bounded retry already reproduced the runner failure. Do not repeat the same retry or restart, shut down, erase, or manually bless simulators. Use only the synthetic loopback fixture at `127.0.0.1:3932` for UI tests.

## Verified baseline

Local commit `04da12678f0fa55d8416fb4baefff737c1819a1c` contains only:

- Exhaustive Meals `TestStore` cleanup.
- Monotonic batch fixture IDs and preview/save/readback nutrition parity.
- Diary refresh verification without either hidden accessibility marker. Keep one real native coordinate pull: a toolbar tap does not exercise `.refreshable`.

The exact commit passed 47 script tests, 35 fixture tests, and an audited E2E build. Earlier targeted simulator results are recorded separately in `WORKAROUNDS.md`; there was no fresh full UI suite run for the commit. The current working tree passed 59 script tests and 35 fixture tests:

```sh
python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'
python3 -m unittest discover -s frontend-ios/UITests -p 'NativeCompletionQAMockServerTests.py'
```

## Remaining work

1. **Screenshots and text entry.** The scoped iOS Meals work is complete: the edit-menu helper exposes fields above the actual keyboard accessory, iPad uses the standard numeric keyboard instead of its floating decimal popover, and Done dismisses through SwiftUI focus rather than the global UIKit experiment. Full CRUD passed twice on each mini with exact persisted values and write counts; see [the follow-up](WORKAROUNDS.md#full-meals-keyboard-follow-up). The no-write focused probe remains separate from CRUD. macOS screenshot polling remains until it can be verified.
2. **UI selectors.** Library custom-food detail uses scoped leaf IDs, retaining checks for 12 unique visible leaves, exact values, column order, spacing, overlap, and separate row bands. Keep the proven switch and dialog fallbacks unless replacements pass without weakening the assertions.
3. **Macro approval.** Working-tree changes harden the existing audit: exact v3 pin tuples, duplicate rejection, and resolved-file-only enforcement paired with the macro-validation bypass. The README example runs the audit before enabling the paired flags. No supported unattended approval replacement was identified. Keep this item open unless one is demonstrated; parser hardening is not approval. Use a clean Apple toolchain environment for direct Xcode commands: inherited Nix `CC`, `LD`, and `SDKROOT` broke a build.
4. **Credential entry.** The guarded paste path in `CalCoSmokeUITests.swift` is unchanged. No supported private native replacement was identified. Never send a password through `typeText` or expose it in logs, screenshots, attachments, or pasteboard readback.

## Runner blocker and artifacts

The audited iPad retry used the earlier UITest blob `c44f0b921539cd14eb9be4502da9495de95ae944`. The fixture health check and build passed, but XCTest could not connect to `com.apple.instruments.deviceservice.lockdown` and reported **“The test runner hung before establishing connection.”** No assertions ran. Kernel logs from both minis show macOS rejecting Xcode's `DTServiceHub` because its version-restricted entitlement is incompatible with the host. This is not an app assertion failure or a simulator permission problem.

| Simulator | UDID |
| --- | --- |
| iPhone 13 mini | `18DD023D-9987-4B6C-9370-FF39B66325C0` |
| iPad mini (A17 Pro) | `186A754B-F108-4872-A31A-C29B480FF90A` |

The paths below are relative to `${TMPDIR%/}/opencode` on this machine. If they disappear, rebuild from an identified source snapshot rather than assuming a similarly named runner matches. The original text build used shared Derived Data; the follow-up build used a fresh, dedicated directory.

| Artifact | Path |
| --- | --- |
| Earlier iPad runner failure | `calco-direct.xog6Ln/ipad-focused.xcresult` |
| Latest text source snapshot | `calco-text-replacement.BHIXhX/frontend-ios/` |
| Fresh iOS text build log and test products | `calco-handoff.mMTuy2/ios-build.log` and `DerivedData/Build/Products/` in the same directory |
| Latest macOS **unit-only** check: 253 passed, zero failures; no UI tests | `calco-text-replacement.BHIXhX/macos-unit.log` and `macos-unit.xcresult` in the same directory |
| Isolated nutrient patch and build log | `calco-nutrient-strict/nutrient-selectors.patch` and `build-arm64.log` in the same directory |
| Saved isolated nutrient test products | `calco-nutrient-strict/runner/run.xctestrun` and adjacent `Test-iphonesimulator/` |

Record what ran, which source blob ran, and what remains blocked in `WORKAROUNDS.md`. Do not carry historical passes forward as acceptance of newer code.
