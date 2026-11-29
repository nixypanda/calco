# Workaround cleanup

These are follow-ups, not changes made by the comment cleanup.

## App

- [ ] [`DiaryDay`](Page/Diary/DiaryDay.swift): Replace the unstructured task that shields the diary read from SwiftUI’s `.refreshable` cancellation. Keep the refresh indicator tied to completion and still cancel stale reads on date or session changes.
- [ ] [`LibraryHub`](App/LibraryHub.swift), [`AppRoot`](App/AppRoot.swift), and [`WindowRoot`](App/WindowRoot.swift): Give the hub and Meals unambiguous navigation ownership. Remove the stale path write-back guard and review the legacy pushed route; opening Meals on iPad must not bounce back to the hub.
- [ ] [`MealFlow`](Page/Meal/MealFlow.swift) and [`MealList`](Page/Meal/MealList.swift): Consolidate Back and dismissal guards so nested SwiftUI modifiers cannot override each other. Keep one Back control, preserve dirty-draft confirmation, and keep pending writes alive through parent delivery.
- [ ] [`FoodLogCreateAdHoc`](Page/FoodLog/FoodLogCreateAdHoc.swift): Own the confirmation lifecycle without depending on the order of SwiftUI’s alert-binding reset and confirm action. Keep confirmation single-use and make Cancel revoke it.
- [ ] [`DiarySettings`](Page/Diary/DiarySettings.swift): Make Save read the committed field values without relying on the order of focus loss and a newly scheduled main-actor task.
- [ ] [`Diary`](View/Diary.swift): Make `AdaptiveLabeledRow` own horizontal fit measurement instead of relying on each caller to pin its labels to their intrinsic widths. Keep the vertical fallback at narrow widths and large text sizes.
- [ ] [`SettingsApiKeys`](Page/Settings/SettingsApiKeys.swift): Remove the need to synchronize `keys` with `listPhase` manually after revoke. A revoked key should disappear immediately.
- [ ] [`FoodShow`](Page/Food/FoodShow.swift) and [`MealFlow`](Page/Meal/MealFlow.swift): Review the unchecked journal reference and the manual Sendable case paths. Prefer an actor-safe dependency and generated paths when the toolchain supports them without changing settlement or routing.
- [ ] [`WindowRoot`](App/WindowRoot.swift): Check whether the reducer still needs its separate switch to avoid type-checker limits. Simplify only if it compiles without changing action order.
- [ ] [`LogSubmissionService`](Store/LogSubmissionService.swift), [`LogSubmission`](Data/LogSubmission.swift), [`FoodDetail`](Data/FoodDetail.swift), and [`MealService`](Data/MealService.swift): Retire source-compatibility parameters, initializers, and default methods once the remaining callers and test doubles migrate. Keep persisted journal decoding compatible.
- [ ] [`CalCoMealsServiceAdapter`](Store/CalCoMealsServiceAdapter.swift): Use a structured missing-component error instead of inferring it from the text of a 404. Keep recipe repair and deletion available.

## Build and tests

- [ ] [`dev_simulator.py`](scripts/dev_simulator.py): Replace the per-build macro validation bypass with a supported approval workflow if one is available. Until then, keep the reviewed package graph and resolved-file enforcement paired.
- [ ] [`AppRootTests`](Tests/AppRootTests.swift) and [`LibraryTests`](Tests/LibraryTests.swift): Remove hardcoded Meals stack IDs and synthetic intermediate delete state if the real transitions can be asserted without weakening TestStore exhaustivity.
- [ ] [`DiaryDay`](Page/Diary/DiaryDay.swift) and [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift): Replace the 1×1 accessibility markers and coordinate-based pull-refresh proof where reliable semantic controls exist. Preserve proof that a real read starts, stays pending, and settles.
- [ ] [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift): Replace coordinate taps on meal-slot switches and geometry or label guesses for nutrient rows and dialogs with unique semantic targets where possible. Cover compact popovers, duplicate accessibility elements, and floating tab bars without weakening assertions.
- [ ] [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift): Simplify screenshot readiness and text entry when XCUITest offers reliable APIs. Remove synchronous polling fallbacks, stale window-query workarounds, and delete-by-character-count only when their replacements work across supported platforms.
- [ ] [`CalCoCriticalJourneysUITests`](UITests/CalCoCriticalJourneysUITests.swift) and [`NativeCompletionQAMockServer`](UITests/NativeCompletionQAMockServer.py): Make batch fixture IDs independent of the changing collection length and make meal preview and persisted nutrition agree. Keep tests asserting the authoritative saved rows.
- [ ] [`CalCoSmokeUITests`](UITests/CalCoSmokeUITests.swift): Replace the pasteboard, gesture retry, and paste-prompt sequence if a private native credential-entry path becomes available. Keep credentials out of typing logs, screenshots, attachments, and pasteboard readback.
