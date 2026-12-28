# Interrupted, corrected and undone imports

Each imported log has a note such as `mfp-import:1a2b3c4d5e6f7a8b`. It identifies the MFP entry, so the importer can tell what is already in CalCo. `import-state.json` in the work folder records what was sent. Don't edit or delete it, and tell the user not to remove the notes.

| What happened | What to do |
| --- | --- |
| Interrupted, or "got no usable answer" | Run the dry run again. It checks the server first and offers only what is missing. Show it and get approval for its new code, as always. |
| "Another import to this server is running" | Wait for it. Never run two at once. |
| Days skipped because they have other logs | The user logged in CalCo that day, or an older importer did. Adding MFP's entries would count food twice. Leave them out unless the user wants both on that date: `--add-anyway 2025-03-04`. |
| A custom food with that name exists | It may be from an answer that got lost, or another user's. Show the user the choice the script prints: `--reuse-food` or `--create-food`. |
| "Changed by the user in CalCo, left alone" | The user edited the log after the import. It is theirs now. |
| "Deleted by the user in CalCo, not sent again" | To bring them back: `--resend-deleted`. |
| "Already in CalCo with other values" | Their note matches but their contents do not: the user edited them, or the decision changed after the local record was lost. They are left alone. The user can correct them in CalCo. |
| Logs "with an import note that this import did not send" | Usually copies the user made in CalCo, which copies notes too. They belong to the user and are never changed or removed. |
| "Imported from an earlier export, but missing or changed in this one" | A newer export differs for that day. The earlier logs stay and new ones are held back, so nothing doubles. If the user prefers the new export for a day: `--remove-earlier 2025-03-04`. |
| A catalog food "has changed" or "no longer exists" | Run `build.py` again, and show the user the new difference or choose another food. |
| A decision was wrong | Change `decisions.csv`, run `build.py`, then `apply.py`. Affected logs are replaced after approval. |
| The local record is lost | Run `apply.py` with the same work folder and decisions first. It recognises the logs it sent. Only then can `--undo` remove them. |
| Remove everything | `apply.py --undo` is a dry run too. Say clearly that it deletes the logs and custom foods this import created, including logs the user edited since. It leaves every other log, and any custom food the user has logged too. |
| New API key for the same account | `--new-key`, after the user confirms it is the same account. |
| Another account or server | Use a new work folder. |
| A newer MFP export | Run `prepare.py` with the same work folder and every file of the new export. Decisions are kept and only new foods need one. |
