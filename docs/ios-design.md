# CalCo Native Design

The iOS and iPadOS side of the [web design direction](frontend.md#design-direction).
Keep the diary at the centre, make repeat logging fast, and show nutrition
without turning the diary into a dashboard. Share vocabulary and behaviour with
the web, not its pixels or navigation.

Shared rules (files, button roles, editing, iPad panes, loading and retry,
tooling) are the [family iOS conventions](../../co-design/ios.md). Looks are in
[design-spec](../../co-design/design-spec.md), and Ringo in
[ringo-spec](../../co-design/ringo-spec.md). This document has what is specific
to CalCo.

## Tokens

- `Shared/FamilyPalette.swift`: neutrals, identity tokens and the progress
  helpers `level(_:)` and `over(band:)`, shared with the widget.
- `Resources/Assets.xcassets`: `AccentColor`, `DangerFg`, `WarningFg`,
  `SuccessFg`. Status messages use these through `Notice` and `ContentState`.
  They are never macro or level colours; Nutrition Details also uses danger and
  success for a nutrient's status.
- `Shared/MacroPalette.swift`: the only source of macro colours, for the app and
  widget. Always pair one with a label and value.
- `Ui/Numerals.swift`: `numeral(_:weight:)`, `HeroNumeral` (52) and
  `SecondaryNumeral` (28).

Layout uses `Shared/Geometry.swift` (design-spec §5): `Spacing` (`xxs` 2,
`xs` 4, `s` 8, `m` 12, `l` 16, `xl` 20, `xxl` 24) and `CornerRadius` (`small`
8, `control` 12, `card` 16, `plateSmall` 20, `plateLarge` 28). Durations come
from `Shared/Motion.swift` (design-spec §7). `scripts/test_design_system.py`
rejects literal values in spacing, padding, margin, offset, corner, font size
and animation duration arguments, and a stack with no `spacing`, in the app and
the widget. The app must also use scalable text styles; the widget may use a
named fixed size, because its space is fixed. The check cannot see a literal
hidden behind a named constant, and it ignores `.frame`. Plain `.padding()`
stays: it is the system default. Ringo is exempt, because he is drawn at fixed
sizes.

| Gap | Token |
| --- | --- |
| Title above its detail in a list row, read-only metric label above its value | `xxs` |
| Editable field label above its value, lines within a multi-line row | `xs` |
| Spinner or icon beside its text, title beside its pill | `s` |
| Padding inside a banner, message bubble or nested block | `m` |
| Padding inside a card | `l` |

Lists keep their native structure on `paper` with `card` rows; a system sidebar
keeps its own rows. Sheets and menus keep system materials.

## Buttons

The four roles are shared. In CalCo:

- Primary is the system prominent style (`.borderedProminent`).
- "Create API key" keeps its noun, because the sheet is generic.
- Pickers and chips are selection controls, not buttons.

## Navigation and editing

- The tabs are Diary, Library and Settings, with AI set apart as its own round
  button beside the bar. Ringo's face fills it and his ring is its rim. That
  takes the `.prominent` tab role on iOS 27 and the `.search` role on iOS 26. On iPad it stays a plain text tab
  in the top bar, by the owner's choice. Food search has no tab: a round
  clear-glass magnifying-glass button floats over the Diary and opens the same page as Add
  food, for the day on screen and with no meal chosen.
- Food details, Nutrition Details and API keys are drill-downs, not tabs.
  Returning keeps the date, slot or query.
- Settings is a root list of Daily goals, Meal slots and API keys drill-downs,
  with server information and Sign out. The root has no Save. Sign out confirms.
- Daily goals sets calories, protein and fat by −/+ or typing. Carbs are
  read-only and take the calories those leave, so a goal always adds up; the
  exact value is saved and shown rounded to a gram. When protein and fat already
  use more than the calories, the form says so and Save is disabled.
- Meal ingredient search is a child page. Editors also guard the exit while saving.
- Library Foods and Meals are searchable. List swipe Delete always confirms;
  Meals also offers swipe Edit. Library Meals uses the sidebar layout below,
  and stack navigation in single-column layout.
- Every persistent delete confirms, except a diary row (below).
- A cancelled or stale request shows no error.

## iPad layout

- Library and Settings use `SidebarSplit`; Diary uses `TwoPane`, with both panes
  on `paper`. AI is one centred column.
- Custom-food creation is a page on the Library navigation path — pushed on
  iPhone, in the detail pane on iPad — and saving a custom food (create or edit)
  opens its detail. Choosing another food or creation over unsaved work asks
  before replacing it.
- In Diary two-pane layout the day sits beside a context pane only when one
  is open: idle, the day fills the screen at its maximum width, and
  Nutrition (the toolbar button), Add food and the log editor open in a right
  pane. Changing day closes day-specific context (Add food and a clean log
  editor); a dirty or saving editor is kept.
- Search uses an inline search field; its scopes appear when it is focused. The
  system search field would hide the tab menu while focused and could outlive
  the page.
- Barcode scanning opens from the scan button in the search field as a
  sheet. The sheet has a manual barcode field and opens the camera when it
  appears; a hit is routed only after the sheet finishes dismissing.
  Logging a barcode nothing matched by hand starts with saving the food turned
  on, and the barcode is saved with it.
- Search mixes foods and meals in All and History; meal rows carry a Meal
  pill. My Foods and My Meals list everything when the query is empty. There
  is no separate Meals button in Search: meals open from their results.
- Logging from search closes it and returns to the day. Ad-hoc logging from
  search is a sheet.

## Diary and fast logging

- Lead with the selected day and a compact summary, then show meal slots in
  diary order. An empty slot keeps Add food visible. Expose the source date of a
  latest-slot repeat before confirmation; make clear that it copies the slot,
  not just the selected food.
- Use a native `List` for meal sections. Keep Nutrition and More (Edit goals,
  Manage meal slots) in the root toolbar only. Tap the compact summary macros
  to switch grams/percent. A horizontal day swipe may start anywhere on the
  page except a log row: the whole page, including its date header, moves while
  the toolbar and tab bar stay fixed. Vertical scrolling and pull-to-refresh
  keep working, and Reduce Motion fades the incoming page instead of sliding
  it. A forward swipe at Today rubber-bands and snaps back; with Reduce Motion
  nothing moves. Day paging is off while VoiceOver runs. The date button is
  adjustable (swipe up/down for next/previous day) and double-tap opens the
  month calendar sheet, with per-day macro rings and compact calories, today's
  outline, disabled future days, and "Load earlier" in six-month chunks. Keep
  the single accessible skeleton while a day loads.
- Rows tap to edit, swipe/full swipe to Delete (a trash icon with no visible
  title, still read as "Delete"), and offer Edit, Move to,
  Copy to today and Delete in a long-press menu where eligible. The row grows
  slightly while pressed and never shrinks, and stays visible under the
  open menu (`ExpandingMenuRow`, not `.contextMenu`): a deliberate exception to
  the shared 0.99 press scale. Delete applies
  immediately; a failed request restores the row and offers Retry near the
  action, never an automatic retry. Move highlights the destination row, and
  Copy writes the new row once.
- Keep slot recents separate from repeat. Quantity shortcuts should expose the
  portion and unit; the row itself should still let the user review and edit.
  Keep search and the selected date/slot intact when a logging task is canceled.
- Logging a food never needs a manual scroll at default text sizes: food and
  day, then one card with meal, amount with its unit, at most two quick amounts
  and notes, then calories and macros, with Log pinned above the keypad. The
  form scrolls itself where needed to keep nutrition in view while the amount is
  typed. Other nutrients and servings come below. On iPhone the amount opens
  focused with its text selected, and any filled-in amount is replaced by the
  next keystroke. Editing a log uses the same form and nutrition cards.
- Quick amounts are the two portions logged most, limited to units the food
  still has, or the food's own portion before there is any history.
- `MacroBreakdown` is the only macro summary: bar, then protein, carbs and fat
  with their percent of calories and grams.
- Loading, failure, and empty states must be distinguishable. Keep retry near
  the affected action and preserve the entered quantity and notes. Retry is an
  explicit user action; it reuses the same idempotency key so it cannot create
  a duplicate. There is no offline queue or automatic replay.
- AI suggestions are drafts; don't write from a preview.
  Never display or capture API-key secrets outside the intended one-time display.

## AI chat

- This is the only place with AI. Search and Library offer manual entry only.
- The AI only fills a card. Nothing is written until Save, and web text and
  model text are shown as plain text, never as links or Markdown.
- Rows open an editor. Changing a new food updates the entries that use it, and
  removing it keeps those entries as one-offs.
- On iPhone the composer repeats the tab bar's widths, not its height, above it (`Ui/FloatingBar.swift`):
  plus and message share a pill as wide as the tabs, and Send is as wide as the
  AI button under it.
- The plus button adds photos (up to 4 a message, 8 a chat) or a barcode. Photos stay
  in the chat until New chat. A barcode nothing matches goes as its number, and the
  reply then offers the photo buttons.
- A row shows calories, protein, carbs and fat; its chevron opens every nutrient.
  Assumptions are always visible.
- Editing a saved food shows only old and new values, and says that past entries
  keep theirs. A food that isn't the user's becomes their own copy.
- Saving goes row by row, foods first, so one failure leaves the rest saved.
  Each failed row has its own Retry. A row whose result is unknown says so, and
  Save skips it, because the server can't detect a repeat.
- What was saved is sent back as the user's words, so the model knows about it
  but never learns to claim a save.
- A web value shows its site, its warnings and a link to the page. The saved
  food keeps that page, and Library shows it as "Found online".

## Widgets

- One Home Screen widget (`frontend-ios/Widget/`) in two sizes. Ringo is the
  progress display: his ring is three macro arcs (fat, protein, carbs,
  clockwise from the top) with the real fractions. The small widget
  (`systemSmall`) draws edge to edge: the eaten calories with the status line
  ("N left" or "N over") under them, eaten grams per macro down the left, and a
  calorie bar along the bottom that Ringo stands on, at 104 of 170. He shrinks
  as he widens, to stay clear of the macro column. The bar fills towards the
  target, then stays full in the over colour. Signed out, he is 90. The medium widget
  (`systemMedium`) puts the calories eyebrow, eaten number, status line and one
  12 pt calorie bar on the left, Ringo at 92 on the right, and one labelled row
  per macro (colour dot, P/C/F, eaten/target grams) on the far right. Neither
  widget has a calorie ring or a per-macro progress bar. Over goal, the status text
  uses the apricot over text (never red) and says "kcal over", so meaning is
  not carried by colour alone.
- Ringo's mood in the diary and both widgets comes from
  `CalorieStatus.ringoPose` (ringo-spec §6): `hungry` under 50% of calories,
  from 50% to target `strong` when protein is met and `eating` otherwise, all for
  today only.
- Exception: the small widget labels macros by colour dot only, in the fixed
  order protein, carbs, fat. In tinted and clear modes, which flatten colour,
  P/C/F letters replace the dots. The VoiceOver label names every macro in full
  in both sizes.
- Medium macro rows all reserve the width of "888 / 888 g", so every amount has
  the same text size and the numbers line up.
- `contentMarginsDisabled()` applies to both sizes; `DaySummaryContent` adds
  the system margins back everywhere except the small summary.
- Calories are not a macro colour: they use the level ramp, or the apricot over
  fill.
- Use the family `plate` background (`containerBackground(FamilyPalette.plate,
  for: .widget)`, the same stage as Ringo, dark in dark mode), mark the eaten number and the
  calorie-bar fill `widgetAccentable()` for tinted and clear modes, and expose
  the widget as one VoiceOver element with a single label covering calories and
  each macro.

### Widget data

- The app writes `WidgetDaySummary` JSON to App Group `UserDefaults` under
  `widget.daySummary.v1`: totals and targets, never food names. The widget only
  reads it, so edits made elsewhere show up the next time the app runs.
- **The snapshot is deleted whenever the app stops being signed in** (sign-out,
  expiry, account switch), so it never shows another account's data.
- The app refreshes it on sign-in or restore, on returning to the foreground,
  when the day changes, after any change to today's logs, and after saving a goal
  that applies today. A background task lets a running refresh finish.
- `WidgetSummaryRefresher` is one actor per process. A new refresh cancels the
  last one, and a result from an old session is dropped. A failure keeps the
  old snapshot, except `401`, which clears it.
- The timeline reloads at midnight. A snapshot from another day shows as an
  empty new day.

## Design review

Check a compact iPhone, iPad portrait and landscape, large Dynamic Type, dark
mode, VoiceOver and keyboard focus with the [QA runbook](qa-runbook.md).
