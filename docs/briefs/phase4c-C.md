# Brief 4c-C: receipts (S1, S2, knobs, receipt ids), B6 tests, festy #32 (2026-10-14)

Agent: `meshkit-implementer` method (`.claude/agents/meshkit-implementer.md`), **Opus, effort high** (S2 is data-loss class; user decision P4-17). Build folder: `.build-impl-2/` (`swift build --scratch-path .build-impl-2 --build-tests`, `swift test --scratch-path .build-impl-2 --filter Delivery` etc.; checkpoint `.build-impl-2/checkpoint.md`, batch B's notes are in it too). Batch D (app/BLE, `.build-impl-3/`) is paused waiting for your knob names; A1 (meshctl) is done; neither may be touched. Plan: `docs/briefs/phase4c-plan.md` sections "B12", "B5", "S2", "B6", "Harness ... Phone side (C5)"; this brief replaces it where they differ. Decisions: `decisions.md` P4-7 to P4-9, P4-11, P4-14.

Spec first: `spec/PROTOCOL.md` section 11 is normative and was changed this phase (`git diff spec/PROTOCOL.md`): read "Receipts", "Re-receipts", "Events" (the receipt sentence), "Read receipts" (the MUST at most one read entry, the read-entries-off switch, Upgrade, Otherwise, Re-receipt), and "Node refusals" for the `10 s x J` pattern. If the code you write would disagree with the spec, stop and report; do not reinterpret the spec. Spec adversary output: property checklist `.build-impl-2/phase4c-S-checklist.md` and case table `.build-impl-2/phase4c-S-cases.md`: turn the properties into tests where practical and list the ones you did not.

No wire change; nothing in `Crew/`. Software only: `MockTransport`, the test clock, `SimulatedNode`; no device.

## Read once
- `Sources/MeshKit/Delivery/DeliveryEngine.swift` whole (you edit it): receipt queue and `flushLoop`/`flushPass`/`flushDueAt`/`flushChunk` (~1101-1175), `queueReReceipt` (~1074), `applyReceipts` (~634), `housekeep` (~718), how packet results (`QueueStatus` res per packet id) reach the engine for texts (the text refusal path is the model for S2), other `OutgoingPacket` construction sites (~296, ~311, ~816, ~904).
- `Sources/MeshKit/Delivery/DeliveryTypes.swift` (`DeliveryConfig` receipt values ~286-316, `DeliveryUpdate` ~223-240), `DeliveryStore.swift` only if persistence of pending entries needs it.
- `Sources/MeshKit/Delivery/PacketSender.swift` (`OutgoingPacket`, now with `slotReserve` and `defaultTrackedSlotReserve` from batch B), `Sources/MeshKit/Session/Session.swift` ~1343 (`mesh.priority = packet.wantAck ? .reliable : .default`), `handleConfigComplete`, `writeQueueProbe`, `SessionTypes.swift` `SessionNote.Code`.
- `Sources/MeshKit/Diagnostics/DiagnosticEvent.swift` (~95-110 `receiptsEnvelope`, the switch ~227-236), `DiagnosticFormat.swift`, `DiagnosticMapper.swift`, `DiagnosticRedaction.swift` (`DiagnosticMsgId`).
- `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift` and the simulator's receipt decision (festy note #32: simulated friends do not receipt the phone's events; #35: receipt decision by body type in two simulator places).
- `docs/briefs/phase4c-firmware-notes.md` Q2 (res values), Q4 (priorities: DEFAULT 64 never evicts, RELIABLE 70, HIGH 100).
- Tests: `Tests/MeshKitTests/Delivery/*` (`DeliveryTestSupport.swift`, `DeliveryReadReceiptTests`, `DeliveryReceiptEventsTests`, `DeliveryRetryTests`, `DeliveryRestartTests`), `Diagnostics/*`, `Simulation/*`; `docs/testing-map.md` Delivery and Phone-log rows.

## Files you may create or edit
- `Sources/MeshKit/Delivery/DeliveryEngine.swift`, `DeliveryTypes.swift`, `DeliveryStore.swift` (only if needed), `PacketSender.swift` (only the priority field below)
- `Sources/MeshKit/Session/Session.swift` and `SessionTypes.swift`: **only** items 7 and 8 below (batch B is finished; keep its slot gate and probe untouched)
- `Sources/MeshKit/Diagnostics/DiagnosticEvent.swift`, `DiagnosticMapper.swift`, `DiagnosticFormat.swift`, `DiagnosticRedaction.swift`
- `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift` (and other `Simulation/SimulatedNode*.swift` files only for #32/#35; list them)
- `Sources/meshctl/CLIFormat.swift` and `App/Model/MeshRuntime+Events.swift`: **only** the minimal edit to compile against the new `DeliveryUpdate` shape (keep their output identical; A2 and D extend them later)
- `Tests/MeshKitTests/Delivery/*`, `Diagnostics/*`, `Simulation/*`, `Session/*` (for items 7 and 8), `CLI/*` only if a compile fix is needed for the shape change
- `tools/field_report.py`: no (batch E). `App/` other than the one file above: no.

## API to implement (exact names: A2, D, E and festy rely on them)
```swift
// DeliveryConfig
public var reReceiptIntervalMs: Int64 = 20_000          // S1 (was 60_000)
public var receiptJitterMs: Int64 = 0                    // uniform 0...receiptJitterMs added to each flush due time
public var receiptWantAck: Bool = false                  // want_ack on Receipts envelopes
public var receiptRepeatAfterMs: Int64? = nil            // re-send the same entries once, freshly sealed, after this delay
public var receiptPriority: OutgoingPriority? = nil      // nil = today's mapping (wantAck ? .reliable : .default)
public var receiptResultWaitMs: Int64 = 15_000           // S2: keep a written envelope's entries this long
public var trackedSlotReserve: Int = OutgoingPacket.defaultTrackedSlotReserve // texts, events, announces, requests; receipts use 0

// OutgoingPacket (PacketSender.swift): new field, default nil
public var priority: OutgoingPriority?                   // nil = Session's existing mapping
public enum OutgoingPriority: String, Sendable, Codable, Equatable { case `default`, reliable, high }

// DeliveryUpdate (shape change, P4-14)
case receiptsSent(fromNode: UInt32, packetId: UInt32, receipts: [Receipt], reads: [Receipt], isRepeat: Bool)
case receiptsReceived(fromNode: UInt32, packetId: UInt32, receipts: [Receipt], reads: [Receipt])
case receiptsRequeued(packetId: UInt32, receipts: Int, reads: Int)   // S2: refused envelope's entries put back

// DiagnosticKind
case receiptsEnvelope(direction: DiagnosticDirection, node: NodeTag, receipts: Int, reads: Int,
                      packetId: UInt32?, receiptIds: [DiagnosticMsgId]?, readIds: [DiagnosticMsgId]?, isRepeat: Bool?)
    // [receipts_envelope dir= node= receipts= reads= packet= ids= read_ids= repeat=]; old lines without the new keys still decode
case receiptsRequeued(packetId: UInt32, receipts: Int, reads: Int)   // [receipts_requeued packet= receipts= reads=], level info, area delivery
```
`receiptIds`/`readIds` carry msg ids only (16 hex digits, `DiagnosticMsgId`), never sender node numbers beyond the existing `NodeTag`; update the field-type rule comment and the "counts, never the pairs" comment (~104) to say why ids are now allowed (bench join, P4-14). If any name above clashes with existing code, pick the closest and report it.

## Changes (tests first for each)
1. **S1:** `reReceiptIntervalMs` 20 000; boundary per spec: a duplicate less than 20 000 ms after the previous re-receipt was queued is absorbed, at 20 000 ms or later it is re-receipted. Tests: with sender jitter J = 0.75 and 1.25, every attempt 2 to 5 of a text (and 2 to 3 of an event) yields a re-receipt; 19 999 ms absorbed, 20 000 ms not. Check (and test) the spec rule that a duplicate matching a pending reads-only entry gets the receipt added; report if today's code differs before changing it.
2. **S2 refused envelopes** exactly per spec "Receipts": track each written envelope's packet id with its entries (kind, pair, age) for `receiptResultWaitMs`, within the connection that wrote it (link loss ends the wait). Only the first `QueueStatus` for that id counts. `res` not 0 and not 7: restore entries (not already pending for the same pair and kind, not carried by a later-written envelope), keep ages, drop at 30 min; start the hold-off `rejectedRetryDelayMs x J` (J fresh per refusal) during which no `Receipts` envelope is written; at its end flush everything pending at once (oldest first, ≤ 10 entries per envelope, a pair's two entries together, fresh nonce and packet id each). `res` 7 or `Routing` `TOO_LARGE` from own node: drop. Other `Routing` replies change nothing. Restoring is not an arrival, does not start the 10 s timer, does not touch the re-receipt clock. Read entries restored while read entries are off are dropped; a refused read does not count as sent. Emit `receiptsRequeued`. Client-side refusals (`notConfiguredForCrew`, `nodeRestarting`) keep today's behaviour (retry after 5 s) and do not start a hold-off. Persistence: if pending receipts are persisted today, restored ones must be too; if not, do not add it. Tests: refused 32 → entries pending again, next envelope after the hold-off, new nonce and packet id, read flags and ages kept; >30 min entry dropped; res 0 → nothing restored; second QueueStatus for the same id ignored; late refusal after the pair was re-receipted in a later envelope → not doubled; refusal after link loss → ignored; reads off → restored read dropped, receipt kept; hold-off holds new arrivals' flush too.
3. **Knobs (B12, P4-9),** all defaults = today: jitter added to the flush due time (bounds: never earlier than today's due time, never later than due + `receiptJitterMs`, the 10 s first-entry cap becomes 10 s + jitter); `receiptWantAck` sets `want_ack` on receipt envelopes only; `receiptPriority` sets `OutgoingPacket.priority` on receipt envelopes only (Session maps `.default`/`.reliable`/`.high` to the Meshtastic priority, item 7); `receiptRepeatAfterMs`: after a receipt envelope is handed to the node, its entries are sent once more after the delay in a freshly sealed envelope (new nonce, new packet id), `isRepeat: true`, untracked by S2, never repeated again, dropped (not queued) if the link is down or the connection changed when due, and not sent if all its entries were already sent again in a later envelope. Tests for each, including that texts and events are unaffected by every knob.
4. **Slot reserve (P4-11):** every `OutgoingPacket` the engine builds gets `slotReserve = config.trackedSlotReserve`, except receipt envelopes (and their repeats), which get 0. Test that a receipt envelope carries 0 and a text 4.
5. **C5 receipt ids (P4-14):** emit the new `DeliveryUpdate` shapes (packet id from the write; for received, `MeshPacket.id`), map to the new `receiptsEnvelope` fields and `receiptsRequeued`; JSON and text line format per above; a hand-written old JSON line without the new keys still decodes. Minimal compile fixes in `CLIFormat.swift` (keep printing counts as today) and `MeshRuntime+Events.swift`.
6. **B6 tests:** `failed(noReceipt)` then a receipt → `delivered` with `failure` cleared; same after a relaunch from the store; same for an event.
7. **Session (small, batch B is done):** map `OutgoingPacket.priority` in `Session.swift` ~1343 (`nil` keeps `wantAck ? .reliable : .default`; `.high` → Meshtastic `HIGH`). Fix the older bug batch B found: `handleConfigComplete` sets `freeSlots = nil` without waking slot waiters, so after `refreshConfig` they stay stuck until the next `QueueStatus` or 30 s; wake eligible waiters there (test first).
8. **`queueProbe` note:** add `case queueProbe = "queue_probe"` to `SessionNote.Code`, put `.queueProbe` in the info arm of the switch in `DiagnosticEvent.swift` (~227-236), and call `note(.queueProbe)` in `Session.writeQueueProbe` after the existing log line. Test that a probe produces the note.
9. **Festy #32/#35:** simulated friends receipt the phone's events like texts (no read entries for events); one receipt decision shared by both simulator places. Tests in `Simulation/`.

## Done when
- All tests above pass; `swift build --scratch-path .build-impl-2 --build-tests` zero warnings (`-Xswiftc -warnings-as-errors`); `swift test --scratch-path .build-impl-2 --filter` Delivery, Diagnostics, Simulation, Session green; then the full suite once. Known flake to ignore if it is the only failure: `CLISendBurstTests.testOneFailingTextGivesExitOneAndAFailedLine` (real 300 ms sleep, crashes under load; A2 will fix it): rerun with `--skip` it and say so. Do not run `tools/check.sh`. The app must still build: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-impl-2/xcode CODE_SIGNING_ALLOWED=NO build`.
- `git status --short`: your changes only in files this brief allows.
- Report: files changed, tests added (names), the API exactly as implemented (any deviation from the block above), checklist properties not turned into tests, persistence decision for restored entries, open questions. Do not commit; never `git add`, `git stash`, `git checkout`.
