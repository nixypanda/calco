# Native frontend conventions

Read the root `AGENTS.md`, then `../../co-design/ios.md`
(`/Users/nixypanda/Documents/wellbeing/co-design/ios.md`),
[Native Design](../docs/ios-design.md) and this folder's `README.md`.

## Must follow

- Behaviour lives in the shared core ([frontend-core/README.md](../frontend-core/README.md)). A page
  is one SwiftUI view that takes the core's view struct, a `PageContext` and
  `send`; keep only presentation state (focus, open alerts) in Swift. This
  replaces the reducer rules in `co-design/ios.md`.
- No `Feature` or `View` suffixes. Source basenames are unique in a target.
- `Ui/` has no domain types. Accessibility identifiers are test API.
- Create and Edit share a form where they do today; don't split them. Renames
  must not change navigation or behaviour.

## Verification

- `python3 -m unittest discover -s frontend-ios/scripts -p 'test_*.py'`
- Build for the simulator and run `just test-frontend-ios`
  (`--only-testing SuiteName` narrows it).
- **Ask the user before running the full UI suite**, a target or a class, every
  time, including for final acceptance. Otherwise select individual methods, on
  `ios:mini` unless both device families matter:

  ```bash
  just test-frontend-ios-ui ios:mini \
    --only-testing CalCoUITests/CalCoCriticalJourneysUITests/testDiarySwipeDeleteCommitsImmediatelyAndFailureOffersRetry
  ```
