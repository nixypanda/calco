# Interrupted, corrected and undone imports

Each imported log has a note such as `mfp-import:1a2b3c4d5e6f7a8b`. It identifies the MFP entry, so the importer can tell what is already in CalCo. `import-state.json` in the work folder records what was sent. Don't edit or delete it, and tell the user not to remove the notes.

| What happened | What to do |
| --- | --- |
| Interrupted, or "got no usable answer" | Run the dry run again. It checks the server first and offers only what is missing. An interrupted run needs no new approval if the new dry run contains nothing the user hasn't seen. |
| "Another import seems to be running" | Make sure none is, then delete the `import.lock` file it names. |
| Days skipped because they have other logs | The user logged in CalCo that day, or an older importer did. Adding MFP's entries would count food twice. Leave them out unless the user wants both on that date: `--add-anyway 2025-03-04`. |
| A custom food with that name exists | It may be from an answer that got lost, or another user's. Show the user the choice the script prints: `--reuse-food` or `--create-food`. |
| "Changed by the user in CalCo, left alone" | The user edited the log after the import. It is theirs now. |
| "Deleted by the user in CalCo, not sent again" | To bring them back: `--resend-deleted`. |
| "Already in CalCo with other values" | The local record was lost and the decision changed since. The user can fix them in CalCo, or undo and import again. |
| "In CalCo more than once" | Tell the user which copies to delete. |
| A decision was wrong | Change `decisions.csv`, run `build.py`, then `apply.py`. Affected logs are replaced after approval. |
| Remove everything | `apply.py --undo` is a dry run too. Say clearly that it deletes the logs and custom foods this import created, including logs the user edited since. It leaves all other logs. |
| New API key for the same account | `--new-key`, after the user confirms it is the same account. |
| Another account or server | Use a new work folder. |
| A newer MFP export | Run `prepare.py` with the same work folder. Decisions are kept and only new foods need one. |
