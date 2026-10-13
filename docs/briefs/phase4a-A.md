# Brief 4a-A: MeshKit diagnostics for the field tests (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort high. Build folder: `.build-impl-1/` (checkpoint `.build-impl-1/checkpoint.md`). Runs in parallel with 4a-B (`.build-impl-2/`) and 4a-D (Python only); 4a-C (app) starts after you. Plan: `docs/briefs/phase4a-field-instrumentation.md` part A; this brief replaces it where they differ.

No spec or wire change; nothing in `Crew/`. Software only: no Bluetooth, no real device.

## Context (read once)
- `Sources/MeshKit/Diagnostics/DiagnosticEvent.swift` (the field-type rule above `DiagnosticKind`, `area`, the level rule), `DiagnosticFormat.swift` (`name`, `fields`), `DiagnosticMapper.swift`, `DiagnosticRedaction.swift` (`NodeTag`).
- `Sources/MeshKit/Session/SessionTypes.swift`: `SessionEvent`, `MeshNode` (battery, voltage, `channelUtilization`, `airUtilTx`), `MyNodeSummary`. `Sources/MeshKit/Delivery/PacketSender.swift`: `ReceivedPacket` (`rxSnr`, `rxRssi`, `hopsAway`, `isFromMe`, `portNum`). `Sources/MeshKit/Delivery/DeliveryTypes.swift`: `IncomingText.hopsAway`.
- `Sources/MeshKit/Location/NodePosition.swift`, `LocationSource.swift` (`LocationFix`).
- Event order in `Session` for one received packet (`Session.swift` ~970 to 985): `.nodeUpdated`, then `.position` (if any), then `.packet`. `.queueStatus` comes on every packet the phone hands to the node.
- Tests: `docs/testing-map.md` rows "Phone logs" and "Location"; `Tests/MeshKitTests/Diagnostics/DiagnosticLeakTests.swift` and `DiagnosticTestSupport.swift`. Time: `ManualClock`, no sleeps.

## Files you may create or edit
- `Sources/MeshKit/Diagnostics/DiagnosticEvent.swift`, `DiagnosticFormat.swift`, `DiagnosticMapper.swift`
- New `Sources/MeshKit/Diagnostics/DiagnosticFieldTracker.swift`
- New `Sources/MeshKit/Location/PositionAccuracySampler.swift`
- `Sources/MeshKit/Simulation/SimulatedNode*.swift` only to make the simulated node send its own device telemetry and `QueueStatus` if it does not already; say what you added (UNVERIFIED against firmware, like the rest of the simulator)
- Tests: `Tests/MeshKitTests/Diagnostics/*.swift`, new `Tests/MeshKitTests/Location/PositionAccuracySamplerTests.swift`, `Tests/MeshKitTests/Simulation/*.swift`
- Any existing file that only needs the new `incomingText` label added to a pattern match (list each in the report)
Nothing in `App/` (4a-C wires it). If something else needs changing, stop and report it.

## The new kinds (exact Swift, so 4a-C and 4a-D can rely on the names)
Labels are the JSON keys (synthesized `Codable`; a nil optional is left out of the line, as today). Text-line names and field keys in brackets.

