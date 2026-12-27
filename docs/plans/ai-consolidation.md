# Move all CalCo AI features into the chat

**Status:** built on `feat/ai-mode`. The full iPhone UI suite passed except two diary day-swipe tests that already failed before this work; both have since been fixed and pass on their own.

**Goal:** the AI chat does everything the old AI forms did, plus barcodes. Nothing goes into your diary or custom foods until you tap Save.
**Not changing:** search, its scanner, recents, Log latest, and the manual forms.

## What the review changed
- **The first migration could have deleted data.** I reproduced it on a small test database: rebuilding a table that way deleted its child rows, which here means nutrients, servings and categories. We now add a column instead.
- **Removing the old AI code would have switched chat off**, because chat's on/off status depends on it. We move that first.
- **Old app versions may break.** That's fine: backend, web and iOS change together, with no compatibility work.
- **Photos are tested first**, because we have no proof yet that the current model handles photos and tools together.

## Decided
1. **Barcode found only on the web:** may the product name come from that page? Yes, with a "check this is the right product" warning.
2. **Search scan finds nothing and you pick manual entry:** should the food keep the barcode? No, because manual paths stay as is. The next scan would miss again.
3. **Two of your foods share a barcode:** which one opens? The one you updated last.

## 1. Test photos first
- Send label photos with tools to the current model through a small private script. Measure accuracy and tokens per photo.
- Use that to set photo size, the token limit and the per-chat cap (target: 4 per message, 8 per chat). Stop and talk if it fails.

## 2. Foods and barcodes (backend)
- Add a `custom_barcode` column, used only by custom foods. No table rebuild. Test on a copy of the real database and compare row counts.
- Treat 12-digit and 13-digit versions of a barcode as the same code.
- A scan opens your own food first, then a catalog food, and never another user's custom food.
- Updates replace the barcode like every other field, so the manual edit forms and MCP carry it through unchanged.
- Add an optional "last updated" check to the update endpoint. A stale edit gets a 409 and changes nothing. This is an integrity check, not replay protection.

## 3. Chat (backend)
- The AI sees every nutrient, category, serving, default portion and barcode, with correct units (mg, not g).
- It sends only what changes. The server merges that into the full food or entry. Entries get ids too, so changing one row can't drop nutrients from another.
- **Editing a saved food:** only foods you own. The card shows old and new values, entries on the same card use the new values, and the edit saves first. If it fails, its entries wait.
- **Any food you don't own:** the AI offers your own corrected copy, keeping its barcode.
- One-off entries and new foods accept every nutrient. New foods also get categories, a default portion and units such as slice.
- Each row can carry assumptions and a "from photo" label. A web value you correct is marked as changed and loses its old quote.
- Photos are sent as their own list, apart from messages, so they last until New chat. They are never stored. Rate limits apply before a photo upload is read, and a photo with no text is allowed.
- **Barcode order:** CalCo, Open Food Facts, web, then ask for a label photo. A web page must contain the barcode. The AI may see one short product name from it, marked untrusted, and no other page text. The web step has its own time limit.
- As with scanning today, an Open Food Facts match is cached in the shared catalog before Save.

## 4. Check accuracy
- Compare about 20 real label photos through chat and the old form, before building the apps. Stop and talk if chat is worse.

## 5. iOS, then web
- Plus button: take photo (iOS), choose photos, scan barcode, type barcode. Photos are shrunk before sending and kept after a failed send.
- A scanned food attaches to the message. An unknown barcode is sent as its number.
- Rows show calories, protein, carbs and fat, with a chevron for all nutrients. Assumptions are always visible.
- The row editor can also add a missing nutrient or serving, and change categories, default portion and barcode, because the old review form that did this is going away.
- Web text in English and Hindi.

## 6. Remove the old flow
- First move the code chat shares with it, and make AI availability depend on chat.
- Remove "Create with AI" and "Log with AI" and their screens, with no redirects. Remove `/ai/custom-food/draft` at the same time.
- Update the docs, including proxy upload size and timeout settings, and copy this plan to `docs/plans/ai-consolidation.md`.

## Tests
- Migration keeps every row; editing a food in the manual forms keeps its barcode; 12 and 13 digits match; scans never open another user's food; two edits at once can't overwrite each other.
- Merging never drops a nutrient; edit plus entry on one card; a photo older than 20 messages still works; hostile labels and pages; every barcode fallback.
- Chat stays on after the old code is removed.
- iOS: selected UI tests only. I'll ask before any full native UI run.

## Out of scope
Editing or deleting diary logs by chat, saved chat history, streamed replies.
