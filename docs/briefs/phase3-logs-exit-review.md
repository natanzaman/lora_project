# Brief: P3-14 phone logs, exit review

Agent: `meshkit-code-reviewer`, Opus, effort high (no `Crew/`, spec or wire-format change; logs are local to the phone).

## Scope
Review commit a8c5448 (base 458e316). Get the diff with:

    git diff 458e316 a8c5448 -- . ':!spec/' ':!Sources/MeshProto/' ':!docs/' ':!plan.md' ':!decisions.md'

Read each named file once, then report. Context (read, do not review): `docs/briefs/phase3-logs.md` (the plan and the privacy rule), `-a-meshkit.md`, `-a2-caps.md`, `-b-app.md`; the P3-14 and N44 entries in `decisions.md` (N44 lists known gaps: no SOS / leave-crew kinds, unlogged `checkNode` early returns, the stand-in `.packetResult` for the rolling-log pause; do not re-report them unless the fix is wrong in a way N44 does not say).

## What changed
- `Sources/MeshKit/Diagnostics/` (new): `DiagnosticEvent` (closed `DiagnosticKind`), `DiagnosticRedaction` (`NodeTag`, `DiagnosticCode`), `DiagnosticMapper` + `DiagnosticOutboundTracker` (MeshKit events to diagnostic events), `DiagnosticLog` actor (non-blocking `record`, 2 s / 200-event batches, hourly JSONL segments, 48 h + hard 4 MB cap, snapshots 5 min before / 1 min after / 2000 events / newest 10, export), `DiagnosticStore` + `DiagnosticFiles` (file and in-memory stores), `DiagnosticFormat`.
- `Sources/MeshKit/Session/`: `SessionEvent.note(SessionNote)` beside every `.log`; free text and firmware log text never reach the log. `Sources/meshctl/CLIFormat.swift` ignores `.note`.
- App: `App/Platform/AppStorage.swift` (logs folder: 0700, complete-until-first-unlock, excluded from backup; kept on leave crew; `-SimReset` clears the simulated one), `AppServices.swift` / `AppModel.swift` (recorder per run, scene phase and background flush), `DiagnosticsMirror.swift` (`os.Logger`), hooks in `MeshRuntime*.swift`, `App/Views/LogsViews.swift` (Status tab Logs section: save snapshot, list, view, share, delete), Debug "Record a test error".
- Tests: `Tests/MeshKitTests/Diagnostics/` (81 tests, incl. a leak test over a full SimRig run; the benchmark returns early unless `MESHKIT_BENCH=1`).

## Focus
1. **Privacy line** (`decisions.md` P3-14, confirmed by the user): can any path put message or SOS text, a crew key or anything derived from it, an invite, a PIN, a channel name, node long/short names, a full node number, a peripheral UUID, a coordinate, `localizedDescription` or `String(describing:)` of an error, or Session/firmware free text into a stored line, a snapshot, an export or the `os.Logger` mirror? Check `DiagnosticCode` construction (can a runtime string become a code?), `other.<TypeName>` for generic or nested types, `NodeTag` on short or odd inputs, and whether the leak test would actually catch a regression.
2. **Snapshot and retention state machine**: snapshot open / join / close on the monotonic clock, the 2000 cap dropping only pre-error events, incomplete snapshots on background, newest-10 pruning, hourly segment rollover across a UTC hour, 48 h deletion on wall time (clock changes, a wall clock set back), the hard 4 MB cap and the "paused until next hour" path, a failed batch (counted, not retried, no error event, no loop), `flush()` ordering against pending records, delete while a write is in flight, and export of a segment that is being written.
3. **Main-thread cost**: does `record` ever await, take a lock that the actor holds, allocate a lot, or do file I/O on the main actor? Is the bounded stream really bounded (what happens when it is full)? Any work in the Logs view (`LogsViews.swift`) that reads large files on the main thread?
4. **File protection of the folder**: is the protection class and backup exclusion applied to the folder AND to every file created later (new segments, snapshots, export copies)? Is the export copy written somewhere it can outlive "Delete logs"? Does "Delete logs" remove everything, including temp/export files, and is it safe while the recorder is running?
5. Session `.note` changes: every former `.log` call site has a note; nothing in meshctl or tests regressed in behaviour.

Spec sections: none (no wire change).

## Rules
Do not edit the repo. Build or test only in `.build-review/`. Severity scale and report format are in your agent file.
