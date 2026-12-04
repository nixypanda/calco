# Phase 7 pilot tools

Evidence tools only. Use a durable `$ART` outside git, separate `$BASE` and
`$CUR` worktrees, copied package caches and dedicated simulator UDIDs.
Never use a user's existing simulator or the normal UI shard runner.

- `audit-pins.py ROOT`: enforce the selected revision's macro-pin policy.
- `check-cache.py ROOT CACHE`: verify all copied checkouts before each build.
- `fixture-recorder.py`: loopback-only fixture, response metadata only.
- `check-fixture.py`: bounded health and owned-child liveness check.
- `run-pilot.sh`: one individually selected method, light/large. Expects the
  variables named at its top. Refuses an occupied port, preserves all results,
  validates the dedicated mini's exact name/UDID and permitted method/port,
  and cleans up only owned child processes. On failure, inspect and shut down
  only the dedicated UDID explicitly before rerunning with a new run directory.
- `check-export.py DIR --revision baseline|current`: verify exported PNG
  media and required names, preserving originals; create copies for review.

All Python invocations use `python3 -I`. No script resolves packages or accesses
a non-loopback endpoint. Xcode builds must use a clean Apple environment and:

```sh
-onlyUsePackageVersionsFromResolvedFile -skipMacroValidation \
-disableAutomaticPackageResolution -skipPackageUpdates
```

Only use the macro-validation skip after both audits pass. Stop on missing
offline dependencies or any attempted fetch. Do not remove the offline flags.
Call `testScreenshotTour` on baseline and `testScreenTour` on current using
their full individual `-only-testing:` selectors. Set `CALCO_VISUAL_QA=1`
through `TEST_RUNNER_` after environment cleaning.

An exit-zero test and inventory check are not visual acceptance. Review every
PNG at original resolution for destination, text size, prompts and secrets.
Preserve failed runs and report reruns. Stop at the pilot budget checkpoint;
these tools do not authorize matrix expansion or acceptance gates.
