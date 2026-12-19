# CalCo Native Design

This is the iOS and iPadOS companion to the
[web design direction](frontend.md#design-direction). Keep the diary as the
center of the app, make repeat logging fast, and surface
nutrition without turning the diary into a dashboard. Share product vocabulary
and behavior with the web, not its pixels or navigation mechanics.

| Web inspiration | Native interpretation |
| --- | --- |
| Compact cards and tinted section headers | Group related items with SwiftUI sections, spacing, and semantic surfaces. Use one clear heading per group; don't wrap every row in a card or port the web's fixed corner radii. |
| Restrained typography and muted metadata | Use system text styles, Dynamic Type, and semantic secondary text. Keep food name and portion easy to scan; let longer names and validation messages wrap. |
| Consistent primary, secondary, and danger actions | Use native button styles and roles. Reserve prominence for the task's commit action, keep contextual controls compact, and use `.destructive` for deletion. |
| Macro colors and compact stats | Keep protein pink/red, carbs green, and fat amber as semantic accents where readable. Pair each with a label and value; never convey meaning by color alone. Don't copy web-specific contrast exceptions. |
| Fluid layout with a few structural changes | Start with the narrow phone, adapt for iPad width and landscape. Don't infer input method from width. |
| Stable loading geometry | Keep navigation and context in place. Use native progress or placeholders for the affected content, with a readable empty/error state and local recovery. Don't replace an entire screen for an inline fetch. |

## Button roles

Use four roles. Plain list-row navigation is a placement/content rule, not a
fifth role.

| Role | Style | Placement | Label |
| --- | --- | --- | --- |
| Primary | System prominent (`.borderedProminent`) | One per screen; trailing `.confirmationAction`, sheet `PinnedActionBar`, or a modal footer's single primary | Verb only: Save, Log, Review, Create, Sign In |
| Secondary | System bordered | Next to the content it affects | Verb-first; a noun when it selects a mode/destination |
| Destructive | `Button(role: .destructive)`, standard row | Final Form section, swipe action, context menu or dialog; never prominent/filled | Delete, Remove, Revoke; confirmation title keeps the object |
| Toolbar | `ToolbarItem` | Save `.confirmationAction`; Cancel `.cancellationAction`; Edit/Add `.primaryAction`; Back `.topBarLeading`; Done `.confirmationAction` for a modal confirm; keyboard Done `.keyboard` | Short verb; icon-only gets an AX label |

Placement and content rules; they do not add roles:

| Rule | Shape |
| --- | --- |
| Plain/list row | Default or `.plain`, whole-row `.contentShape`, 44 pt, primary text; no blue link styling |
| Icon-only | Image + 44 × 44; AX verb + object ("Delete meal") |
| Menu | `Menu` / `.contextMenu`; `Section` grouping; destructive last; flat when short |

Do not use `.controlSize(.large)` on form or toolbar buttons. Keep one Save per
screen and no duplicate Save in the form. A modal footer Done follows the sheet
Primary rule. "Create API Key" keeps its noun because the sheet is generic.
Selection controls (`Picker`, chips) are not buttons.

## Navigation and editing

- Use native root tabs and system Back for drill-downs. Root tabs have no
  Back or Close. Food details, Nutrition Details, and API Keys are drill-downs,
  not tabs. Returning from a child preserves the owning date, slot, or query.
- Settings is a root list of Daily Goals, Meal Slots and API Keys drill-downs,
  with server information and Sign out. The root has no Save. Sign out confirms.
- Pushed custom-food, meal, goals and slots editors have one trailing toolbar
  Save. Guard the exit (Back or Cancel) while dirty or saving; confirm before
  discarding changes. Use a child page for meal ingredient search. Do not
  duplicate Save in the form.
- Library Foods and Meals are searchable. List swipe Delete always confirms;
  Meals also offers swipe Edit. Library Meals uses the sidebar layout below,
  and stack navigation in single-column layout.
- Use sheets for bounded tasks such as logging a food or meal portion, choosing
  a date, or reviewing a repeat. Provide a clear Cancel and, when confirming, one
  Log/Done action.
  A fixed primary action stays outside scrolling content and above the keyboard;
  expand the tappable label, not just the surrounding container.
- Place persistent deletion apart from Save (such as the final form section),
  require confirmation, and distinguish it from removing an unsaved row.
  Label icon-only controls for VoiceOver and give touch targets at least 44 × 44 pt.

## iPad layout

- `PaneLayout` decides the window layout once, so every tab agrees: `stack`
  (one column), `sidebar`, or `twoPane`. Two panes need a regular horizontal
  size class, a window at least 1060 pt wide, and a non-accessibility
  Dynamic Type size; a narrower regular window uses `sidebar`. Accessibility
  sizes always use `stack`.
- Library Foods and Meals and Settings use `SidebarSplit`, a system
  `NavigationSplitView` with the shared sidebar list style and a highlighted
  selected row. Diary and Search use the custom `TwoPane` in two-pane width:
  a system sidebar greys inset-grouped cards, while `TwoPane` keeps grouped
  colours opaque in both panes.
- Scroll views fill their pane; only their content is width-limited.
  `adaptiveContentWidth` applies content margins so the top blur and
  scrollbar reach the pane edges. Use `centeredContentWidth` for fixed,
  non-scrolling status content.
- `EditorPresentation` (`.sheet` / `.page` / `.pane`) decides the exit:
  Cancel in sheets and panes, Back on pages.
- Library manual custom-food creation and "Create with AI" are pages on one
  Library navigation path — pushed on iPhone, in the detail pane on iPad —
  and saving a custom food (create or edit) opens its detail. Choosing
  another food or creation entry over unsaved work asks before replacing it.
- In Diary two-pane layout the day sits beside a context pane only when one
  is open: idle, the day fills the screen at its maximum width, and
  Nutrition (the toolbar button), Add Food and the log editor open in a right
  pane. Changing day closes day-specific context (Add Food and a clean log
  editor); a dirty or saving editor is kept.
- Search uses an inline search field with its scopes always visible. The
  system search field would hide the tab menu while focused and shift the
  results when its scope bar appears.
- Barcode scanning opens from the scan button in the search field as a
  sheet. The sheet has a manual barcode field and opens the camera when it
  appears; a hit is routed only after the sheet finishes dismissing.
- Search mixes foods and meals in All and History; meal rows carry a Meal
  pill. My Foods and My Meals list everything when the query is empty. There
  is no separate Meals button in Search: meals open from their results.
- In Search two-pane layout results sit beside the log form; choosing another
  food replaces the open form unless a write is running or another sheet is
  open. Outside two-pane width, Diary and Search stay single column, and
  ad-hoc logging from Diary/Search remains a sheet.
- A Library "Create with AI" draft survives tab and segment switches.

## Diary and fast logging

- Lead with the selected day and a compact summary, then show meal slots in
  diary order. An empty slot keeps Add Food visible. Expose the source date of a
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
- Rows tap to edit, swipe/full swipe to Delete, and offer Edit, Move to,
  Copy to Today and Delete in a context menu where eligible. Delete applies
  immediately; a failed request restores the row and offers Retry near the
  action, never an automatic retry. Move highlights the destination row, and
  Copy writes the new row once.
- Keep slot recents separate from repeat. Quantity shortcuts should expose the
  portion and unit; the row itself should still let the user review and edit.
  Keep search and the selected date/slot intact when a logging task is canceled.
- Loading, failure, and empty states must be distinguishable. Keep retry near
  the affected action and preserve the entered quantity and notes. Retry is an
  explicit user action; it reuses the same idempotency key so it cannot create
  a duplicate. There is no offline queue or automatic replay.
- Assistant suggestions are drafts. Give review and confirmation their own
  clear states; don't write from a preview. Title custom-food draft review
  "Review Custom Food". Keep the assistant composer above the keyboard.
  Never display or capture API-key secrets outside the intended one-time display.

## Widgets

- One Home Screen widget (`frontend-ios/Widget/`) in two sizes. The medium
  widget (`systemMedium`) shows a calorie ring with calories left (or over) in
  the centre, and one labelled row per macro showing eaten/target grams and a
  progress bar. The small widget (`systemSmall`) shows the calorie ring around
  three macro arcs (protein, carbs, fat, clockwise from the top), with calories
  left (or over) in the centre. Over goal, the number is red and the label says
  "kcal over", so meaning is not carried by colour alone.
- Exception: the small widget identifies macro arcs by colour and position
  only; there is no room for labels. The arcs use the shared macro colours in a
  fixed order, and the VoiceOver label names every macro. Prefer the medium
  widget where macro names matter.
- Macro colors have one source, `frontend-ios/Shared/MacroPalette.swift`
  (protein pink, carbs green, fat orange, and calories blue
  (`MacroPalette.calories`)); the app's `macroColor(_:)` in
  `frontend-ios/View/Diary.swift` delegates to it, so app and widget cannot
  drift.
- Data is push-only: the app writes `WidgetDaySummary` JSON to App Group
  `UserDefaults` under `widget.daySummary.v1`, and the widget only reads it.
  The extension has no network or auth, because the session cookie lives in
  the app process; edits made elsewhere appear the next time the iOS app runs.
- Use the system widget background (`containerBackground(.background, for:
  .widget)`), mark the centre number and progress fills (rings, arcs, bars)
  `widgetAccentable()` for tinted and clear modes, and expose the widget as one
  VoiceOver element with a single label covering calories and each macro.

## Design review

Prefer system controls and shared native components before adding page-specific
styles. Check compact iPhone, iPad portrait/landscape, large Dynamic Type, dark
mode, VoiceOver, and keyboard focus. Use the
[shared QA runbook](qa-runbook.md) for acceptance; this guide does not add
platform features or define a second product contract.
