# Brief 4a-D: `tools/field_report.py` (2026-10-13)

Agent: `implementer` (generic), Sonnet, effort medium. Python 3 standard library only (the system `python3`, 3.13 here; keep it 3.9-compatible), no venv, no third-party package. Runs in parallel with 4a-A and 4a-B; touches none of their files and needs no Swift: the log format is quoted below. Plan: `docs/briefs/phase4a-field-instrumentation.md` part D; this brief replaces it where they differ. The field tests it serves: `docs/field-tests.md` (read the Matrix rows F1, F4, F5, F6, F9, F11 once).

## Files you may create or edit
- New `tools/field_report.py`, new `tools/field_report_test.py`. Nothing else (the orchestrator already added the gate step).

## Input 1: the phone's diagnostic logs (JSONL, one JSON object per line)
Files are exported logs (first line is an export header), snapshots (first line is an incident header) or raw rolling logs (no header). Header lines, to skip:
```
{"export":{"format":"meshkit-diagnostics-1","source":"rolling","app":"1.0","build":"7","os":"18.1","exportedAtMs":1760361000000,"launches":["a1b2c3d4"],"events":120,"skippedLines":0}}
{"incident":{"wallMs":1760360000000,"trigger":"link_down","events":40,"complete":true}}
```
Every other line is an event. Key order is not fixed; a field whose value is absent is left out (never `null`). Lines that do not parse, or whose `kind` is unknown, are counted and skipped.
```
{"seq":12,"wallMs":1760360001234,"monoMs":81234,"launch":"a1b2c3d4","level":"info","area":"delivery","kind":{"outbound":{"msgId":"00000000075bcd15","bytes":12,"state":"queued","attempt":0}}}
```
`kind` is an object with exactly one key, the kind's name, whose value holds its fields. The same event can be in several files (a snapshot repeats rolling-log events): deduplicate by (`launch`, `seq`). Sort by `wallMs`, then `launch`, `seq`. `wallMs` is ms since epoch (UTC).

Kinds the report reads (others are ignored). `NodeTag` values are 4 lowercase hex characters (`"cefe"`); `msgId` is 16 hex characters.
| kind | fields (JSON keys) |
| --- | --- |
| `outbound` | `msgId`, `bytes`, `state` (`queued`, `handedToNode`, `heardOnMesh`, `delivered`, `failed`), `attempt`, `failure` (a code string, only when failed) |
| `packetResult` | `packetId` (number), `outcome` (string; `"packet.failed.5"` is MAX_RETRANSMIT, `"packet.rejected.<n>"` a node refusal) |
| `incomingText` | `from`, `msgId`, `bytes`, `isReply`, `hops` (optional, new) |
| `packetHeard` (new) | `from`, `port` (`crew`, `text`, `position`, `nodeinfo`, `telemetry`, `other`), `hops`, `snr` (float), `rssi` (int); the last three optional |
| `nodeStats` (new) | `node`, `battery` (0 to 100; 101 means external power), `voltage`, `channelUtil`, `airUtilTx` (floats, percent); all but `node` optional |
| `txQueue` (new) | `free`, `maxLen`, `lowest` (optional: the lowest `free` since the previous `txQueue` line) |
| `phoneBattery` (new) | `level` (0 to 100), `charging` (bool) |
| `positionAccuracy` (new) | `node`, `distanceM`, `phoneAccuracyM`, `nodeFixAgeSec` (ints) |
| `sessionState` | `state` (`stopped`, `connecting`, `handshaking`, `ready`, `waitingToReconnect`), `attempt` (optional) |
The "new" kinds are being added to the app in this same batch; write the fixtures from this table.

## Input 2 (optional): `meshctl send-text --json` output (`--meshctl FILE`, repeatable)
One object per line: per text `{"i":1,"n":4,"msgId":"…","bytes":42,"sentMs":…,"heardMs":…|null,"deliveredMs":…|null,"state":"delivered","attempts":2,"failure":null}`, then `{"summary":{"n":4,"delivered":3,"failed":1,"pending":0}}`. Other lines (and `meshctl watch --json` lines) are skipped.

## Command line
`python3 tools/field_report.py LOG [LOG…] [--meshctl FILE]… [--since T] [--until T] [--json]`. `T` is an ISO 8601 date-time (`2026-10-20T14:05`, `2026-10-20T14:05:30+02:00`; without an offset it is the machine's local time) or ms since epoch. The window keeps events with `since <= wallMs < until`. Exit 2 with a usage message on bad arguments or an unreadable file; exit 0 otherwise, even when nothing matched (say so).

## Output (plain text by default; `--json`: one JSON object with the same numbers)
Header: files read, events used, skipped lines, duplicates dropped, the window (local time), launches.
1. **Phone texts** (from `outbound`, grouped by `msgId`): sent (texts with any line), share reaching heard (`heardOnMesh` or `delivered`) and delivered; time from the first line of a text to its first `heardOnMesh` and first `delivered` (a text delivered with no heard line counts its delivered time as heard): median, 90th percentile, max in seconds; app retries (sum over texts of the highest `attempt` minus 1, at least 0); failed texts by `failure`.
2. **Packets**: `packetResult` count of `packet.failed.5` (MAX_RETRANSMIT) and of each other non-progress outcome (anything but `packet.handed_to_node` and `packet.heard_on_mesh`).
3. **TX queue**: the lowest of `free` and `lowest` over the window with its local time (the time of the line that carried it) and `maxLen`; number of `txQueue` lines.
4. **Link quality** (from `packetHeard`, and `incomingText.hops`): hops histogram (0, 1, 2, 3+ and unknown) for all packets and for `port == crew`; SNR and RSSI median, min, max overall and per `from` node.
5. **Battery**: per node in `nodeStats`, first and last battery with times and %/h (skip values of 101; fewer than two usable points: say so); the phone from `phoneBattery`, %/h over the stretches where `charging` is false, summed (time-weighted) across stretches.
6. **Position accuracy** (`positionAccuracy`): count, distance median and 95th percentile, phone accuracy median, per `node`.
7. **Link**: number of `waitingToReconnect` entries and total time not `ready` after the first `ready`.
8. **meshctl texts** (if given): per file, the same latency numbers as 1 from `sentMs`/`heardMs`/`deliveredMs`, attempts, and the summary line's counts.
Percentiles: nearest-rank on the sorted values (state it in a comment); with no values print `n/a`.

Never print a message body (the logs have none) or anything beyond the fields above.

## Tests (`tools/field_report_test.py`, `unittest`, fixtures as inline strings written to a temporary directory)
Run with `(cd tools && python3 -m unittest field_report_test)` (the gate does exactly this); it must import `field_report` as a module from `tools/`. Cover: header skipping for both header kinds; dedupe across a snapshot and an export with overlapping (`launch`, `seq`); an unparseable line and an unknown kind are counted, not fatal; latency and percentiles on a known set (including a text delivered with no heard line, and one never delivered); retries; MAX_RETRANSMIT count; the lowest TX-queue free coming from a `lowest` field; hops histogram including unknown; node %/h ignoring 101; phone %/h ignoring a charging stretch; accuracy median and p95; `--since`/`--until` bounds (inclusive start, exclusive end); a meshctl file with a null `deliveredMs`; `--json` output parses; a missing file gives exit 2.

## Done when
- `(cd tools && python3 -m unittest field_report_test)` passes; `python3 tools/field_report.py --help` works.
- Report: files created, test count, one sample text report from a fixture, any choice the brief left open.
