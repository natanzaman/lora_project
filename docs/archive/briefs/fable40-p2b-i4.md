# P2B I-4: scripted world in MeshKit/Simulation, plus F40-2A-2

Model: Opus, high. Build folder `.build-impl-1` (the slot is free in round 2). Rules: `docs/archive/briefs/fable40-p2b-common.md` (read first). Design: `docs/archive/briefs/fable40-p2b-design.md` section 6, section 8 "World" tests, section 10 round 2.

## Part A: `SimulatedWorld`

### Files you may create or edit
New `Sources/MeshKit/Simulation/SimulatedWorld.swift`, new `Tests/MeshKitTests/Simulation/SimulatedWorldTests.swift`. `SimulatedLink.swift`, `SimulatedNode*.swift` stay untouched (if something is missing there, report it).

### What to build
`public final class SimulatedWorld: NodeDiscovery, @unchecked Sendable`, generalised from the demo's `App/Debug/SimulatedWorld.swift` (read it once; it is a DEBUG-only demo class and I-5 later turns it into a factory; do NOT edit it): `public struct Entry { id, name, rssi, node: SimulatedNode }` (the link is created inside the world: one `SimulatedLink` per entry, kept in a private table), `public init(entries:clock:scanIntervalMs: Int64 = 2_000)`, `entries`, `entry(_:)`, `setFriends(_:)` (every entry's node), and the `NodeDiscovery` protocol (`Sources/MeshKit/AppSupport/NodeDiscovery.swift`):
- `scan()` yields every entry each interval with the demo's small RSSI wobble `(round + Int(rssi.magnitude)) % 5 - 2`, sleeping on `clock` (not `Task.sleep`, so `ManualClock` drives it); ends when the consumer stops.
- `transport(for:crew:firstPairing:)` sets the node's crew and returns that entry's `SimulatedLink` transport (one per pairing, R12: look at `SimulatedLink.makeTransport()` and its docs about retiring the previous transport); unknown id gives nil. No `ProbingTransport` (deleted; do not recreate it).
- `crewChanged` forwards to the node; `restoredTransport` nil; `waitUntilReady` and `release` no-ops; `bluetoothStates` nil (the protocol default).
The demo's three nodes, friends Ari/Bo/Cy and the `factory`/`configured`/`othercrew` mapping stay in the demo (not yours).

### Tests first (design section 8, "World")
Scan yields every entry per interval on `ManualClock`; `transport(for:)` sets the crew and a `Session` handshakes over it; unknown id gives nil; a second pairing retires the first transport; `crewChanged` reaches the node; an entry whose node has `setPairingSucceeds(false)` fails connect. Look at existing tests under `Tests/MeshKitTests/Simulation/` and `SimRig` for the Session rig pattern.

## Part B: F40-2A-2 (a separate, small fix)

### Files you may edit
`Sources/MeshKit/AppSupport/StatusSummary.swift` (only `CrewMemberRow.rows`) and `Tests/MeshKitTests/AppSupport/StatusSummaryTests.swift`.

### Problem
`CrewMemberRow.rows` computes `stamp = position.orderingTimeMs > 0 ? position.orderingTimeMs : (node.lastHeardMs ?? 0)` (line ~135). `orderingTimeMs` is `fixTimeMs > 0 ? fixTimeMs : receivedAtMs`; for a NodeDB copy without node time (`origin == .nodeInfo`) `receivedAtMs` is the phone's handshake time, so a stale fix shows as fresh. `NodePosition.trustedFixTimeMs` (Sources/MeshKit/Location/NodePosition.swift, do NOT edit that file) returns nil for such a copy and the fix time otherwise (packet origin: its ordering time).

### Fix (orchestrator's decision)
`stamp` = `position.trustedFixTimeMs` when it is non-nil and > 0, else 0. A row without a trusted time has `ageText` "unknown" and `isStale` true (the code already does that for `stamp <= 0`). Ordering uses the same stamp, so such rows sort last (ties by node number). Drop the `node.lastHeardMs` fallback; update the doc comment on `ageMs`.
Test first: a friend whose position is a `.nodeInfo`-origin copy with `fixTimeMs == 0` and `receivedAtMs` equal to now must read "unknown" and stale, sorting after a row with a real fix time; a `.packet`-origin position with a fix time keeps its age; also pin that a nodeInfo-origin position WITH a node fix time shows that time's age. Run the test and see it fail before the fix. Existing tests in that file that relied on the `lastHeardMs` fallback must be updated to the new rule; list each changed test and why in your report.

## Done
World tests pass; the F40-2A-2 test failed before and passes after; whole package green with `-warnings-as-errors`; `SimulatedLink` and `SimulatedNode*` untouched. Report as in the common file; Part B gets its own paragraph.
