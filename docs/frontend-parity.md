# Frontend Parity

Goal: the web (Elm) and native iOS (SwiftUI) frontends ship the **same feature
set**. The only intended exception is admin controls (user administration and
first-run admin bootstrap), which stay web-only.

Platform-native affordances are not parity gaps: iOS home-screen widget,
multi-window, server selection, Keychain credential prefill, restore-failed
screen, swipe day pager, pull-to-refresh, neighbour-day prefetch; web URL
routing/back-forward and the version update banner.

Audited against revision `80c0ac88`. File references are relative to
`frontend-web/src/` (web) and `frontend-ios/` (iOS). Tick items off as they
land and keep the evidence current.

## Priority gaps

### 1. iOS: ad-hoc and AI logging entry points

- [x] Expose "Using AI" and "Manually" from Search's add toolbar menu in every
  scope, as web does (`Page/Food/Search.elm:1068-1125`).
- [x] Enable "Save to Foods" (create custom food, then log) in the ad-hoc flow.
  Web: `Page/FoodLog/CreateAdHoc.elm:230-233`.
- [x] Add categories and servings to the iOS ad-hoc form
  (web: `Component/FoodEditor.elm:827-914`).

### 2. Web: log a saved meal

- [ ] Add a log form (portion, unit, meal slot, notes, live nutrition preview)
  to meal detail. Web `Page/Meal/Show.elm` only offers Edit/Delete; iOS:
  `Page/Meal/MealShow.swift:456-498,1028-1114`.
- [ ] Add meal-list quick-add in logging contexts
  (iOS: `Page/Meal/MealList.swift:410-479,845-869`).
- [ ] Prefill meal logs from `POST /api/logs/last-used` (web uses it for
  products only; iOS: `Store/CalCoMealsServiceAdapter.swift:102-122`).

### 3. iOS: AI assistant photo input

- [x] Camera capture and photo picker, up to 4 JPEG/PNG/WebP images with size
  validation, previews and removal, sent as multipart `photos` parts. Gate on
  `supports_images` (already decoded in `Data/AssistantModels.swift:3-16`).
  Web: `Component/FoodAssistant.elm:507-587,944-1000`,
  `Api/FoodAssistant.elm:24-30`.

### 4. Web: diary row actions

- [ ] Delete from the diary row, optimistic, restoring the row with Retry on
  failure (iOS: `Page/Diary/DiaryDay.swift:1895-1908,1981-2034`,
  `Component/Diary/DiaryDeletions.swift`).
- [ ] "Move to" another meal slot from the row
  (iOS: `Component/Diary/DiaryRowActions.swift`).
- [ ] "Copy to today" from the row, with an idempotency key
  (iOS: `Store/DiaryRowActionsClient.swift:53-75`). Reconcile with
  `docs/features.md:141-143`, which says duplication is not planned.

### 5. iOS: month calendar

- [x] Month grid with per-day macro rings, calorie label, today marker and
  disabled future days; "Load earlier" in 6-month chunks via
  `GET /api/logs/summary`. Web: `Page/Diary/Calendar.elm:65-93,400-615`,
  `Ui/RingChart.elm`.

### 6. iOS: theme and language preferences

- [ ] System/Light/Dark preference, persisted, in Settings
  (web: `Ui/ThemeChoice.elm`, `Page/Settings/Landing.elm:321-363`).
- [ ] English/Hindi language preference in Settings, plus Hindi translations
  in `Resources/Localizable.xcstrings` (currently `en` only). Web:
  `I18n.elm`, `Page/Settings/Landing.elm:371-428`.

### 7. Web: library list search and actions

- [ ] Search/filter on My foods and My meals by name, brand, category
  (iOS: `Page/Library.swift:170-178`, `Page/Meal/MealList.swift:621-628`).
- [ ] Delete (with confirmation) and Edit directly from list rows
  (iOS: `Page/Library.swift:773-819`, `Page/Meal/MealList.swift:872-892`).

## Smaller gaps

### Missing on iOS

- [ ] Nutrition details: date header with previous/next day controls. Reducer
  actions already exist (`Page/NutritionDetails.swift:76-77,132-157`); no UI.
  Web: `Page/NutritionDetails.elm:208-259`.
- [ ] Food log entry editor: live recalculated nutrient card and product
  categories (web: `Page/FoodLog/Entry.elm:603-634,662-693`). iOS edits from
  the diary row snapshot and does not fetch the product.
- [ ] Meal edit: nutrition preview via `GET /api/meals/{id}/nutrients`
  (web: `Page/Meal/Edit.elm:186-203,519-522`; iOS
  `Component/Meal/MealForm.swift` has none).
- [ ] Food detail: render categories (model has them,
  `Data/FoodDetail.swift:56-79`; `Page/Food/FoodShow.swift` ignores them).
- [ ] Search: `category:` / `-category:` operator completion
  (web: `Data/Search.elm:164-204`, `View/Search.elm:51-186`).
