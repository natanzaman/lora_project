# Exit review brief: Phase 4a field instrumentation (2026-10-13)

Reviewer: `meshkit-code-reviewer`, Opus, effort high (no `Crew/` or wire change). Build folder `.build-review/`. Read each named file once, then report. Do not edit the repo.

## Scope
`git diff 27e1518 2695f6c -- App/ Sources/ Tests/ tools/` (commit 2695f6c on main; the tree is clean, so the working tree equals 2695f6c). Run `git diff --stat` first. Leave out `docs/`, `plan.md`, `decisions.md` except where named below.

What the batch should do: `docs/briefs/phase4a-field-instrumentation.md` (the plan) and the implementer briefs `docs/briefs/phase4a-A.md` to `-D.md` (read all five). Decisions: `decisions.md` P4-4, P4-5, P4-6, N53, N54 (grep for them; read only those entries). Standing secrets and privacy rules: `docs/hardware.md`.

Already known, confirmed by the orchestrator, do not report again (they go to the fix batch as they are):
1. N53: the field-test `CoreLocationProvider` has `distanceFilter` 5 m.
2. `tools/field_report.py` counts known-but-unused kinds as "skipped lines".
3. `field_report.py`'s all-packets hops histogram counts a crew text twice (`packet_heard` + `incoming_text`).
4. N54: held `node_stats` is not flushed.

## Focus
1. **Privacy (highest):** no coordinate, name, text body, key, PIN or crew secret in any new log line, in `app-state.json`, in meshctl `--json` output, or in `field_report.py` output. `PositionAccuracySampler` must not leak a coordinate (including through a rounded distance that could reconstruct a position, an error string, a `description`, or a `Codable` field). The held phone fix (P4-6) stays in memory only and is dropped when field-test mode turns off, the scene goes inactive, the link drops or the crew is left. Check that `packet_heard` from/node tags use the same redaction as the existing kinds.
2. **Field-test mode lifecycle (P4-6):** the provider runs only while switch on + link ready + scene active; every path that ends one of those stops it (including leaving a crew, a crew switch, a reconnect, app relaunch with the switch persisted). No path where the selector's provider and the field-test provider stop or start each other. `fieldTestMode` defaults off and decodes from old `app-state.json` files.
3. **DiagnosticFieldTracker:** rate limits are right at their boundaries; the TX-queue lowest-`free` in a suppressed stretch is never lost (the 1.1 s flush in the app, and on disconnect / leave); no unbounded growth; thread-safety where the app calls it.
4. **Log format compatibility:** old log lines (no `hops` on `incoming_text`) still decode; new kinds round-trip; the mapper does not drop or double-log an existing kind. `packet_heard` excludes the phone's own node (P4-5).
5. **meshctl `send-text --count/--every/--json`:** argument bounds and the length check before connecting; no real device opened in tests; timing and cancellation of a burst; the JSON output shape and error lines.
6. **`tools/field_report.py`:** parsing robustness on malformed or truncated lines, percentile and histogram math (nearest-rank), and that it is stdlib only. Items 2 and 3 above are known.
7. Tests: do the new tests actually test the rules they name (not just the happy path), and are any of them timing-sensitive under parallel load?
