# Phase 4a: field instrumentation (orchestrator plan)

Software only: no hardware, no Bluetooth, no spec or wire change. Goal: the phone log and meshctl record what the Phase 4 field tests (`docs/field-tests.md`) need, and one script turns a pulled log into the numbers. User decisions 2026-10-13: `decisions.md` P4-1 to P4-3.

Two chats (CLAUDE.md "Context"): chat 1 runs parts A to D below, then the gate and a Simulator check; chat 2 runs the exit review (meshkit-code-reviewer, Opus, high; nothing in `Crew/` or the wire format) and the fixes. The orchestrator splits this plan into implementer briefs `phase4a-A.md` and so on, so no two agents edit the same file.

## What the log is missing today (checked 2026-10-13)

- `DiagnosticKind` (`Sources/MeshKit/Diagnostics/DiagnosticEvent.swift`) has delivery states with timestamps (`outbound`, `incomingText`, `receiptsEnvelope`, `packetResult`), but no hops, SNR or RSSI, no node battery, channel utilization or airUtilTx, no TX queue (`.queueStatus` is mapped to nothing in `DiagnosticMapper.swift` on purpose), no phone battery, and no position accuracy.
- The data exists: `NodeInfo.hopsAway`, battery, voltage, `channelUtilization`, `airUtilTx` (`Session/SessionTypes.swift`), `IncomingText.hopsAway` (`Delivery/DeliveryTypes.swift`), `SessionEvent.queueStatus`.
- The phone GPS runs only while no node is connected (`PhoneLocationSource`, `App/Model/MeshRuntime+Events.swift`), with "when in use" permission only.
- `meshctl send-text` sends one text per run; `watch` already prints `queueStatus` and device telemetry.

## Part A: MeshKit diagnostics (meshkit-implementer, Sonnet high)

New `DiagnosticKind` cases, each with a snake_case name in `DiagnosticFormat.swift`, a mapper entry, redaction tests (no coordinates, names, text bodies, keys or PINs in any line), and SimulatedNode coverage where the simulator can produce the input:

1. `nodeStats(node: NodeTag, battery: Int?, voltage: Float?, channelUtil: Float?, airUtilTx: Float?)` for **my own node only**, when any of those values changes, at most once per 60 s.
2. `txQueue(free: Int, maxLen: Int)` from `.queueStatus`, only when `free` differs from the last logged value, at most once per second; the lowest `free` in a suppressed stretch must not be lost (log it when the stretch ends).
3. Link quality on what the phone hears: optional `hops: Int?`, `snr: Float?`, `rssi: Int?` on `incomingText`, `positionReceived` and `memberHeard` (whatever the packet or NodeDB row carries; nil when absent).
4. `phoneBattery(level: Int, charging: Bool)`: a plain value the app feeds in (part C), at most once per 5 min plus on a charging change.
5. `positionAccuracy(node: NodeTag, distanceM: Int, phoneAccuracyM: Int, nodeFixAgeSec: Int)`: from a new pure helper `PositionAccuracySampler` (in `Location/`): given my node's latest fix and the phone's latest fix, it returns a sample only when the node fix is at most 60 s old and the phone fix at most 10 s old and its horizontal accuracy is known, at most one sample per 10 s; the distance is haversine in metres, rounded. Unit tests with known coordinate pairs. No coordinate ever leaves the helper.

Rolling-log volume: measure the bytes per hour in a SimulatedNode run with all of the above and report it; the P3-14 caps (2000 events per snapshot, newest 10 snapshots) stay.

## Part B: meshctl burst (meshkit-implementer, Sonnet medium; separate files from A)

`meshctl send-text` crew mode gets `--count N` (1 to 50, default 1) and `--every SEC` (default 2; needs `--count` above 1). Bodies are numbered (`"<text> 1/N"`) and must fit the 160-byte crew limit including the suffix, checked before anything is sent. With `--wait`, the run waits for every text and `--json` prints one line per text with `sentMs`, `heardMs`, `deliveredMs` (or null) and the attempt count, then a summary line. Usage text and the CLI argument tests updated. No change to the delivery engine.

## Part C: app wiring (meshkit-implementer, Sonnet high; after A)

- Feed parts A1 to A3 from the runtime (`App/Model/MeshRuntime+Events.swift` and the existing diagnostics glue).
- Phone battery from `UIDevice` battery monitoring into A4.
- **Field-test mode**: a switch in the Status tab's Logs section, off by default, persisted in `AppState`. When on and a node is connected, the phone GPS also runs (same "when in use" permission, nothing new asked) and feeds `PositionAccuracySampler`; the map and the location selector keep using the node exactly as now. The switch shows a one-line note that it uses more phone battery and works only with the app open. Turning it off stops the phone GPS at once. It is off after a crew is left.
- No change to what is sent over the air.

## Part D: `tools/field_report.py` (implementer, Sonnet medium; stdlib Python 3 only, no venv)

Reads one or more pulled JSONL logs (rolling logs and snapshots, deduplicated by timestamp and line) and optionally a `meshctl send-text --json` output; prints per run: texts sent, share reaching heard and delivered, time to heard and delivered (median, 90th percentile, max), app retries, `MAX_RETRANSMIT` count, the lowest TX-queue free with its time, hops histogram, node and phone battery %/h, accuracy distance median and 95th percentile per window. `--since`/`--until` select a window. Unit tests in `tools/field_report_test.py` on small hand-written JSONL fixtures. The script reads the log line format as written by `DiagnosticFormat.swift`; the brief for D quotes that format, so the implementer does not read Swift.

## Done criteria (chat 1)

- `tools/check.sh` ALL CHECKS PASSED; app builds with 0 warnings.
- Simulator check (`-SimulatedNode -SimReset -SimQuickJoin 1 -SimAutoScript 1`): the new kinds appear in an exported log, no coordinate in any file, field-test mode on and off, `field_report.py` runs on the exported log.
- Handoff lists what stays UNVERIFIED (everything on a real node and phone).

## Gate

- `tools/check.sh` also runs `tools/field_report_test.py` (stdlib `python3`, not the reference venv), as its own PASS/FAIL line (user, 2026-10-13, P4-4). The orchestrator makes that edit; it belongs to no implementer brief.
