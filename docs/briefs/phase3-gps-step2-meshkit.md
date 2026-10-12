# Agent brief: P3-18 Part 1, MeshKit side (NodeGpsState, session accessor, simulator GPS)

Written 2026-10-12 by the orchestrator for one `meshkit-implementer` (build folder `.build-impl-1`, checkpoint `.build-impl-1/checkpoint.md`). Batch brief: `docs/briefs/phase3-gps-node-status.md` (read its "Scope", Parts 1 and 2 only). Standing secrets rules: `docs/hardware.md`. No spec change in this step: do not read or edit `spec/`.

## Goal
A pure, tested MeshKit view of the paired node's GPS state, built only from data the session already holds, plus a simulator that can show every state. The app (a later agent) only lays the text out. No write path of any kind is added.

## Code map (verified by the orchestrator, 2026-10-12)
- `Sources/MeshKit/Session/Session.swift`: `configState: NodeConfigState?` (line ~90) is set from the handshake staging `hs.config` at `config_complete` (~678); `handle(config:)` (~829) stores `.position(let c)` via `updateConfigState`. `nodeConfigState()` (~266) is INTERNAL and `NodeConfigState` (in `NodeConfig/NodeConfigPlan.swift` ~321) also holds the crew PSK and the BLE PIN, so it must never become public. `configState` survives a link loss (~591) on purpose. `crewMatchHolds()` (~329) is the model for gating on `.ready`. The private `Handshake` struct is at ~68.
- `NodeConfigState.position` defaults to `Config.PositionConfig()` when the dump had no position section, and the default `gps_mode` is DISABLED (0). So "no section seen" must NOT read as "off".
- `Sources/MeshKit/Location/NodePosition.swift`: the init from `Position` returns nil for 0/0; `satsInView` is nil when 0; `orderingTimeMs` = fix time, else received time. The own node's position reaches the app as `MeshNode.position` of the node with `isMe` (see `StatusSummary.make`, which already prints "fix 2 min ago, 7 satellites").
- `Sources/MeshKit/AppSupport/StatusSummary.swift`: `CrewMemberRow.rows` uses `staleAfterMs = 3_600_000` (1 h). `Sources/MeshKit/AppSupport/SetupFlow.swift`: `RestartButtonGate`, `SetupCheckGate` (the pattern for a gate with one grey caption). `Sources/MeshKit/AppSupport/AirtimePolicy.swift`: `normalPositionBroadcastSecs = 600`. `PresentationFormat.ago(ms:)` for ages.
- Protobuf: `Config.PositionConfig.GpsMode` has `.disabled` (0), `.enabled` (1), `.notPresent` (2) and `.UNRECOGNIZED(Int)`.
- Simulator: `SimulatedFirmware` (`position` config; scenarios `.factory`, `.configured` with gps ENABLED and the plan's values, `.otherCrew`); `SimulatedNode.setOwnPosition(lat:lng:altitudeM:)` emits the own `POSITION_APP` broadcast with no `sats_in_view`; `protoPosition` in `SimulatedNode+Firmware.swift` (~402) builds it; the handshake (~31) puts `state.ownPosition` into the own NodeInfo.

## Decisions already made (do not change; report if they cannot work)
1. States: `.unknown`, `.notPresent`, `.off`, `.onNoFix`, `.onFix(sats: UInt32?, fixAgeMs: Int64?)`. Derived from the raw `gps_mode` (nil = unknown) and the own node's newest `NodePosition` (nil while 0/0).
   - nil mode (no dump yet, session not `.ready`, or no position section in the dump) -> `.unknown`. Unrecognised raw value -> `.unknown`. NOT_PRESENT -> `.notPresent`. DISABLED -> `.off` (whatever position exists). ENABLED with no position -> `.onNoFix`; with a position -> `.onFix`.
   - `fixAgeMs` = `nowMs - orderingTimeMs`, clamped at 0; nil when `orderingTimeMs` is 0.
2. An old fix stays `.onFix`. It is **old** when `fixAgeMs >= 3_600_000` (1 h, the same rule as `CrewMemberRow`); only the wording changes ("last fix 45 min ago"). User decision 2026-10-12.
3. Session accessor: one new public method on `Session` returning only the raw `gps_mode` as `Int?` (nothing else from `NodeConfigState`), nil unless the session is `.ready` AND the latest completed dump carried a position config section. Track "position section seen" in `Session.swift` only (e.g. a flag in the private `Handshake` staging copied at `config_complete`; a live `.position` config frame outside a handshake sets it too). Do not edit anything under `Sources/MeshKit/NodeConfig/`.
4. Text (plain words, no jargon, no values other than satellites and ages). Suggested wording, keep it close:
   - Crew card line: `.onFix` fresh: "GPS on, fix 2 min ago, 7 satellites" (drop the parts that are unknown: "GPS on, fix"); old: "GPS on, last fix 45 min ago"; `.onNoFix`: "GPS on, no fix yet (needs open sky, can take several minutes)"; `.off`: "GPS is off"; `.notPresent`: "This node has no GPS" (neutral); `.unknown`: nil (no line).
   - Map line (one short line, the app makes it tappable): "Node GPS: fix" / "Node GPS: last fix 45 min ago" / "Node GPS: no fix yet" / "Node GPS is off. Tap to fix." / `.notPresent` and `.unknown`: nil.
   - Status tab value (a row value, never nil): "on, fix 2 min ago, 7 satellites" / "on, last fix 45 min ago" / "on, no fix yet" / "off" / "no GPS" / "unknown".
   - The sharing note, said once on the Crew card: "Your node shares its position about every 10 min, or sooner after moving 25 m, so the crew may not see you move at once." Built from the broadcast seconds (`AirtimePolicy().normalPositionBroadcastSecs`, so it follows that value when it changes) and the smart distance 25 m (a parameter with default 25). Say minutes when the value is a whole number of minutes, else seconds.
   - Tone/alarm: only `.off` is a warning; `.notPresent` and `.unknown` never are. Expose this as a property (e.g. `isWarning`).
5. Fix GPS gate (pure, beside the state, like `RestartButtonGate`): visible only when the state is `.off`. Enabled only when the link is ready, a crew is present (and its key not lost), a PIN is saved, the paired node is not marked (unsaved change), and no setup run is busy. When greyed, exactly one caption, first match wins: no crew -> "Create or join a crew first."; link not ready -> "Connect to the node first."; no PIN -> reuse `RestartButtonGate.savePinCaption`; marked -> "Restart the node first (card above)."; busy -> no caption. Inputs are plain values (Bools and the state); no actors.

## Files you may create or edit (nothing else)
- New: `Sources/MeshKit/AppSupport/NodeGpsState.swift` (state, text, gate).
- Edit: `Sources/MeshKit/Session/Session.swift` (the accessor and the position-seen flag only).
- Edit: `Sources/MeshKit/Simulation/SimulatedNode.swift`, `SimulatedNode+Firmware.swift`, `SimulatedFirmware.swift`: a public way to set the node's `gps_mode` (e.g. `setGpsMode(_ mode: Config.PositionConfig.GpsMode)`, changing the live and the saved value so a reboot keeps it, as a triple press would); an optional `satsInView` on `setOwnPosition` (default nil keeps today's packets byte-identical); a way to report "GPS on, no fix" (no own position: clear it, and if a broadcast is sent, send 0/0 like the firmware before its first fix). The app will add `-SimGps off|nofix|fix`; give it what it needs, named plainly.
- New tests: `Tests/MeshKitTests/AppSupport/NodeGpsStateTests.swift`, `Tests/MeshKitTests/Session/SessionGpsModeTests.swift`; edit `Tests/MeshKitTests/Simulation/SimulatedNodeSessionTests.swift` or create `Tests/MeshKitTests/Simulation/SimulatedNodeGpsTests.swift`.
- Not: `App/`, `spec/`, `proto/`, `Sources/MeshProto/`, `Sources/MeshKit/NodeConfig/`, `tools/`, `Package.swift`, `plan.md`, `decisions.md`, `docs/`.

