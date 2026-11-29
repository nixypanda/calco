# Native revalidation — 2026-11-28

**In progress. Not an all-device acceptance record.** This candidate includes
repairs discovered after the earlier migration checkpoint. Do not merge its
diagnostic failures or new counts into the historical accepted candidate.

## Final acceptance — 2026-11-29 (iOS/iPadOS only)

The in-progress candidate below was superseded by a **final, approved
iOS/iPadOS source**. Native macOS UI acceptance is **deferred to a different
agent** and is not a blocker for this scope; no Mac UI run, TCC change, or
permission request was made for this approval.

- **Source identity:** `inputfix-candidate-manifest.json`, aggregate SHA-256
  `e3e987b42bd07bcb9bf47cb217971af8deabaf5feeb4e0412d471d2a375c2475`;
  Critical UI blob `83c90462d5f9e887daac0d69457a7856f21b44eb`, Smoke UI blob
  `87d34d4db5a18062699c34e01c44f1bcdfc4988a`. Production code unchanged; all
  runs used a single harness source.
- **Approved devices** — each 21 pass / 0 fail / 0 skip, clean 21-selector
  audit, held external-refresh snapshot `(attempts=2, in_flight=1, commits=1)`
  with the screenshot actually read: iPhone 13 mini (`inputfix-mini-full21`),
  iPhone 17 Pro (`inputfix-phone17-full21`), iPad mini A17 Pro
  (`inputfix-ipadmini-full21`), iPad Air 11-inch M4 (`inputfix-ipadair-full21`).
  37 safe checkpoints per device, all contact sheets inspected, no secret or
  API-key capture.
- **Representative gates:** `inputfix-mini-dark-large` 4/4 (dark + large text),
  `inputfix-ipadmini-landscape4` 4/4, `inputfix-ipadair-landscape4` 4/4.
- **Focused regressions:** Library no-element fix `inputfix-phone17-lib1` 1/1,
  credential pasteboard receipt `inputfix-ipadmini-cred1` 1/1, Manual Save exact
  POST counter `inputfix-ipadair-landscape-manual` 1/1.
- **Units/scripts:** production-only units 225/225 on both mini and native Mac
  (production hash identical to the manifest); `just test-ios-scripts` 42/42.
- **Approval path:** evidence directory
  `/private/var/folders/ky/lktlhg4x5v11fg0jydm7fkrm0000gn/T/opencode/calco-native-verification-ROAlJG/`,
  record `final-ios-ipados-approval.json` (supersedes `aliasfix-approval.json`
  and `tabbarfix-approval.json`). Historical failures below are preserved as
  evidence and are superseded by this approval.

## Evidence available

| Destination | Unit evidence | Flow / visual acceptance |
| --- | --- | --- |
| iPhone 13 mini simulator | Debug 221/221 on the post-`.clipped()` snapshot (`mini-debug-clipped-units2`); earlier Test 221/221 | Earlier full run: 18 passed, 2 failed, 1 skipped; not accepted. Stable-candidate focused runs: credential smoke 1/1 passed, scrolled Diary 1/1 passed, metadata pair 0/2 (harness blockers). Full 21 not rerun yet |
| iPhone 17 Pro simulator | Test 221/221 | Pending |
| iPad mini simulator | Test 221/221 | Pending |
| iPad Air 11-inch M4 simulator | Test 221/221 | Pending |
| Native Mac arm64 | Debug and Test 221/221 | Normal launch smoke 1/1 passed; sign-in now succeeds on the rebuilt bundle, but the diary test fails at summary AX reading (`readCalorieSummary`, line 342) — full Mac UI and visual review pending |

On the fully reviewed source (manifest `4cade1dd…`, critical UI blob
`6f6d63ad…`), both fresh UI bundles built with unchanged pre/post hashes. The
Library delete journey now reaches the confirmation but fails there before any
DELETE: the helper looks only in sheets/alerts while the rendered
`.confirmationDialog` is a popover showing one "Delete food" button; production
does declare both destructive and cancel buttons. No cancel-zero/confirm-one
write proof exists. The native Mac diary test passes functionally, but its
fresh image shows Reddit in front of the app: the frontmost gate is evaluated
before the screenshot, so a later foregrounding app can still occlude the
attachment. Neither qualifies as visual acceptance, and no full 21-journey
result exists for this candidate.

