# Brief A: P3-14 logs, MeshKit part

Agent: `meshkit-implementer`, Sonnet, effort high (new state machine: snapshot windows and retention). Build folder `.build-impl-1`, checkpoint `.build-impl-1/checkpoint.md`. Do not commit. Brief B (the App) runs after you and uses only what you make public, so end your report with an "API" section listing every public type and function.

## Read first
- `docs/briefs/phase3-logs.md` (the whole plan; its privacy, storage, limits and performance rules are requirements for you).
- `CLAUDE.md` Conventions; `docs/testing-map.md` for helpers (`ManualClock`, `SimRig`, `IntegrationMesh`, `SessionRig`, `DeliveryHarness`).
- Event sources, only the type definitions and emit sites: `Sources/MeshKit/Session/SessionTypes.swift` (`SessionEvent`, `SessionState`), `Sources/MeshKit/Session/Session.swift` (`private func log` and its callers, about 20 sites listed by `grep -n 'log("' Sources/MeshKit/Session/Session.swift`; `describe(_:)` near the end), `Sources/MeshKit/Delivery/DeliveryTypes.swift` (`DeliveryUpdate`, `OutboundMessage`, `DeliveryState`, `DeliveryFailure`, `IncomingText`), `Sources/MeshKit/Delivery/PacketSender.swift` (`PacketOutcome`, `PacketSenderEvent`, `PacketSendError`), `Sources/MeshKit/NodeConfig/NodeConfigExecutor.swift` (`NodeConfigGuardEvent`, the executor status type), and the error enums (`grep -rn "enum [A-Za-z]*Error" Sources/MeshKit`).

## Files you may create or edit
- Create `Sources/MeshKit/Diagnostics/` (file split is yours, for example `DiagnosticEvent.swift`, `DiagnosticRedaction.swift`, `DiagnosticMapper.swift`, `DiagnosticLog.swift`, `DiagnosticStore.swift`, `DiagnosticFormat.swift`).
- Create `Tests/MeshKitTests/Diagnostics/`.
- Edit `Sources/MeshKit/Session/SessionTypes.swift` and `Sources/MeshKit/Session/Session.swift` (typed notes only; no behaviour change), `Sources/meshctl/CLIFormat.swift` and `Sources/meshctl/CLISession.swift` (handle the new event case; meshctl output must stay byte-for-byte the same for existing commands, so `Tests/MeshKitTests/CLI/` keeps passing).
- Nothing else. If something outside this list needs a change, stop and report it.

## Work items

