# Brief: P3-18 GPS status batch, exit review

Agent: `meshkit-code-reviewer`, Opus, effort high (no MeshKit `Crew/` or wire-format change; the spec change is one node-config value).

## Scope
Review commits e36d5d2 and 640e19d (base 97bb53e). Get the diff with:

    git diff 97bb53e 640e19d -- . ':!spec/vectors/' ':!docs/' ':!plan.md' ':!decisions.md'

Read `spec/vectors/node_config.json` only if a finding needs it. Read each named file once, then report.

## What changed
- `Sources/MeshKit/AppSupport/NodeGpsState.swift` (new): the node GPS state (unknown / no GPS / off / on, no fix / on with fix, satellites, fix age; "last fix N ago" at 1 h or older), the plain-words text for Crew, Status and Map, the sharing note, and `FixGpsGate` (Fix GPS shown only while off, with a grey caption when it can't run).
- `Sources/MeshKit/Session/Session.swift`: `nodeGpsModeRaw()` returns the raw gps_mode. It is nil unless the session is ready and the node's settings dump included a position section. Nil maps to "unknown", never "off".
- Simulation (`SimulatedFirmware.swift`, `SimulatedNode*.swift`): setGpsMode, a satellite count on setOwnPosition, clearOwnPosition. `App/Debug/SimulationDriver.swift` and `LaunchOptions.swift`: the `-SimGps off|nofix|fix` launch argument.
- App: GPS line and sharing note on the node card (`NodeSection.swift`), Status "GPS" row (`StatusTab.swift`), Map row that opens the node card (`MapTab.swift`, `RootView.swift`, `CrewTab.swift`). Fix GPS in `SetupSection.swift` / `AppModel.swift` runs the existing `checkNode()`, then opens the existing Apply dialog 0.6 s after the scroll (`SetupSection.presentFixGpsApply`). There is no new write path.
- Spec 13.3 row 6: position_broadcast_secs 600 -> 120 (provisional section, no version bump). Same value in `NodeConfigPlan.swift`, `AirtimePolicy.swift`, the simulated firmware, `tools/configure-node.sh`, `tools/ref_python/`, and `tools/vectors/generate.py` (its hard-coded "already configured" node states also moved to 120; new vector case `configured_before_p3_18_broadcast_600`).

## Focus
1. `Session.nodeGpsModeRaw()`: can it return a stale or wrong value after a reconnect, a Check node, or an Apply? Does any path show "off" when the mode is unknown?
2. `NodeGpsState` / `FixGpsGate`: state mapping and edge cases (fix age boundaries, zero satellites, a fix but GPS off, clock skew).
3. Fix GPS wiring: the `fixGpsRequested` flag can linger if the setup section is never built (known, from the handoff). Check whether it can trigger an unintended Apply later, and the 0.6 s delay racing view changes. Confirm Apply writes only the position section when only gps_mode differs (spec 13.4).
4. The 120 s change: every place that used 600 changed consistently. A node configured before P3-18 (600) must show as needing Apply and must not be treated as already configured. The airtime estimate must be updated.
5. The tests added in `NodeGpsStateTests`, `SessionGpsModeTests`, `SimulatedNodeGpsTests`, and the NodeConfig test changes: do they assert what they claim? A known accepted deviation: the second real-capture test patches 600 in memory.

Spec sections: `spec/PROTOCOL.md` 13.3 and 13.4 only. Context: `docs/briefs/phase3-gps-node-status.md`, `-step2-meshkit.md`, `-step3-app.md`, `-step7-broadcast-120.md`; the P3-18 entry in `decisions.md`.

## Rules
Do not edit the repo. Build or test only in `.build-review/`. `tools/agent_usage.py` is modified by another chat; ignore it.
