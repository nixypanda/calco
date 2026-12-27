# Frontend

The Elm app in `frontend-web/`. Module ownership, page shape, state modelling,
routing and API rules are the [family web conventions](../../co-design/web.md);
visual rules are in [design-spec](../../co-design/design-spec.md). This document
has what is specific to CalCo.

## Structure

- `Chrome.elm` holds device, navigation, profile and theme state;
  `View.Chrome` draws the shell.
- `Store.elm` caches session data and date-keyed diary data. Callers name a
  resource through `Store.Access` and use only `request`, `settle`, `cached`,
  `seed` and `invalidate`. It sits at the top level because cached failures use
  `Api.Client.ApiError`, which `Data` may not import.
- `Page` describes each cached resource once: where it lives, how to fetch it
  and which panes it feeds. New panes are filled from the cache; reused panes
  are left alone.
- A small layer above the pane keys keeps context that isn't in the route, such
  as a food opened from search.
- A saved food log invalidates the matching diary and calendar panes, and
  cached latest-slot suggestions whose lookback window includes the date.
- `Data.LocalCtx` carries the browser's local date and timezone.

## Routes And Navigation

Routes, from `frontend-web/src/Data/Route.elm`:

```text
/setup
/login
/admin
/admin/users/new
/admin/users/:id/edit
/home
/home?date=YYYY-MM-DD
/calendar
/calendar?month=YYYY-MM
/details
/details?date=YYYY-MM-DD
/settings/goals
/settings/goals?date=YYYY-MM-DD&calendar_month=YYYY-MM
/settings/diary
/library
/settings
/settings/api-keys
/settings/api-keys/new
/logs/new/ad-hoc
/logs/new/ad-hoc?date=YYYY-MM-DD&meal_slot=:slot
/logs/:id
/ai
/search
/search?date=YYYY-MM-DD
/search?meal_slot=:slot
/foods/:id
/foods/:id?date=YYYY-MM-DD
/foods/:id?meal_slot=:slot
/foods/custom
/foods/custom/new
/foods/custom/:id
/foods/custom/:id/edit
/meals
/meals/new
/meals/:id
/meals/:id/edit
/
*
```

### Navigation Destinations

Phones use a bottom navigation with Diary, Library and Settings tabs, then the
AI item set apart behind a hairline. Screens 600px and wider use the top bar with
Diary and Library links, the AI item on the right, and Settings in the profile
menu. The AI item shows Ringo's face from the static brand image. Search is not a
destination: Diary has a floating search button that opens it for the day on
screen. The
selected destination comes from `Data.Route.primaryRoute`, not from a URL
prefix:

| Destination | Routes that select it |
| --- | --- |
| Diary | `/home`, `/calendar`, `/details`, `/logs/:id`, `/settings/goals`, `/settings/diary`, `/search`, `/foods/:id`, `/logs/new/ad-hoc` |
| AI | `/ai` |
| Library | `/library`, `/foods/custom` and its create/show/edit routes, `/meals` and its create/show/edit routes |
| Settings | `/settings`, `/settings/api-keys`, `/settings/api-keys/new` |

Goals and diary preferences stay under Diary even though their paths start with
`/settings`. The saved-food and saved-meal screens stay under Library, while the
`/foods/:id` catalog detail and `/logs/new/...` entry routes stay under Diary.
Admins get the same destinations plus Admin (`/admin` and its user routes). On
Phone, which has no Admin tab, they open it from the Settings page, and the
Settings tab stays current there.

### Boot And Pane Plan

`panePlanForRoute` gives each pane its key, order, role, skeleton and
`requiresToday`. `Page.panesForRoute` uses it for the loaded workspace, and
`Page.bootstrapView` for the same shape before the page exists. A plan that
needs the local date produces no panes until the date arrives. A page with its
own loading body overrides the neutral skeleton with `withSkeleton`.

- `Page.bootShell` runs before the session is known, so it shows only the
  neutral skeleton. It must not guess Diary, Admin or Login.
- `Page.isBusy` is the source of truth for page-level `aria-busy`: the date gate
  and first loads, not settled failures.
- Chrome reserves the phone bottom-nav space from the route and session, not
  from loading, so the nav doesn't jump.

## Runtime Shape

`src/index.js` starts Elm and owns the ports: local date and timezone, theme and
language, page reload, camera scanning (`barcodeScanner.js`), shrinking
photos (`photoShrinker.js`) and clipboard copy.

Theme and language load from `localStorage` through flags and are saved through
the `persistThemeMode` and `persistLanguage` ports. If storage is missing or
invalid, they fall back to the system theme and `en_US`.

