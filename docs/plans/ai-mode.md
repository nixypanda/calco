# CalCo AI mode: chat, web food lookup and proposed changes

**Status:** all steps done. The full native iOS UI suite has not been run on it.
**Goal:** type "two rotis and dal for lunch, and add my protein bar" in CalCo, check one card, tap Save.
**Scope:** CalCo only, on `main`. Personal use for now. Backend first, then designs for the owner to choose from, then iOS and web.

## Decided
- Our own tool loop in `backend/src/assistant`, not Rig or an OpenCode server. Model replies aren't streamed.
- Model: OpenCode Go through the existing config. Send one stable `x-opencode-session` per conversation; today `llm/openai.rs` sends a new one per request.
- Search: Tavily, behind a port so Exa can replace it. The backend never opens result URLs itself.
- The assistant never saves. Apps save through `/foods/custom`, `/logs` and `/logs/ad-hoc`. No replay protection, per the existing decision record.

## Safety rules
- Page text goes only to a separate extractor call with no tools, chat history or diary data.
- Code checks that quotes exist in the page, converts serving to 100 g, kJ and salt, and refuses ml without a density or missing required nutrients.
- These checks prove copying, not correctness, so the card shows product, basis, source link and quotes.
- Names and web values are untrusted data, shown as plain text. The user ID comes from the session.
- Cap steps, tokens, searches per message and per day, and the whole turn at about 90 s.

## Backend steps
1. [x] Copy this plan to `docs/plans/ai-mode.md` and commit it, so anyone can pick it up.
2. [x] Stop logging model answers: `llm/openai.rs`, `infra/food_draft/`, `infra/catalog.rs`, `app/food_draft.rs`.
3. [x] Add search config: provider, key file, daily limit, NixOS options, and lookup and chat flags on `/ai/food-assistant/status`.
4. [x] Migration: optional `source_url` on foods, carried through the food API and MCP.
5. [x] `POST /ai/food-lookup` with name, brand and country: Tavily adapter, extractor, checks, up to 3 matches.
6. [x] Private trial script, outside the repo: about 50 known foods. Stop and talk if under 60% are usable, or over 5% are more than 20% wrong with no warning. Results stay private.
7. [x] Tool calling in the model client: malformed arguments, parallel calls, cut-off replies, reasoning passed back, limited retries.
8. [x] `POST /ai/chat`: tools `search_foods`, `get_food`, `list_logs`, `list_recent_items`, `find_food_online`, and `propose_changes`, which ends the turn with one list. A log row can refer to a new food in that list.
9. [x] Tests for hostile pages, wrong-column labels, limits and ownership, using fake providers. Update the API, architecture and deployment docs.

## Designs, then the owner's decision
10. [x] Local HTML mockups for iOS and web: (a) a distinct AI tab, with Search moved to a Diary action button; (b) the AI tab with the Search tab kept; (c) an AI button on the Diary. Each shows chat, the change card, a partly failed save, and dark mode.
    In `co-design/reference/mocks/calco-ai.html`.
11. [x] Owner picked (a), with one change: Search is a round magnifying-glass button with no text, floating at the bottom right of the Diary above the tab bar.

## Apps, after the pick
12. [x] iOS: chat and change card, reusing parts of `FoodAssistant.swift`. Rows can be edited, removed and retried one by one.
13. [x] Web: the same, reusing parts of `FoodAssistant.elm`, with English and Hindi text.
14. [x] Both: keep `source_url` when a food is edited, and show a "found online" label.

## Needed from the owner
- Nothing now. The Tavily key is in place, and trial foods come from published labels. Keep all trials well under 100 search credits; replay saved pages to tune.

## Not in this version
Editing or deleting logs by chat, saved chat history, streamed replies, StretchCo.