The latest confirmation attempt exposed the same visible dialog as both a
Sheet and a Popover accessibility alias; the container finder collapses only
identical frames, so it rejects the dialog as non-unique even though the title
and destructive button are rendered. No Cancel-zero/Confirm-one proof exists
yet. Separately, the bounded Mac capture gate failed closed when the window
was not hittable at the post-check, so no untrustworthy screenshot was
attached; that is a fail-closed result, not a visual pass.

Latest gatefix runtime (manifest `22ad261a…`, critical blob
`b687e0b9…`): both BFT builds passed with unchanged hashes, but the Library
journey still fails after the confirmation opens — no accessible Cancel is
found, `XCUIKeyboardKeyEscape` is typed, and the popover remains open; and the
native Mac capture gate fails closed after four bounded attempts even though
frontmost bundle, foreground state, one existing window and a positive frame
are all reported. No screenshot is attached. Neither result is acceptance, and
no full 21-journey run was started.

A later refresh candidate (manifest `1ba6109da8f1788bd14eedd94032b43ec897d9302dc3e13519f13817a143727e`, critical blob `faf6d577e8098e3f99b02e2412ef02dfb0f9a883`) rebuilt both bundles with unchanged hashes after an approved local fixture restart (new PID 40237, `logs_get_hold=true`). Its focused pull-to-refresh test failed: the native drag was synthesized but only the baseline logs GET was counted. After the gesture and "Previous Day" reachability fixes (critical blob `a44fbc23…` / Mac gate `a6584271…`), the default refresh focus still failed with the same zero-count result, although extracted video frames show the native spinner and shifted content. Dark/large improved to 3/4 (only refresh failing). The native Mac test passed 1/1 with the direct-readiness gate. An earlier claim that Reddit occluded CalCo in its full-desktop screenshot was wrong: an independent actual-pixel reviewer and an exact window-only crop both confirm the CalCo Diary window is foreground and fully readable; Reddit is only background. This supports Mac Diary visual evidence for that frame alone, not the 20-selector Mac gate. No full 21-journey run was made on any of these later candidates.

Genuine full-21 result on the final reviewed source (manifest
`e92b759368ec6774110f11f33c1a9fadcffb08c4edd369df55a9b4c657a381c1`, critical
blob `f8f38cee6e585613c988ffe97562996dc0c89080`): `final-accepted-mini-full21`
passed **21/21 with zero failures and zero skips**, and the selector audit found
all 21 expected selectors exactly once. Thirty-seven safe checkpoints were
exported; all 13 contact sheets and the full-resolution scrolled Diary image
were actually read. The native alert shows a visible Cancel and Delete food,
and the Cancel-0/Confirm-1 write proof passed. This is not yet mini VISUAL
approval: the dark/large representative run failed one of four selectors
because "Edit goals" exists but is below the enlarged viewport and the tap
helper has no bounded reveal; simulator appearance/text size were restored.
There is also no existing real pull-to-refresh proof. The native Mac capture
gate still failed closed with `after=[none]` for the window and no attachment.

Open-work plan (runtime owner, owners editing source): the Beam Mac SDK review
confirmed that public `window.screenshot()` also captures the front/occluding
window, so there is no public pixel-level occlusion bypass. The planned capture
gate is a bounded total 5-second capture-only retry with `app.activate()` and
readiness pre-check, a local capture, and an immediate post-check that the same
bundle is frontmost, foreground and the window hittable; unverified captures
are discarded and no attachment is added on expiry. Continuous foregrounding
by another user app can legitimately fail, and the resulting pixels must still
be inspected. No TCC, global automation, or user-window changes are allowed.
For the Library confirmation, the failure AX attachments show two Button nodes
under a Sheet although only "Delete food" is painted; the owner will discover
the real popover container through the public `app.popovers` API and use a
native dismissal route (public Escape key where needed) while preserving the
zero-DELETE Cancel proof and exactly-one-DELETE Confirm proof.