- `Ui.Theme.State` holds the choice (`system`, `light`, `dark`) and the latest OS
  scheme, which `systemThemeChanged` keeps current. `Main.Model` stores only
  that state; the palette is resolved into `Ui.Env` on demand.
- An inline hint in the document head applies the scheme before first paint, and
  CSS `prefers-color-scheme` covers a missing hint. The static shell and web
  manifest default to the light page background.
- Theme changes also set the document's `color-scheme` and `theme-color`.
  Language changes set `lang` to `en-US` or `hi-IN`.

The scanner uses ZXing for EAN/UPC detection and stops camera tracks when the
scan completes or is cancelled.

## Pages

### Auth

- `Page.Users.BootstrapSetup`
- `Page.Users.Login`
- `Page.Users.Dashboard`
- `Page.Users.CreateUser`
- `Page.Users.EditUser`

First run creates the admin and opens Diary. The admin manages the other accounts.

### Diary

`Page.Diary.Day` is the main authenticated user screen.

It provides:

- selected-day navigation.
- calorie and macro summary.
- goal-aware calorie and macro progress against the effective target for the
  selected day.
- meal-slot grouped logs.
- add-food actions per meal slot.
- recent-item quick add and latest-slot repeat actions.
- a floating search button at the bottom right that stays in reach while the day
  scrolls.

Users can inspect previous days with the diary date selector. The selected
date is a ghost button with a calendar icon that opens the calendar at that
date's month; its accessible name includes both the action and the displayed
date. The calorie balance pill is read-only; a separate **Edit today's goals**
icon button opens goals settings with the selected diary date as Back context.
The diary summary uses the selected date's effective goal targets, while goals
settings edits today's targets. A single **Manage meal slots** action sits
above the meal sections and opens diary settings. A separate history/trends
screen is out of scope.

`Page.Diary.Settings` lets users select which meal slots appear in their diary.

### Goals

`Page.Goals.Settings` lets an authenticated user view and save calorie and
macro targets for the current local day. It can carry optional diary date and
calendar context in its URL solely so Back returns to the diary day the user
came from; goal data is always scoped to today. Plain `/settings/goals` still
works. Goals, calendar, and meal-slot settings group under the Diary
destination in the navigation.

Users set calories, protein and fat; carbs are read-only and take the calories
those leave, so a goal always adds up. The exact carbs are saved and shown
rounded to a gram. When protein and fat already use more than the calories, the
page says so and Save is disabled. `Ui.Stepper` renders each −/+ number field.

### Library

`Page.Library` renders `/library`, the saved-item landing page. It links to the
existing food and meal routes: `My foods` opens `Page.CustomFood.List`, and
`My meals` opens `Page.Meal.List`. Both child screens return to the Library
landing page. The navigation shows Library for those food and meal routes.

### Settings

`Page.Settings.Landing` renders `/settings`, the account and
preferences page:

- **Access** links to API keys, and to user management for the admin.
- **Preferences** owns the persisted System/Light/Dark theme choice (a
  three-button group with `aria-pressed`) and an English/Hindi language
  dropdown (a select-only combobox that flips above its trigger when the Phone
  bottom nav would cover it).
- **Account** provides the logout action.

The Phone bar shows only the brand and the page name. At 600px and wider users
get the theme menu and the profile menu (Settings and Sign
out), so the Settings page stays reachable without a fourth desktop link.
Signed-out login/setup screens keep theme and language controls.

### API Keys

`Page.Settings.ApiKeys` (`/settings/api-keys`) lists keys with name, token hint,
scope, and created/last-used/expiry dates (date-only, UTC; no separate expired
badge), with confirmed revoke. `Page.Settings.ApiKeyCreate`
(`/settings/api-keys/new`) takes name, scope, and expiry (default 90 days),
shows a blocking progress dialog while creating, then a non-dismissible
one-time secret reveal with Copy and Done. The chrome behind both dialogs is
inert; leaving the page discards the raw token. If clipboard access fails, the
token stays selectable. Anonymous visitors go to login.

`Data.ApiKey` owns key metadata types, creation payloads, and decoding.
`Api.ApiKeys` owns list, create, and revoke requests through `Api.Client`.
Copying is a request/result port pair: the create page returns `CopyText`, `Main`
sends a `copyText` request (generation, request id, text), `index.js` uses
`navigator.clipboard.writeText`, and `Main` subscribes to `copyTextResult` before
forwarding `CopyTextResult` back to the active pane.

### Foods

- `Page.Food.Search`
- `Page.Food.Show`
- `Page.CustomFood.List`
- `Page.CustomFood.Create`
- `Page.CustomFood.Show`
- `Page.CustomFood.Edit`

