# Interrupted, corrected and undone imports

Each imported log has a note such as `mfp-import:1a2b3c4d5e6f7a8b`. It identifies the MFP entry, so the importer can tell what is already in CalCo. `import-state.json` in the work folder records what was sent. Don't edit or delete it, and tell the user not to remove the notes.

| What happened | What to do |
| --- | --- |
| Interrupted, or "got no usable answer" | Run the dry run again. It checks the server first and offers only what is missing. Show it and get approval for its new code, as always. |
| "Another import to this server is running" | Wait for it. Never run two at once. |
| Days skipped because they have other logs | The user logged in CalCo that day, or another importer did. If the notes of those logs start with `imported_from=myfitnesspal`, they are the same MFP entries from CalCo's earlier importer: never add them again. Adding MFP's entries would count food twice. Leave them out unless the user wants both on that date: `--add-anyway 2025-03-04`. |
| A custom food with that name exists | It may be from an answer that got lost, or another user's. Show the user the choice the script prints: `--reuse-food` or `--create-food`. |
| A custom food "was changed in CalCo since the import" | The user edited it, so it is not overwritten. A correction, or a newer export with other amounts, gives it new values. Give it a new `food_name` and use `--create-food`. The user's version stays. |
| A custom food "uses an existing food" | It was linked with `--reuse-food`, so the import can't change it. Give it a new `food_name` and use `--create-food`. |
| Custom foods "that an interrupted run may have left behind" | Their creation got no answer. Ask the user to look for them in CalCo and delete any they don't want. |
| "Changed by the user in CalCo, left alone" | The user edited the log after the import. It is theirs now. |
| "Deleted by the user in CalCo, not sent again" | To bring them back: `--resend-deleted`. |
| "Already in CalCo with other values" | Their note matches but their contents do not: the user edited them, or the decision changed after the local record was lost. They are left alone. The user can correct them in CalCo. |
| Logs "with an import note that this import did not send" | Usually copies the user made in CalCo, which copies notes too. They belong to the user and are never changed or removed. |
| "Imported from an earlier export, but missing or changed in this one" | A newer export differs for that day. The earlier logs stay and new ones are held back, so nothing doubles, even with `--add-anyway`. If the user prefers the new export for a day: `--remove-earlier 2025-03-04`. If the new export is right everywhere: `--remove-earlier all`, which leaves days outside that export alone. Naming a day outside it removes all of that day's imported logs. It removes nothing on a day where some new entries can't be added; the output says why. |
| "Imported logs of the same food and amount are missing from this export" | The user may have corrected a date in MFP. New entries of that food wait until every listed **imported** day is settled. Ask about each. Moved or deleted in MFP: `--remove-earlier` with that day. Eaten then too: `--keep-both` with that day. If the new export simply starts later or ends earlier than the old one: `--keep-both all`, which covers only the days outside it and is not remembered for the next export. |
| "An entry it may have become is NOT added in this run" | Removing the log could lose food that moved to a day the run skips. Show the user both days before they approve. |
| "Days with imported logs that neither this export nor the local record knows" | Usually the local record was lost and the export is newer. Restore `import-state.json` if possible. Otherwise the user compares the day and deletes the old logs in CalCo. `--keep-both` only if they confirm the new entries are different food. |
| "May have left two logs" | An answer got lost and the user edited the new log. They delete the one they don't want in CalCo, then you run the dry run again. |
| A catalog food "has changed" or "no longer exists" | Run `build.py` again, and show the user the new difference or choose another food. |
| A decision was wrong | Change `decisions.csv`, run `build.py`, then `apply.py`. Affected logs are replaced after approval. |
| The local record is lost | Run `apply.py` with the same work folder and decisions first. It recognises the logs it sent. Only then can `--undo` remove them. |
| Remove everything | `apply.py --undo` is a dry run too. It can't be limited to some days. Say clearly that it deletes the logs and custom foods this import created, including logs the user edited since. It leaves every other log, and any custom food the user has logged too. |
| New API key for the same account | `--new-key`, after the user confirms it is the same account. |
| Another account or server | Use a new work folder. |
| A newer MFP export | Run `prepare.py` with the same work folder and every file of the new export, without the old files. Days it doesn't cover stay as they are in CalCo. Decisions are kept and only new foods need one. |