Full-21 gate: after the Library and Mac capture fixes are compiled and reviewed
and the focused Library journey is green, run `run_ui.py <fresh-name>
18DD023D-9987-4B6C-9370-FF39B66325C0` against a freshly prepared
`verification-ui.xctestrun`, require exactly **21 passed / 0 failed / 0
skipped**, run `audit_result.py <name> ui`, export safe visual checkpoints and
actually read them. Then, still on the mini and before declaring the mini
VISUAL approved or enabling broader `phase2.py`, run the mini representative
dark/large-text and real pull-refresh/accessibility checks
(`extra_visual.py <name> 18DD… dark-large` plus the pending refresh proof; no
test is invented without owner coordination). iPad landscape belongs to the
iPad's own acceptance, and Mac window resize to the Mac's own acceptance; they
are not mini-approval evidence. Only after both mini gates are green may broader
device runs and the 20-selector native Mac run proceed. No partial or focused
pass is merged into this gate.

The Section identifier that propagated onto the Delete button has been
removed in production and independently approved; the button keeps
`library.detail.delete` and the confirmation/cancel identifiers are unchanged.
This is repaired in source but not yet runtime-proven: no fresh Library focus
or full 21-journey result exists after that change. The mini Debug unit suite
was rerun after the source change and remains 224/224 with a clean dynamic
audit. The native Mac capture-gate owner is still editing UI tests, so no new
E2E bundle is built yet.

Coverage reached in the latest focused Library diagnostic: signed-in detail
render, edited-name uniqueness, PUT counter, reopened detail, exact nutrient
tuple (175.00 kcal / 10 g / 20 g / 5 g) and the rendered Delete row were all
reached; the failure occurred only when querying the Delete button by
accessibility identifier. The Meals metadata journey reached create, ingredient
picker, quantity, edit and detail with a pass. Native Mac diary is a functional
1/1 pass, not a visual acceptance frame. No full 21-journey result exists for
this candidate.

After the width-relative nutrient geometry fix, the Library nutrient
assertions pass, but the same focused journey now fails at the Delete control:
the accessibility tree exposes the red Delete button with identifier
`library.detail.delete.section` (the enclosing Section identifier) rather than
`library.detail.delete`, so `tapFanoutButton` finds zero matches. The captured
detail image shows the button visibly rendered. This is a concrete harness/
identifier mismatch, not a missing product control. Native Mac diary passes
functionally, but both captured checkpoint images show the app window behind
other user windows; `app.screenshot()` cannot reveal an occluded window (public
`XCUIScreenshotProviding` documentation), so a frontmost-bound capture gate is
needed before Mac visual acceptance.

On the final reviewed source (187-path manifest
`c53d02988e7afb7e0cd8fbc19f6776c98a92b0d2d222ec1ba13ad2f8fe4d895f`) both
Debug unit suites passed 224/224 with clean dynamic audits, and both fresh
UI-test bundles built. Focused diagnostics: the Meals metadata journey now
passes; the Library journey still fails only on a geometry bound
(`nameToAmount <= 100` points versus an actual ~416-point spacer gap in the
rendered row). The native Mac diary journey passes, but its captured image
shows the app window behind other windows, so it is not a clean visual
acceptance frame. A full 21-journey run was not started while a focused
metadata case was red.

On that same lifecycle source both fresh UI-test bundles built successfully
(`mini-ui-build-finalcandidate`, `mac-ui-build-finalcandidate`). The focused
metadata pair still failed 0/2: the Library row-semantic check found no unique
shared AX row ancestor for `Calories 175.00 kcal` (line 3528), and the Meals
edit-name field still appended to its old value (`100`-style clear failure,
line 3302). The native Mac diary diagnostic failed once because the login
username lacked keyboard focus after tapping (line 1502), then passed on one
bounded rerun; both runs are retained and this is a flaky focus issue, not a
verified product pass or a waiver. A full 21-journey run was not started while
the focused metadata pair was red.

