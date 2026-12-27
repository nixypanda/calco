# CalCo QA Runbook

Run the same checks on the web and native clients. Data, state changes and
failures are shared; routes and controls aren't. Tagging, recording and cleanup
follow the [family QA rules](../../co-design/testing.md#manual-qa).

## Setup

- Start the clients as in [Local Development](local-development.md), against a
  non-production backend. Never reset or reseed its database.
- Use a quiet date and slot. Note the baseline totals, goals and enabled slots.
- Create a custom food with brand `CalCo QA` and, per 100 g, **200 kcal,
  10 g protein, 20 g carbs, and 8 g fat**. Keep those values for the log and meal
  checks unless the flow calls for a temporary change.

| Client | Destinations and platform checks |
| --- | --- |
| Web | Phone (375 × 667), tablet (768 × 1024), desktop (1440 × 900). Vary the preset between flows and cover all three. Check browser Back, direct routes, reload, and console errors. Use iOS Safari for safe areas and browser chrome. |
| Native | Small iPhone and an iPad in portrait and landscape. Check native Back/Cancel, tabs, sheets, focus, and session restoration on relaunch. |

Repeat the diary, search, logging and delete flows at each size before signing
off.

For the native login server preference, edit **Server**, terminate the app
without signing in, then relaunch without `CALCO_API_BASE_URL`: the exact text
must remain. Repeat after a rejected login and with empty/unfinished input.
Changing to a different server must not prefill the previous server's
credentials. An explicit environment override takes precedence without
replacing the remembered edit.

## Shared journeys

| Flow | Expected outcome on both clients | Platform variations |
| --- | --- | --- |
| **1. Sign in and sign out** | Invalid credentials show a recoverable error without showing private data. Valid sign-in opens Diary. Verify session restoration and that sign-out or expiry clears account-specific views and returns to sign-in. Verify a rejected session can sign in again. | Web: try direct `/home`, `/library`, `/settings` while signed out and `/admin` as a normal user; verify English/Hindi and document `lang`. Native: relaunch against the same server; if checking server switching, use a separate test server and verify its session/data are isolated. |
| **2. Diary, date, and nutrition** | Move between today, previous/next day, and a historical calendar date. Date, entries, goals, and totals agree. Canceling the picker changes nothing. Check empty meal slots, per-slot totals, and day nutrition details where exposed; returning from a child screen preserves the day. | Web: URL date and browser navigation agree with visible state. Native: calendar sheet and typed navigation retain the selected day. |
| **3. Goals and preferences** | Invalid goals (calories inconsistent with `protein × 4 + carbs × 4 + fat × 9`) cannot save. Valid goals and enabled meal slots survive a fresh load. Disabling a slot does not hide its existing historical entries. Restore both settings. | Use each client's Settings surfaces; don't require identical field or button placement. |
| **4. Custom food** | Blank or invalid fields prevent creation. Create the tagged food, verify nutrition per 100 g, edit name/category and add a serving conversion where exposed. Freshly reopen and verify persistence. Leave the food for later flows. | Check cancel/back without writing; where dirty-edit guards exist, verify the form stays intact when choosing to keep editing. |
| **5. Search and first log** | Search a known catalog food, check category suggestions where exposed, find the QA food under Custom, and review no-results recovery. Log 100 g with the run tag from Breakfast; the originating date and slot survive the trip, and totals rise by exactly the fixture amounts. Verify History and slot recents; check quick-add where available. | Web: verify route context. Native: dismiss or return from the logging task and verify the originating Diary date and slot. |
| **6. Barcode** | Manual lookup handles an unknown code and offers ad-hoc logging. A local match opens the correct food. On a live backend with Open Food Facts, test a non-local known hit, first-import feedback where shown, and subsequent local lookup. | Web: scan a real EAN/UPC with a compatible camera and confirm capture stops on match/cancel. Record unavailable hardware as **not run**. Native: on simulators, type a known code and verify the portion sheet opens with “Imported from Open Food Facts”; type an unknown code and verify “No food found for that barcode.” with **Enter manually**. Test scanning on a supported physical iPhone or iPad; otherwise record camera scanning as **not run**. Verify permission is requested only after tapping Scan. Test EAN-13/UPC-A, EAN-8, and UPC-E: two matching detections within 1.5 s stop capture, fill the code, and look it up. Verify Cancel, leaving the Barcode scope or screen, and backgrounding stop capture. Denied permission offers Open Settings; typed lookup is always available. |
| **7. Edit, snapshot, delete** | Change the QA log from 100 g to 50 g, move Breakfast → Lunch, and edit notes. Check **100 kcal, 5 g protein, 10 g carbs, 4 g fat** for its contribution. Change source food name or nutrients and confirm the existing log still shows its original snapshot; restore the source nutrients. Cancel delete first (no change), then confirm and verify baseline totals. | Use each client's confirmation UI. Check unchanged/reverted Save gating where exposed. |
| **8. Meals** | Create a tagged 100 g meal with 100 g of the QA food; preview should match its nutrition. Edit and reopen. Log a portion from Diary; all components appear atomically with correct snapshots and scaled totals. Delete the generated logs before deleting the meal. | Check Web routes or native Library/Meals navigation. If a fixture simulates missing ingredients, verify clear feedback and that the recipe can be repaired or deleted. |
| **9. Repeat and retry** | Seed a tagged previous-day slot; repeat it into an empty slot. Check source date, quantities, units, notes, and snapshots. One confirmation submits one batch; cancel sends nothing. For a controlled failure, verify error feedback, retained input and explicit retry with no silent resubmit. An ambiguous success followed by a manual retry may duplicate a log ([decision](decisions/2026-11-20-no-replay-protection.md)); clean up the source, copies, and any duplicates. | Use a controlled fixture/proxy for fault injection, not a shared backend outage. Check recent-item quick logging separately from copying a whole slot. |
| **10. Ad-hoc logging and assistant** | Where shipped, log without adding a catalog food; if saving as food is approved, verify the separate catalog and diary outcomes. For an enabled assistant, edit a card in the AI chat before saving: the card or a new chat must not save or log. Verify the disabled or unavailable state is understandable. | Check each client's exposed entry points. |
| **11. Personal API keys** | Create a short-lived test key with minimal scope. Verify the secret is shown only at creation, dismiss it, then revoke the named QA key and verify it no longer grants access. Do not capture secrets in logs or screenshots. | Web: Settings → API keys. Native: open API Keys from Settings; verify dismiss/discard paths, including when the secret has not been copied. |

### Web-only admin

Verify an admin lands on Diary and can use the normal routes, and reaches
`/admin` from the top bar (tablet/desktop) or Settings (Phone). A normal user
sees neither entry and is redirected from `/admin` to Diary. The admin's own
account offers no Disable action. Exercise user-list/details and form
validation. For a full regression, create a tagged test user, reset only that
user's password, confirm the old password is rejected, then check disable and
re-enable. Leave the tagged user disabled and record it because user deletion
is unavailable. Never modify the seed admin or normal test user for this flow.

## Layout, accessibility, and failure states

### Native Diary

- Swipe a row to reveal Delete; also try full swipe and the long-press menu
  Delete. One DELETE is sent immediately: the row disappears, totals update and
  Nutrition for that date disables, with no Undo window; use fixture counters.
  A failed DELETE restores the row with Retry and never retries automatically.
  Retry during a date change sends nothing; settled off-date Retry uses the
  captured date. Another date's Nutrition still works.
- Long-press: Edit pushes the editor; Move to lists enabled slots in order,
  excluding the current slot, and highlights the moved row. Copy to Today
  keeps the historical date and writes the copy once. Copy is hidden on Today
  and ad-hoc rows; busy rows have no actions.
  Check meal and unslotted rows too; no Move menu with no eligible destination.
- Swipe horizontally anywhere except a log row to change day; row and full
  swipes never change it. A swipe that starts on Add Food, Log latest, the date
  title or Previous must page without activating that button. A forward swipe
  at Today rubber-bands and snaps back; with Reduce Motion on nothing moves
  and the incoming page fades in place instead of sliding. Day paging is off
  while VoiceOver runs; on the date button, swipe up/down adjusts the day and
  double-tap opens the picker. Hold the fixture read: the date header stays
  above `diary.skeleton`, with one Loading label and no stale summary, rows or
  actions.
- Check compact summary, macro toggle and Nutrition/More at normal and AX3
  sizes, light/dark, small iPhone and iPad portrait/landscape. Pushed editors
  and reports have no Diary toolbar or empty large-title gap. Check 44 pt
  controls, wrapped names, visible move highlight, and the last row/Add Food
  scrolling clear of the tab bar.
- On hardware, check the remaining haptics (day paging, macro selection, failed
  submit), plus VoiceOver Delete actions, nested Move, loading label and Retry
  focus/announcements. Record these as not run when only a simulator is
  available.
- An in-flight delete is cancelled on sign-out; the server may already have
  received it. No durable queue exists, so a foreground kill does not replay
  unfinished requests.

### Native iPad layout

- Landscape Diary: check the day fills the screen at its maximum width, with no right pane
  until Nutrition (toolbar button), Add Food or a log editor opens. Open Nutrition, Add Food and a log editor and confirm each appears in the right pane;
  change day and confirm Add Food and a clean log editor close.
- Library: choose one food, then another, and confirm each detail loads.
- Diary search button: confirm it sits at the bottom right, opens Search for
  the day on screen, and that focusing the field shows the scopes.
- AI: send a message with a photo and a barcode, open all nutrients, edit a row,
  save, and confirm the entries appear in the Diary. Then ask to change one
  nutrient of a saved food and confirm only that value changes.
- Rotate with an editor open: in portrait it stays a page with Back; in
  landscape it shows in the pane with Cancel. Entered values remain.
- Leave an unsaved AI card, switch to another tab and back, and confirm it
  remains.

On both clients, verify menus, fields, loading/error/empty states, and
confirmation actions stay readable and reachable at small and large sizes.
Exercise keyboard/focus order, system text scaling, light/dark appearance, and
reduced motion where supported. Recover from a controlled failed search/load
without losing the current date or unsaved input.

- **Web:** throttle the network and reload Diary, forms, Library, Settings, and
  detail pages. Verify the 58 px top bar, first row, and reserved phone bottom
  navigation do not jump; tablet has no bottom nav. Check 200% zoom and Safari
  safe areas, including browser chrome shown and hidden.
- **Native:** check large Dynamic Type, VoiceOver labels/order, compact phone and
  iPad landscape layouts. Verify sheets scroll, keyboards do not hide the
  primary action, and navigation transitions do not reset the active flow.
  See [Native Design](ios-design.md) for native interaction conventions.

## Automation

Automation doesn't replace live-backend or device checks. See [Testing](testing.md).

**Web layout:** `just check-skeleton-layout --viewport phone|tablet|desktop`.
Accounts and options are in
[Browser Layout Harness](testing.md#browser-layout-harness).

**Native fixture:** The critical UI suite uses the isolated Test app and
loopback-only in-memory fixture (no backend or database). Run the contract and helper
tests, then run only the focused journeys you need:

```bash
just test-ios-scripts
python3 frontend-ios/UITests/NativeCompletionQAMockServerTests.py
just test-frontend-ios-ui ios:mini \
  --only-testing CalCoUITests/CalCoCriticalJourneysUITests/testDiarySwipeDeleteCommitsImmediatelyAndFailureOffersRetry
```

Never point two simulators at one fixture. Runner options and the credentialed
setup are in the [native README](../frontend-ios/README.md#tests). Check the
result bundle for skips; a build or unit run isn't coverage.

## Cleanup

Delete tagged logs first (including meal logs, copies and retry duplicates),
then meals and foods. Revoke test keys, restore goals and slots, check the
totals are back to baseline, and leave any tagged user disabled.