## Required tests (each must fail without your change)
- Every state branch; an unrecognised raw `gps_mode` (e.g. 7) -> `.unknown`; NOT_PRESENT; DISABLED with a position still `.off`; a 0/0 position -> `.onNoFix`; fix age at 3_599_999 ms (fresh) and 3_600_000 ms (old); `fixTimeMs` 0 falls back to `receivedAtMs`; both 0 -> age nil; a future fix time clamps to 0.
- The text of every state on all three surfaces, the sharing note for 600 s ("about every 10 min") and for a non-whole value (e.g. 90 s -> seconds), `isWarning` true only for `.off`.
- Every gate branch and the caption order.
- Session: nil before the first handshake; the raw value after a dump with a position section; nil after a dump WITHOUT a position section (a DISABLED default must not leak as "off"); nil while not `.ready` (link loss, then reconnecting); the value refreshed by the next handshake.
- Simulator: each of off / no fix / fix gives the expected `NodeGpsState` through a real `Session` on the simulated transport; packets with `satsInView` nil are unchanged from today; a `.configured` node with gps set off makes `check` report exactly `position.gps_mode` as differing, and an `apply` then turns it back to ENABLED.

## Done criteria and commands
- `swift build --build-path .build-impl-1` with 0 warnings, and `swift test --build-path .build-impl-1` all green (run the full suite once at the end; iterate with `--filter`).
- No write path added: no new `AdminMessage`, `send`, or executor call anywhere in your diff.
- Report: files changed, the public API you added (signatures), test count before and after, anything in this brief that did not fit the code, and open questions. Do not commit or stage.