The newer lifecycle candidate has dynamic audits expecting **224** unit
selectors (three new `WindowFoodCreationLifecycleTests`), not 221. Its Test
configuration passed 224/224 on both mini and native Mac with clean audits;
its Debug configuration failed the same three new selectors on both devices
(unhandled `.applyAuthoritativeMutation` in `testAdHocLoggedPublishesThenFinishesOnce`,
and an unexpected `LibraryFeature._loadRequestID = UUID(0)` state change in
`testEditorSavedPublishesLibraryFanoutOnceThenFinishesWithoutIfLetIssue`).
The Test-config green does not cover those exhaustive-store failures, so no
final acceptance follows from this candidate yet. All older listed unit runs
have zero failures/skips; selector audits found every expected test exactly
once, including both journal-teardown cases and both authoritative held-read
regressions. The mini's earlier Test result precedes
the final recipe-editor view adjustments; a final same-candidate mini Test run
remains required. Updated iOS-simulator and native Mac Release builds passed.
These are not physical-device or production-server results.

Fresh build-for-testing bundles on the fully reviewed stable source passed for
both iOS (`mini-ui-build-stable1`) and native Mac (`mac-ui-build-stable1`);
fixture runners were regenerated from those products. On that bundle the
credentialed secure-paste smoke **passed 1/1 with zero skips** (runtime proof,
not a static claim) and the scrolled-Diary journey **passed 1/1**. The metadata
pair still failed 0/2 for harness reasons (below). No final UI pass is claimed.
The earlier mini full 21-journey suite completed with **18 passed, 2 failed and
1 skipped**; it is never treated as acceptance. The suite
contains 19 Critical and 2 Smoke journeys. Native Mac's planned supported run
selects the 19 Critical journeys plus launch smoke; only the simulator-private
password-paste smoke is excluded by platform, not silently skipped.
The normal native Mac launch-smoke diagnostic passed without changing privacy
permissions. This supersedes the earlier initialization-blocker observation
only for this diagnostic; it is not a full Mac flow pass.

Helper/localization contracts: **42/42**. Loopback fixture contracts: **18/18**.

## Findings and boundaries

- Rendered-image inspection exposed a raw localization key, missing numeric
  keyboard completion, duplicate meal-editor Back controls, and an insufficient
  custom-food detail. Source fixes are integrated; final images still need
  acceptance review on each destination.
- The first full run supplied 31 safe visual checkpoints, all inspected via
  contact sheets. A full-resolution scrolled Diary image had exposed content
  painting over the status bar; the fresh passing scrolled journey image
  (`focus-stable-scrolled-visual/diary-today-slots-hidden.png`) was inspected at
  full resolution and now shows a clean status bar with the meal card below the
  safe area. This confirms that viewport only — not pull-to-refresh, large text,
  iPad or Mac visuals. The suite has no deliberate user pull-to-refresh spinner
  / exactly-one-read / stable-top test; that proof is not claimed.
- The stable-candidate metadata failures are harness blockers, not product
  regressions: the Library detail visibly renders all four nutrients in the
  failure video frame, but the bounded AX viewport reader fails at
  `CalCoCriticalJourneysUITests.swift:3430` after swiping only upward; the recipe
  quantity field retains its default `100`, and `selectFieldText` does not clear
  it before typing, producing `100100` at line 3258. On native Mac the keyboard
  gate repair works and sign-in reaches the diary, but macOS exposes summary
  StaticTexts through `value` with empty `label`, so `readCalorieSummary()`
  (lines 1559-1573) builds no candidate and line 342 fails. All three are
  assigned for repair; none is waived or silently skipped.
- Both metadata diagnostic bundles also emitted a TCA `ifLet` runtime warning at
  `WindowFeature.swift:1416` for `foodCreation(.delegate(.finished(generation: 2)))`
  with child state nil. It did not fail the tests; it remains an observation.
- Runtime journeys exposed Library-to-Meals navigation bouncing to the hub and
  duplicate Nutrition report accessibility nodes. These were repaired; the
  dedicated historical Nutrition journey subsequently passed in diagnostics.