Food search supports manual barcode lookup and camera scanning on compatible
devices. Both use the same local-first API: a local match opens immediately,
while a catalog miss is fetched from Open Food Facts, persisted, and then
opened. The food detail page displays the API-provided import note for a newly
fetched product. Barcode lookup responses decode to
`Api.Foods.BarcodeLookupMeta`. If neither source has the barcode, the existing
not-found state offers the one-off log form and passes the barcode in its URL.
That form then starts with saving the food turned on, because only a saved food
keeps a barcode. Leaving a page that uses the camera stops it: `Main` compares
`Page.usesCamera` before and after a route change. A `404` gets a barcode-specific
not-found message; other failures retain the API error message in the error
banner, while the custom-food action remains available.

`Page.Food.Show` logs a food without scrolling: name and date, one card with
meal, amount, unit and notes, then the portion's calories and macro split, then
Log. Up to two quick amounts sit beside the amount (below it on a phone). They
are the portions the server ranks highest in the last 30 days, or the food's own
portion when there is no history. A history response that arrives late never
replaces an amount the user has changed. Everything else nutritional follows the
Log button.

`View.Nutrients.composition` is the one calories-and-macros block; every screen
that shows a food's nutrition uses it.

### Logs

`Page.FoodLog.Entry` uses the same form card, quick amounts and composition as
logging. It supports viewing, editing quantity/unit/meal slot/notes,
and deleting a log.

Changing the logged time or swapping the item is out of scope.

### AI Chat

`Page.AssistantChat` (`/ai`) turns a message into a card of proposed foods and
logs; [Backend](backend.md) has the contract. The server saves nothing from a
chat: the user saves the card, and the page calls the normal food and log
endpoints.

- The chat model lives in `Page.Model`, not in its pane, so the conversation, an
  unsaved card and a save in progress survive a visit to another page. Reloading
  the page or signing out clears them.
- Rows save one at a time, foods first. Once a food is saved, its logs use the
  saved food; a log is never sent while its new food is unsaved.
- After a timeout, a lost connection or a server error, a row may have been saved.
  **Save all** skips such a row; only its own Retry sends it again.
- Every request and save carries a ticket, and an answer with an old ticket is
  ignored. The card can't change while a reply or a save is on its way.
- After a save the chat adds a "Saved: ..." note and sends it as the user's words,
  so the model never learns to claim that it saved something.
- `Component.ChatRowEditor` edits a row in place of the card, because
  `Ui.Feedback.modalOverlay` can't scroll a long form.
- Model and web text is shown as plain text. Only `https` source pages become
  links (`Data.Food.sourcePage`). A food saved with one shows **Found online** on
  its page, and editing the food keeps it.
- `Component.ChatAttachments` holds the photos and barcode for the next message, up
  to 4 photos a message and 8 a chat. The browser shrinks photos first
  (`photoShrinker.js`). Sent photos stay in memory until **New chat**, because every
  request carries all of them; `Main` revokes a preview once no page shows it.
- A message the server refuses (bad photo, too large) comes back to the composer,
  before anything typed since. Left in the chat, it would make every later request fail too.
- An edit of a saved food lists only what changes, and saving it sends the version
  the chat read. A `409` asks the user to ask again.
- The `requestChatCtx`/`chatCtxReceived` ports supply the date, local time, time
  zone, country and a fresh conversation id when a message is sent.

### Meals

- `Page.Meal.List`
- `Page.Meal.Show`
- `Page.Meal.Create`
- `Page.Meal.Edit`
- `Page.Meal.Form`

Components are edited inside the meal form.

## Design Direction

A functional food diary: mobile first, fast repeat logging, dense but not a
spreadsheet. No landing page and no analytics dashboard. Avoid oversized cards
and text that truncates early.

### Repeat Logging UI

- Empty meal-slot cards should show a compact repeat action when the backend
  finds a recent source slot. Use a single button label with source-date
  context, such as `Log latest from Jun 19, 2026`.
- If no source exists within the lookback window, keep showing the passive
  `No items` state.
- Keep `Add Food` as the path into search and manual selection.
- Recent slot suggestions in the add/search flow are separate from `Log latest`:
  show deduplicated foods and meals used in the same slot recently, so users can
  quickly log a subset without copying the whole prior slot.
- Each recent row offers up to five quantity chips, ordered by how often that
  quantity was logged for the item. Tapping a chip logs that quantity directly;
  tapping the row still opens the full log form for any other quantity.

## Design System