- [ ] Search result rows: macro dot, kcal and barcode metadata
  (web: `View/Search.elm:194-233`; iOS: `View/SearchResultRow.swift`).
- [ ] Meal ingredient search: category syntax and completions
  (web: `Component/Meal/Form.elm:520-590`).
- [ ] Custom food editor: category autocomplete chips from
  `/api/foods/categories` instead of comma-separated text
  (web: `Component/FoodEditor.elm:1124-1198,2093-2192`).
- [ ] Custom food editor: serving unit picked from `/api/units` instead of
  free text (web: `Component/FoodEditor.elm:2268-2311`).
- [ ] Recents: inline quick-add quantity chips on recent rows, including meals
  (web: `Page/Food/Search.elm:1568-1736`).
- [x] Goal progress colouring with tolerance band, not only red-when-over.
  Closed: web `Ui/Level.elm` (`level`, `calorieStatus`) and iOS
  `Shared/ProgressLevel.swift` share the design-spec §3 thresholds and the
  §3.3 tolerance band; the old web `goalScaleColor` and the iOS
  red-when-over checks are gone.

### Missing on web

- [ ] Food detail: servings table (unit = grams per unit)
  (iOS: `Page/Food/FoodShow.swift:32-44`).
- [ ] "Log latest" slot copy: review sheet (source, destination, items) before
  confirming (iOS: `Page/Diary/DiaryDay.swift:2108-2168`;
  `docs/ios-design.md:101-106`).
- [ ] Idempotency keys on log creation and handling of uncertain outcomes
  (iOS: `Api/LogCreateRequestBuilder.swift`, `Store/LogSubmissionService.swift`;
  web `Api/Logs.elm:222-229` sends none).
- [ ] Settings forms (goals, meal slots): Save enabled only when dirty,
  discard-changes guard on leave, ambiguous-save reconciliation
  (iOS: `Page/Settings/GoalSettings.swift`, `Page/Settings/MealSlotSettings.swift`).
- [ ] Goals validation: exact decimal arithmetic, max 6 fraction digits and
  1e9 magnitude, instead of float with 0.0001 tolerance
  (web: `Page/Goals/Settings.elm:267-309`; iOS: `Data/DiarySettingsModels.swift:94-230`).
- [ ] API keys: client-side active-key limit (10), expired badge, hide/reveal
  for the one-time secret, clipboard auto-clear
  (iOS: `Page/Settings/SettingsApiKeys.swift`, `Lib/APIKeySecretClipboard.swift`).
- [ ] Sign-out confirmation (iOS: `App/SettingsTab.swift:452-471`).
- [ ] Custom food editor: show default portion on create (web strips it,
  `Component/FoodEditor.elm:715-717,1740-1746`).

## Behaviour to unify (decide once, apply to both)

- [ ] Core nutrients on custom foods: iOS requires all four
  (`Component/FoodEditorValidation.swift:154-196`); web does not
  (`Component/FoodEditor.elm:668-712`).
- [ ] Nutrient editor shape: iOS fixed core rows + optional catalog rows; web
  free choice of any catalog nutrient per row.
- [ ] Decimal precision: iOS rounds/limits to 6 fraction digits; web does not.
- [ ] Meal portion units: iOS mass units only (`Page/Meal/MealShow.swift:107-141`);
  web full `/api/units` list.
- [ ] Recent items count: web caps at 10; iOS shows all returned.
- [ ] Ad-hoc log edit units: web restricts to the logged unit; iOS offers a
  generic fallback list (`Page/FoodLog/FoodLogEntry.swift:170-193`).
- [x] Docs: `docs/features.md:121-123` (assistant image input) is now true on
  both platforms; the `docs/qa-runbook.md` caveat was removed.
- [x] Macro colours: design-spec §3.4 values are shared by web
  (`Ui/Theme.elm`: protein `#FF6B8E`, carbs `#8CD867`, fat `#FFD447`) and iOS
  (`Shared/MacroPalette.swift`), including Ringo's arcs, legend and meal-row
  dots, calendar mini-rings and the widget. Carbs moved from `#3CCFD6` to
  `#8CD867` so they never read as the teal calories.
- [x] Over-goal colouring: both platforms use the calm level ramp under the
  target, the apricot over fill (`FamilyPalette.over`, web theme over tokens)
  above the tolerance band, and the `#8F4A12` / `#F5B27A` over text
  (design-spec §3.3). No red-when-over number remains.
- [x] Diary tab icon: a book on both platforms (iOS
  `App/WindowRoot.swift` `book.closed`; web `Ui/Icon.elm` `book`), not a
  house. Settings uses `gearshape` on iOS and `gear` on the web.

## Missing on both (not parity gaps, listed for completeness)

Search pagination, bulk/multi-select actions, undo, editing a log's date,
nutrition details over a date range.
