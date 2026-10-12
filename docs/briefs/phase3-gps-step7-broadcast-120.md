# Agent brief: P3-18 Part 4, position broadcast 600 s to 120 s (Swift side)

Written 2026-10-12 by the orchestrator for one `meshkit-implementer` (build folder `.build-impl-1`, checkpoint `.build-impl-1/checkpoint.md`). Batch brief: `docs/briefs/phase3-gps-node-status.md`, Part 4. The user confirmed 120 s (do not ask again). Part 3 (a separate one-field GPS write) was dropped by the user on 2026-10-12: do not build it.

## What changed in the contract (already done by the orchestrator)
- `spec/PROTOCOL.md` 13.3 row 6: `position_broadcast_secs` = 120 (was 600). Read section 13.3 only. The order rule (channels before the position config) and the smart distance 25 m are unchanged.
- `spec/vectors/node_config.json` regenerated: every old case changed only `position_broadcast_secs` 600 -> 120; one new diff case `configured_before_p3_18_broadcast_600` (a node still at 600 differs in exactly `position.position_broadcast_secs`, writes begin / set_config position / commit). The Swift vector tests must pass against it unchanged.
- `tools/configure-node.sh` now writes 120 (orchestrator).

## What to do
1. `Sources/MeshKit/NodeConfig/NodeConfigPlan.swift` (~line 466): the planned value 600 -> 120. Nothing else in `NodeConfig/` changes.
2. `Sources/MeshKit/AppSupport/AirtimePolicy.swift`: `normalPositionBroadcastSecs` 600 -> 120 (the node's normal interval assumption). Leave `raisedPositionBroadcastSecs` (1800, never applied, decision P3-1) as it is. `NodeGpsState.sharingNote()` reads this default, so the Crew card will say "about every 2 min".
3. `Sources/MeshKit/Simulation/SimulatedFirmware.swift`: the scenarios that model a node set up by the plan use 120 (`configured`, ~line 107). The `otherCrew` value (~line 130) is arbitrary: set it to 120 too so no scenario carries the old plan value. The factory scenario keeps its factory values.
4. Tests: update every test and fixture that asserts the old planned 600 (`grep -rn '600\b' Tests/` and `positionBroadcastSecs`), e.g. `Tests/MeshKitTests/Fixtures/Fixtures.swift`, `Tests/MeshKitTests/Fixtures/MockFirmware.swift`, `NodeConfig/NodeConfigExecutorTests.swift`, `Simulation/SimulatedNodeConfigTests.swift`, `CLI/CLIConfigureNodeTests.swift`, `AppSupport/AirtimeGovernorTests.swift`, `AppSupport/NodeGpsStateTests.swift`. Do NOT edit captured real-node data (`Tests/Fixtures/real/` or any recorded dump): a test that compares the plan with a real node configured at 600 must now expect exactly `position.position_broadcast_secs` to differ; say which tests those were.
5. Add one test: a node configured with the old plan (600) reports exactly `position.position_broadcast_secs` as differing, and apply writes only the position section inside one transaction (begin, set_config position, commit) with 120. Use the simulated node or the mock firmware, whichever the existing executor tests use.
6. App: `App/Model/MeshRuntime+Events.swift` uses `decision.positionBroadcastSecs` only for the busy-channel line: check it still reads correctly; do not edit it unless it states 600.

## Files you may edit (nothing else)
`Sources/MeshKit/NodeConfig/NodeConfigPlan.swift` (the one value), `Sources/MeshKit/AppSupport/AirtimePolicy.swift`, `Sources/MeshKit/Simulation/SimulatedFirmware.swift`, and test files under `Tests/MeshKitTests/` (not captured real data). Not: `spec/`, `tools/`, `proto/`, `Sources/MeshProto/`, `App/` (report instead), `Package.swift`, `plan.md`, `decisions.md`, `docs/`. Do not read `tools/ref_python/` or `tools/vectors/`.

## Done criteria and commands
- `swift build --scratch-path .build-impl-1` 0 warnings; `swift test --scratch-path .build-impl-1` all green (full suite once at the end).
- `grep -rn '\b600\b' Sources/MeshKit` shows no position-interval 600 left.
- Report: files changed, the tests that compared with a real 600 s node and how they now read, test count, open questions. Do not commit or stage.