Extend the `Ui/` helpers before styling a one-off. The only literal colours
outside `Ui/Theme.elm` are the document shell (`main.css`, `index.html`,
`index.js`, all equal to a token) and Ringo's own palette in `Ui/Ringo.elm`.
`Ui.Theme.withAlpha` and `transparent` cover derived tones. Type roles follow
design-spec §4 and are in `Ui.Typography`, spacing and radii (§5) in
`Ui.DesignTokens`, and durations (§7) in the `--ui-motion-*` properties of
`main.css`. The local elm-review rule `NoRawDesignValues` rejects raw values.

Tokens (`Ui.Theme.Theme`, light and dark):

- Neutrals: `paper`, `card`, `plate`, `inset`, `divider`, `track`, `text`,
  `text2`, `muted`, `scrim`.
- Status: `dangerFg`, `dangerBg`, `dangerSolid`, `dangerSolidPressed`,
  `onDanger`, `warningFg`, `warningBg`, `successFg`, `successBg`.
- Identity (Lagoon): `accent`, `accentInk`, `accentSoft`, `onAccent`,
  `accentPressed`, `accentDisabled`.
- Macros: `protein`, `carbs`, `fat`.
- Progress levels: `levelFar`, `levelMid`, `levelAlmost`, `levelMet`; over
  target `over1`, `over2`, `over3` and `overText`.

`Ui.Level` owns the level thresholds, calorie status and Ringo's over-target
body. `restingPose` in `Page/Diary/Day.elm` picks his mood for the day.
Selected states (chips, option rows, theme choice, search scope) use
`accentSoft` as the fill and `accentInk` as the text.

Use `Typography.numeral` for standalone numbers. A number inside a
translated sentence keeps the body face.

Control conventions:

- use `Ui.Button.textButton` and `Ui.Button.iconButton` for actions; see
  [buttons.md](buttons.md).
- use `Ui.Input.input`, `Ui.Input.passwordInput`, and
  `Ui.Input.selectDropdown` for form fields.
- keyboard focus uses the 2px `accent` outline; containers that own focus,
  such as the unit-suffix field, paint a 25% accent halo instead. Selected
  controls use the soft accent palette, never a teal chip palette. A field
  group that paints the ring on its container suppresses the inner control's
  global outline so keyboard focus is not painted twice.
- use `Ui.Surface.card`, `Ui.Feedback.emptyState`, `Ui.Feedback.errorBanner`,
  and `Ui.Feedback.loading` for common states.
- use `Ui.Surface.panel` when several related blocks belong under one header:
  the panel owns one plain header and its sub-blocks use plain-text titles
  separated by hairlines. Reserve a headerless `card` for content inside a panel
  or a block that genuinely has no heading. Use `Ui.Surface.section` for a
  single titled block on its own surface.
- use `Ui.Chip.badge` for compact metadata.

Loading skeletons have two layers:

- `Ui.Skeleton` owns the measured primitives: `busy` (one status region per
  pane), `elLine`/`paragraphLine`, `pageHeader`, `field`/`selectField`/
  `searchField`, `row` (via `Surface.staticRow`), `bottomActions`, `stat`,
  `checkboxRow`, `chipRow`/`categoryChipRow`, `icon`, `dot`, `badge` and the
  bar/button helpers. They only describe geometry; they never fetch data or
  know a route.
- Page and component modules own their `skeletonView` recipe. The page's own
  loading branch and `Page.bootstrapView` call the same public function, so the
  boot skeleton cannot drift from the in-page one. The one in-place exception is
  `/search`: its boot skeleton and initial recents body share the
  `searchControlsSkeleton`/`recentsSectionSkeleton` recipes, but the page has no
  page-level pending state, so `isBusy` is always `False` and the sub-skeletons
  stay non-announcing. The food and meal editor recipes live in
  `Component.FoodEditor` and `Component.Meal.Form`; the reusable nutrition card
  lives in `View.Nutrients.skeletonCard`.

Dependency direction is `Ui.Skeleton -> Ui.Page`: the skeleton module may call
`Ui.Page.pageHeaderRaw` so its header geometry matches the loaded header.
`Ui.Page` must not import `Ui.Skeleton`, `Page`, `Component` or route data.
Page-specific copy, conditional sections and route context stay in the page
module.

Rules:

- prefer existing `Ui.*` primitives before building local one-off styles.
- move a pattern into `Ui` or `View` once it is reused or clearly foundational.
- keep page-specific layout in the owning page module.
- do not bypass `elm-ui` with ad hoc CSS-heavy page structures unless the
  browser integration genuinely requires it.

## Tests

Tests live in `frontend-web/tests`. Commands, the keep/delete bar, and the
Chrome DevTools layout harness (`just check-skeleton-layout`, deliberately not
part of `just check-frontend`) are documented in [testing.md](testing.md).
