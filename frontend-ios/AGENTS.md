# Native frontend conventions

Read the repository root `AGENTS.md` and this directory's `README.md`.
Use [Native Design](../docs/ios-design.md) for UI conventions and the
[shared QA runbook](../docs/qa-runbook.md) for user-facing acceptance.

## Layout and naming

- Match the web frontend's domain vocabulary and folder responsibilities:
  `Page/`, `Component/`, `View/`, `Data/`, `Api/`, and `Lib/`.
- Keep native app, window, session and navigation composition in `App/`.
  Service adapters remain in `Store/`.
- Keep a page/component's TCA reducer and SwiftUI rendering in **one file**.
  Name the reducer by its domain and operation, such as `FoodLogCreate`, and
  nest its renderer as `FoodLogCreate.Content` using an extension in that
  same file.
- Inside nested `Content`, qualify SwiftUI state as `@SwiftUI.State` to avoid
  resolving to the enclosing reducer's `State` type.
- Do not add `Feature` or `View` suffixes to app-owned filenames/types.
  Framework names (`View`, `ViewBuilder`, `StoreOf`, etc.) are unchanged.
- Swift folders are not namespaces and source basenames must be unique within
  a target: use `Page/Food/FoodShow.swift` and `Page/Meal/MealShow.swift`, not
  two `Show.swift` files. Qualify Swift type names with their domain too.
- `Page/` holds screens; `Component/` holds reusable stateful forms and child
  reducers; `View/` holds shared domain presentation. `Ui/` holds generic design
  primitives with no domain types. Use them for loading, error, empty, notice and
  pinned-action UI instead of hand-built copies, and add a primitive only once
  it has more than one user.
- Do not invent separate Create/Edit screens when the native flow currently
  shares a form. Naming changes must not change navigation or behaviour.
- Xcode discovers sources through synchronized folder groups. A new top-level
  source directory needs a group and app-target membership in the project.

## Verification

- Run `python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'`.
- Build for iOS Simulator, then run the retained native unit suite with
  `just test-frontend-ios` (narrow with `--only-testing SuiteName`).
  See `README.md` for Xcode commands and the audited package-macro policy.
- Run only focused UI journeys relevant to the change. Never run the full
  native UI suite, including for final acceptance or milestone checks.
  This overrides full-suite instructions in the README and QA runbook.
- Every UI invocation must select individual methods with `--only-testing`
  (or `-only-testing:` for direct `xcodebuild`). Do not select an entire target
  or class, enumerate all journeys, or run an unfiltered `CalCo-E2E` test action.
  Repeat selectors for multiple relevant journeys.
- Use one relevant simulator by default. Run selected journeys on both device
  families only when phone and tablet coverage is needed for the change.
  Example:

  ```bash
  just test-frontend-ios-ui ios:mini \
    --only-testing CalCoUITests/CalCoCriticalJourneysUITests/testDiarySwipeDeleteCommitsImmediatelyAndFailureOffersRetry
  ```

- Preserve UI accessibility identifiers, localization keys and API contracts
  during structural refactors.
- Record acceptance against the revision tested; don't carry historical pass
  counts forward as verification of new source.