```swift
// link
case nodeStats(node: NodeTag, battery: Int?, voltage: Float?, channelUtil: Float?, airUtilTx: Float?)
    // [node_stats node= battery= voltage= ch_util= air_tx=]
case packetHeard(from: NodeTag, port: DiagnosticPort, hops: Int?, snr: Float?, rssi: Int?)
    // [packet_heard from= port= hops= snr= rssi=]
// delivery
case txQueue(free: Int, maxLen: Int, lowest: Int?)
    // [tx_queue free= max= low=]
case incomingText(from: NodeTag, msgId: DiagnosticMsgId, bytes: Int, isReply: Bool, hops: Int?)
    // existing case, `hops` added at the end [incoming_text ... hops=]
// app
case phoneBattery(level: Int, charging: Bool)
    // [phone_battery level= charging=]
// position
case positionAccuracy(node: NodeTag, distanceM: Int, phoneAccuracyM: Int, nodeFixAgeSec: Int)
    // [position_accuracy node= dist_m= phone_acc_m= node_age_s=]
```
- `DiagnosticPort: String` (Sendable, Codable, Equatable): `crew` (MeshKit's private app port), `text` (plain TEXT_MESSAGE_APP), `position`, `nodeinfo`, `telemetry`, `other`.
- Floats in the text line with one decimal; JSON keeps the Float.
- All five are level `info`. Areas as grouped above.
- Update the field-type rule comment above `DiagnosticKind`: radio and battery measurements (SNR, RSSI, percentages, voltage) and a node-to-phone distance in metres are allowed; still no coordinate, text, name or full node number.
- An old log line `incoming_text` without `hops` must still decode (test it with a hand-written JSON line).
- Decision change from the plan (orchestrator): link quality is its own `packetHeard` line per received packet instead of fields on `positionReceived` and `memberHeard`. `.position` is emitted before `.packet` for the same packet and carries no radio metrics, so fields there would show the previous packet's values. `incomingText` gets only `hops`, which `IncomingText` already carries.

## `DiagnosticFieldTracker` (struct, `Sendable`, pure, `nowMs` passed in)
`public mutating func kinds(for event: SessionEvent, nowMs: Int64) -> [DiagnosticKind]`, `public mutating func flush(nowMs: Int64) -> [DiagnosticKind]`, `public var hasPendingQueue: Bool`, `public mutating func phoneBattery(level: Int, charging: Bool, nowMs: Int64) -> [DiagnosticKind]`. It complements `DiagnosticMapper` (which keeps dropping `.packet` and `.queueStatus`); the app calls both.
1. **nodeStats**, my own node only: learns my node number from `.handshakeComplete`; reads `.nodeUpdated` for that number and my row in `.nodesReloaded`. Logs when any of the four values differs from the last logged values, at most once per 60 s; a change inside the 60 s keeps the newest values pending and logs them on the first update at or after the 60 s mark. Nothing for other nodes. A new handshake with a different node number resets it.
2. **txQueue** from `.queueStatus(free:maxlen:)`: log when `free` differs from the last logged `free`, at most once per second. Inside the second, keep the newest values and the lowest `free` seen since the last line. The next line (from `kinds` after the second, or `flush` at or after the second) carries `lowest` when it is below that line's `free`, else nil. `hasPendingQueue` is true while something is held, so the app can call `flush` about 1 s later.
3. **packetHeard** from `.packet(ReceivedPacket)`: skip `isFromMe` and packets from my own node number. `hops` = `hopsAway`; `snr`/`rssi` nil when both `rxSnr` and `rxRssi` are 0 (no radio metrics). No rate limit.
4. **phoneBattery**: `level` 0...100 (anything else is ignored). Logs the first value, any change of `charging` at once, and a changed `level` at most once per 300 s.

Mapper: `incomingText` fills `hops` from `IncomingText.hopsAway`.

## `PositionAccuracySampler` (in `Location/`, struct, pure)
`public mutating func sample(node: NodePosition?, phone: LocationFix?, nowMs: Int64) -> DiagnosticKind?`. Returns `.positionAccuracy` only when the node fix is at most 60 s old (fix time: `gpsTimestampMs ?? fixTimeMs`, falling back to `receivedAtMs` when that is 0), the phone fix is at most 10 s old and has a known horizontal accuracy above 0, and the last sample was at least 10 s ago. Distance: haversine (Earth radius 6_371_000 m), rounded to whole metres; `phoneAccuracyM` rounded. No coordinate is stored past the call or logged. Tests with known coordinate pairs (e.g. 0.001 degrees of latitude is about 111 m; a pair across longitude 180), the age limits at exactly 60 s / 10 s and one past, accuracy missing or 0, and the 10 s spacing.

## Tests
- Each new kind: `name`, `fields` order and text line, level, area, JSON round trip.
- The leak test: every new kind in whatever list of all kinds it checks; no coordinate, name, text or full node number in any line.
- Tracker: each rule above, including a suppressed stretch whose lowest `free` appears on the next line and on `flush`; nodeStats for another node gives nothing; phoneBattery on charging change inside 300 s.
- SimulatedNode: a short run through mapper plus tracker yields `node_stats`, `tx_queue` and `packet_heard` (whatever the simulator can produce; say which it cannot).

## Done when
- `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` passes with zero warnings (last full run, trimmed output in the report).
- The app still builds (nothing in `App/` should need a change; if it does, report it, do not edit): `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E "error:|warning:|BUILD" | tail -20` (run `xcodegen generate` first only if the project file is missing).
- Report: files changed, tests added, one sample text line and one JSON line per new kind (made-up values), what the simulator could not produce, open questions.