### 1. Typed session notes
Add `SessionEvent.note(SessionNote)`, emitted next to every existing `.log(String)` (keep `.log` unchanged for meshctl). `SessionNote` has a code (a `String`-raw enum, one case per log site: `linkDown`, `connectFailed`, `handshakeTimeout`, `staleConfigComplete`, `rebootedInPlace`, `heartbeatFailed`, `malformedFromRadio`, `nodeLogRecord`, `ignoredPacket`, ...), an optional node number, and an optional error code (from item 2's error mapping, never the message). For a firmware log record the note carries only the code: never the record's level, source or message. Exhaustive `SessionEvent` switches in meshctl must handle `.note` (print nothing).

### 2. Redaction types
- `NodeTag`: from a `UInt32`, keeps the last 4 hex characters (`0xf1b1cefe` -> `cefe`); `Codable` as that 4-character string only.
- `DiagnosticCode`: a short code matching `[a-z0-9_.]{1,48}`. Public construction only from a string literal (`StaticString`) or from a known error; plus `other.<TypeName>` for unknown errors. Map every MeshKit error enum listed by the grep above to codes per case, dropping associated strings (`TransportError.connectFailed(message)` -> `transport.connect_failed`; `String`-raw enums may use their raw value). Also map `CBError`/`NSError` as `nserror.<domain-suffix>.<code>`, domain sanitised to the allowed characters.

### 3. Event model
`DiagnosticEvent` (`Codable`, `Sendable`, `Equatable`): `seq`, `wallMs`, `monoMs`, `launch` (8 hex characters, random per `DiagnosticLog` instance), `level` (`info`, `warning`, `error`), `area` (`app`, `link`, `pairing`, `delivery`, `position`, `nodeConfig`, `storage`, `user`), and a typed kind (an enum with associated values of the allowed field types only; the design is yours). It must be able to express:
- app: launch (app version and build, OS version: passed in by the app), scene phase, Bluetooth state, location permission, logs shared, logs deleted, manual snapshot;
- link: session state changes (with the reconnect attempt), handshake complete (own `NodeTag`, node count), session notes;
- pairing: started, failed (code);
- delivery: outbound state change (msg id, text size in bytes, state, attempt, failure code), incoming text (from, msg id, size, reply yes/no), receipts envelope sent or received (counts of receipts and reads), dropped envelope (from, reason code), member heard (node), packet send result (packet id, outcome code);
- position: received (node, present or missing, age in seconds); never coordinates;
- nodeConfig: setup stage (check, apply, restart and set up, Fix GPS: started, result code, number of differing settings), guard events, executor status changes;
- storage: a load or save failure (which file kind, code);
- error: a general error with area and code, for the App's own failures.
Levels: errors (open a snapshot) are a connect or handshake failure, a link down that was not asked for, a failed text (`DeliveryState.failed`), a failed pairing or setup stage, a storage failure, a guard failure; everything else is info or warning. Put this rule in one place in code with a comment, so the reviewer can check it.

### 4. Mapper
Pure functions from MeshKit events to `[DiagnosticEvent kind]`: `SessionEvent` (state, handshake complete, note, position; drop `.log`, `.debugText`, `.packet`, `.queueStatus`, and NodeDB updates except a count), `DeliveryUpdate` (outbound: emit only when the state, attempt or failure changed, so the caller passes the previous record or the mapper keeps no state and the caller dedupes; your choice, say which), `PacketSenderEvent`, `NodeConfigGuardEvent`, executor status. Roster announces: sender and member count only.

### 5. Recorder
`public actor DiagnosticLog` with:
- a `nonisolated` `record(...)` that stamps wall time (injected `MeshClock`) and monotonic time (an injected `@Sendable () -> Int64`, default from `ContinuousClock`), assigns the sequence number without blocking (an atomic or a lock, not the actor), and yields to a bounded `AsyncStream` (drop the oldest beyond 5000 and count the drops);
- batching to the store every 2 s or 200 events, `flush()` (writes pending lines and any open snapshot, marked incomplete), `saveSnapshot()` (manual: last 5 min), snapshot windows per the plan (5 min before, 1 min after, 2000 events, joins, newest 10 kept), retention (48 h by segment end, 4 MB total), and an optional mirror sink `@Sendable (DiagnosticEvent, String) -> Void` called with each event and its formatted line (the App's `os.Logger`);
- read API for the App: list snapshots (id, wall time, trigger code, event count, complete or not), read a snapshot's events, read the rolling log's events, export to a file URL (one header line with app/OS/export time/launch ids, then JSON Lines), delete everything, and counters (written, dropped, write failures).
- a store protocol with `FileDiagnosticStore(directory:)` (Foundation only; the App creates the folder and its protection) and an in-memory store for tests. Reading tolerates a truncated or corrupt last line (skip it, count it).

### 6. Line format
`DiagnosticFormat.line(_:)` for the viewer and `os.Logger`: `HH:mm:ss.SSS` local time, `+<mono s>`, level letter, area, kind and fields, for example `14:02:11.204 +812.3 E link link_down reason=transport.connect_failed node=cefe`. Inject the time zone for tests.

### 7. Tests (`Tests/MeshKitTests/Diagnostics/`)
- Redaction: `NodeTag` keeps only the last 4; every error enum case maps to a valid code with no associated text; `other.<TypeName>`; the code validator.
- Leak test (the most important one): run a real session plus delivery engine (`SimRig` or `IntegrationMesh`) that pairs, sends and receives texts and a reply containing a unique marker, receives positions with known coordinates and a node with a known long name, then fails a send and drops the link. Feed every event through the mapper into a `DiagnosticLog` on the in-memory store, save a snapshot, export. Scan every stored and exported byte: none may contain the marker text, the crew key (hex and base64), the invite link, the PIN, any full 8-hex node id, the coordinates as decimal strings, the long name, or a `"text"` key.
- Recorder with `ManualClock` and an injected monotonic clock, no sleeps: snapshot window edges (an event 5 min + 1 ms before is out), join of a second error, the 2000 cap, the newest 10 kept, incomplete snapshot on `flush()`, 48 h pruning by segment end, the 4 MB cap, write failure does not throw or record an error, corrupt last line skipped, sequence numbers increase across concurrent `record` calls.
- Mapper: each `DeliveryState` transition, session states, notes, positions without coordinates.
- Benchmark, skipped unless `MESHKIT_BENCH=1`: 50,000 events through `record` into `FileDiagnosticStore` in a temp folder; print the average `record` cost on the caller (ns), the total write time and the bytes per event. No timing assertion.

## Done when
- `swift build --build-path .build-impl-1` with 0 warnings; `swift test --scratch-path .build-impl-1 --filter Diagnostics` and `--filter CLI` and `--filter Session` pass; then `swift test --scratch-path .build-impl-1` once.
- Report: each item, every file changed, the API section, the benchmark numbers if you ran it (`MESHKIT_BENCH=1 swift test --scratch-path .build-impl-1 --filter DiagnosticBenchmark`), anything skipped, open questions. Do not decide what this brief leaves open.
