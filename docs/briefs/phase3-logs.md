# Plan: P3-14 phone logs and error snapshots

Decisions: `decisions.md` P3-14 (privacy line 2026-10-09; design answers and orchestrator decisions 2026-10-12). No spec or wire change: logs are local to the phone, so nothing goes in `spec/` and no spec adversary runs. Two chats: chat 1 builds (briefs A then B, in order) and runs the gate; chat 2 runs the exit review (`meshkit-code-reviewer`, effort high, with privacy as a focus) and the fixes.

## Goal
When something goes wrong on the phone (P3-13: a lost text, a link that stays down, a slow read), the phone holds a record of what happened, where and why, that the user can view and share. Nothing in it can leak a text, a key, a PIN or a location.

## Privacy by construction (the rule every part follows)
- An event is a closed, typed value. No event field is a free `String`, `Data`, coordinate or full node number. Allowed field types: `NodeTag` (last 4 hex characters of a node number, `!f1b1cefe` -> `cefe`), the 64-bit message id (hex), byte sizes and counts, durations and ages, attempt numbers, enum states, and `DiagnosticCode` (a short `[a-z0-9_.]` code built from a string literal or a known error case).
- Errors become codes (`transport.connect_failed`, `envelope.bad_tag`, ...), never `localizedDescription` or `String(describing:)`. An unknown error becomes `other.<TypeName>` (the type name only).
- Session's free-text `.log` strings are never stored (they hold full node ids and, for firmware log records, the node's own log text). Session gains a typed note next to them.
- Positions: only "present or missing" and the age in seconds. Never lat, lng, altitude or a grid.
- Not logged at all: message text (also SOS text), crew key and anything derived from it (PSK, key id), invite, PIN, channel name, node long/short names, peripheral UUIDs.

## Storage and limits
- Folder: its own folder next to the app data (`MeshKitDemo-Logs`, `MeshKitDemo-Simulated-Logs`), file protection "until first user authentication", excluded from backup, `0700`. Leaving a crew does not touch it; "Delete logs" and `-SimReset` (simulated folder only) do.
- Rolling log: JSON Lines segments, one per UTC hour (`log-YYYYMMDD-HH.jsonl`). Segments that ended more than 48 h ago are deleted; the total is also capped at 4 MB (oldest segments first).
- Error snapshots (incidents): an error-level event, or the user's "Save snapshot now", opens one. It holds the events from 5 min before (from memory) until 1 min after (on the monotonic clock), at most 2000 events. Further errors inside an open snapshot join it. Files `incident-<wallMs>-<trigger>.jsonl`; the newest 10 are kept. A snapshot still open when the app goes to the background is written as it is, marked incomplete.
- Time: every event has wall time (ms since epoch), monotonic ms since launch, a launch id (random, per launch) and a sequence number. Windows use monotonic time; retention uses wall time.

## Performance
`record(...)` is called on the main actor and must not block: it stamps the time and hands the event to a bounded stream. An actor batches writes off the main thread (every 2 s or 200 events, and on `flush()` when the app goes to the background). The in-memory buffer holds at most 5 min or 2000 events. A store write failure never throws to the caller and never records an error event (no loops); it bumps a counter shown in the Logs view. A benchmark test (skipped unless `MESHKIT_BENCH=1`) prints the cost per event and bytes per event; the orchestrator runs it once and logs the numbers. On-phone cost stays UNVERIFIED until the hardware session.

## Parts
- **A, MeshKit** (`docs/briefs/phase3-logs-a-meshkit.md`): `Sources/MeshKit/Diagnostics/` (event model, redaction types, mapper from MeshKit events, recorder actor, file and in-memory stores, line format, export), Session typed notes, meshctl switch updates, tests including a leak test over a full simulated run.
- **B, App** (`docs/briefs/phase3-logs-b-app.md`): folder, recorder set-up, `os.Logger` mirror, hook points in `MeshRuntime`, Status tab "Logs" section (save snapshot, list, view, share, delete), Debug panel test error.

## Done when
`tools/check.sh` passes on the committed tree, the app builds with 0 warnings, the leak test passes, and the Simulator shows a snapshot made by the Debug panel and the manual button, with its lines readable and Share opening a sheet. Everything on the real phone stays UNVERIFIED (write cost, file protection while locked, background flush, real link-down snapshots).
