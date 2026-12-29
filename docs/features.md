# Features

The core loop:

```text
search or describe food -> log quantity -> snapshot nutrients -> review the day
```

CalCo is a simple food tracker, not an analytics or trend platform. How things
work is in [backend.md](backend.md), [frontend.md](frontend.md) and
[ios-design.md](ios-design.md). Differences between web and iOS are in
[frontend-parity.md](frontend-parity.md).

## What it does

- **Find food:** search by name, brand, category or barcode. A barcode that
  isn't in the catalog is looked up in Open Food Facts; if it isn't there
  either, you can add the food by hand.
- **Custom foods:** create, edit and delete your own, with servings and a
  barcode. Everyone on the instance can see them; only you can change them.
- **Log:** quantity, unit, meal slot and notes, on any day. Nutrition is
  copied into the log, so later food edits don't change history.
- **Repeat:** recent items per slot, last-used quantity and unit, and "Log
  latest" for a whole slot. Old history beyond the lookback window is ignored.
- **Meals:** reusable recipes made of foods. Meals can't contain meals.
- **Review:** the day's calories and macros against your goals, and every
  tracked nutrient on the details page.
- **AI chat:** describe a meal, or send photos or a barcode, and get a card of
  proposed foods and logs. Nothing is saved until you save it.
- **iOS widget:** calories, macros and Ringo for today, in small and medium;
  medium adds the calories of the last 7 days. It is push-only: an edit made on another device appears the next time the app
  is opened.
- **Accounts:** several users, one admin, and personal API keys for scripts and
  MCP clients ([api-access.md](api-access.md)).
- **Catalog imports:** USDA, Open Food Facts India, IFCT and INDB, from the
  command line ([imports.md](imports.md)).

## Backlog

- [ ] Change my own password, without an admin reset.
- [ ] Export my logs and custom foods.

### Search

- [ ] Rank foods I have used before ahead of equally relevant ones. This is
  about ties, not about putting history before the catalog: the search scopes
  already cover history.
- [ ] Show exact barcode, exact name and recent matches apart from fuzzy ones.
- [ ] Rank foods used in the current meal slot higher.
- [ ] Web: find foods and saved meals in one search, as iOS does
  ([parity gap 5](frontend-parity.md#5-web-meals-in-search)).

### Widget

- [ ] Tap the widget to open today's diary.
- [ ] A Lock Screen widget (`accessoryRectangular`).
- [ ] Fresh data without opening the app: the widget fetches with a read-only
  API key kept in a shared Keychain group.
- [ ] A Log button in the widget.

### Ringo

- [ ] Decide whether people can turn off Ringo's over-target reactions (the
  fuller and stuffed poses). It would be a diary preference.

## Not planned

- Editing quantity, unit or slot inline in the diary: too cluttered on small
  screens, and the side-by-side layout already makes it quick on large ones.
- In AI chat: editing or deleting diary logs, saved chat history, streamed
  replies.