- Failed diagnostic runs are retained separately. The latest five-journey
  diagnostic passed calendar, historical Nutrition and explicit Food Detail
  logging; Library and recipe tests required further interaction corrections.
  A focused diagnostic is never substituted for the full 21-test gate.
- Ad-hoc Log-only and Save-food-and-log reducers/views exist, but Library has no
  reachable UI entry for them. They are **not verified user workflows**. No new
  route was invented to conceal this limitation.
- Tests use an isolated loopback fixture. No real-account writes, automatic
  write retries, global macro-trust changes or macOS privacy/TCC bypasses were
  introduced. Safe named screenshots exclude login/password and API-key-secret
  scenes.
- The installed newer phone is iPhone 17 Pro; no iPhone 18 is installed. The
  device matrix must name the actual destination, not substitute model names.

## Artifact index

Evidence directory:
`/private/var/folders/ky/lktlhg4x5v11fg0jydm7fkrm0000gn/T/opencode/calco-native-verification-ROAlJG/`

- `mini-debug-meal-ux.xcresult`: latest mini Debug units.
- `mini-test-units-ux.xcresult`: earlier mini Test units.
- `iphone17-unit-preflight.xcresult`, `ipad-mini-unit-preflight.xcresult`,
  `ipad-air-unit-preflight.xcresult`: current broader-simulator units.
- `mac-debug-units-isolated.xcresult`, `mac-test-units-isolated.xcresult`:
  native Mac units.
- `mini-ui-build-stable1.log`, `mac-ui-build-stable1.log`: fresh UI-test builds
  on the fully reviewed source.
- `mini-debug-clipped-units2.xcresult`: post-`.clipped()` Debug units,
  221/221 passed, zero failures/skips, selector audit clean.
- `focus-stable-creds.xcresult`: credential smoke 1/1 passed, zero skips.
- `focus-stable-scrolled.xcresult`, `focus-stable-scrolled-visual/`: scrolled
  Diary 1/1 passed and the actually inspected clean-status-bar image.
- `focus-stable-metadata2.xcresult`, `focus-library-failure-lastframe.png`:
  metadata pair 0/2 and the inspected failure video frame showing the nutrient
  section visibly rendered.
- `mac-diary-diagnostic-stable1.xcresult` and its `*-attachments/` directory:
  sign-in succeeds; failure is the Mac summary AX value-vs-label reader.
- `mini-ui-integrated.xcresult`: earlier full mini UI run, 18 passed / 2 failed /
  1 skipped (not accepted).
- `mini-release-meal-ux.log`, `mac-release-preflight.log`: Release builds.
- `*.selector-audit.json`: explicit expected/observed selector checks.
- `focus2-visual-review.json`: inspected diagnostic images, explicitly not an
  approval record.
- `lifecycle-candidate-manifest.json`: 187-path manifest of the current
  lifecycle candidate, aggregate hash
  `7fe251415ed68963d99a0b4a65f5c9086721b1b18b1c2bbbb413320857da3e60`.
- `mini-debug-lifecycle-units.xcresult`, `mac-debug-lifecycle-units.xcresult`:
  Debug runs with three new lifecycle test failures (not accepted).
- `mini-test-lifecycle-units.xcresult`, `mac-test-lifecycle-units.xcresult`:
  Test-config runs, 224/224 each with clean dynamic audits; limited by the
  Debug failures above.
- `stable-ui-candidate-manifest.json`: 186-path source manifest of the stable
  reviewed candidate, aggregate hash
  `09accb92e68a894f580549660fb148fc798a7a70beab7cf5cce2981ad271bf88`.
  The earlier `integrated-ui-candidate-manifest.json` hash
  `b983445bdcb48214b2b0ba3e1f693d1757f413bd0fb8a46520a03e4d71c63e44` belongs
  to the superseded candidate and is not merged with this one.

Temporary local artifacts are not a durable published release archive. Final
acceptance must record the completed per-device results, actually inspected
image paths, remaining limitations and final source identity.
