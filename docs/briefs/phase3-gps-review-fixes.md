# Brief: P3-18 exit review fixes

Agent: `meshkit-implementer`, Sonnet, effort medium (all findings are bug or minor).

## Goal
Fix the confirmed findings of the P3-18 exit review (reviewer: meshkit-code-reviewer, Opus). The findings are quoted below in short form; the review brief is `docs/briefs/phase3-gps-exit-review.md`. Write each fix's test first. The user decided the open questions (2026-10-12); they are written into each item. Do not change other decisions; report questions back.

Context: `docs/briefs/phase3-gps-step2-meshkit.md` and `-step3-app.md` (decisions 4 and 5 of step 2 are changed by items 1 and 3 below). Spec: `spec/PROTOCOL.md` 13.3 and 13.4 only. Standing rules: `docs/hardware.md`.

## Items

1. **Sharing note from the node's own value (bug).** `NodeGpsState.sharingNote` uses `AirtimePolicy().normalPositionBroadcastSecs` (120). Nodes set up before P3-18 are at 600, so the note understates the real interval 5x.
   - Add `Session.nodePositionBroadcastSecsRaw() -> UInt32?` next to `nodeGpsModeRaw()`, gated the same way (`.ready` and position section seen in this dump).
   - Build the note from that value. When it differs from the plan value, add one line: "Check node to update it." When it is nil, show no note (unknown).
   - Tests: `SessionGpsModeTests`: 600 from a dump at 600; nil without a position section; nil while handshaking. `NodeGpsStateTests`: `sharingNote(broadcastSecs: 600)` reads "about every 10 min" plus the update line; 120 gives no update line.

2. **Fix age (bug).** `NodeGpsState.make` takes the age from `ownPosition.orderingTimeMs` = `Position.time` (probably the send time, not the GPS solution time), falling back to `receivedAtMs` (reset at each handshake and broadcast).
   - Add an optional `gpsTimestampMs: Int64? = nil` to `NodePosition` (default nil so the other call sites do not change), set from `Position.timestamp` when it is non-zero, in `NodePosition.swift` line 46 area.
   - When `gpsTimestampMs` is set: "fix N ago" from it (existing wording and the 1 h boundary).
   - Otherwise, when `Position.time` is non-zero: say "position sent N ago" instead of "fix N ago". Keep the 1 h boundary wording consistent ("last position sent N ago").
   - Never use `receivedAtMs` as an age: with neither, show the fix line with no age.
   - Tests: `time` = now and `timestamp` = now - 2 h gives an old fix ("last fix 2 h ago"); `timestamp` 0 and `time` = now - 5 min gives "position sent 5 min ago"; `fixTimeMs` 0 with `receivedAtMs` = now never says "just now" or any age.

3. **Fix GPS opens Apply for unrelated differences, or for another crew's node (bug).**
   - `SetupSection.presentFixGpsApply` (or the helper from item 5): present the dialog only when the differences contain `position.gps_mode`. Otherwise present nothing and leave the differences on screen. If GPS is already on, the refreshed GPS line already shows it.
   - `FixGpsGate.evaluate`: add a `crewMatch: Bool?` input. When it is not `true`, the button is disabled with the caption "Set up this node for your crew first." Update the call in `NodeSection.swift` (around line 105).
   - Tests: `NodeGpsStateTests`: gate disabled with that caption for crewMatch false and nil. Pure helper test: ids without `position.gps_mode` do not present.

4. **GPS line trusts an unsaved dump (bug).** Spec 13.4: a node with an open transaction dumps unsaved values. In `MeshRuntime+Events.swift` `refreshStatus`, use `.unknown` while `model.pairedNodeMarked` is true or `ctx.executorStatus.nodeRestarting` is true. Put the mapping in a pure MeshKit function (e.g. a `NodeGpsState.make` parameter `nodeUnsettled: Bool`) so it can be tested.
   - Test: `NodeGpsStateTests`: DISABLED or ENABLED with `nodeUnsettled: true` gives `.unknown`.

5. **Fix GPS request can linger or fire late (bug, low).** `AppModel.fixGps()` sets `fixGpsRequested`; `SetupSection` consumes it on `onChange` and opens the dialog 0.6 s later, and re-sets `setupRequested`.
   - Replace the flag with the result of this check run: after `checkNode()` returns, `fixGps()` stores the differing ids in `model.fixGpsApplyIds: [String]?` only if they contain `position.gps_mode` (item 3).
   - `SetupSection` presents on appear or on change of that value, then clears it. Do not re-set `setupRequested` from the view. Keep the 0.6 s scroll delay only if the dialog still needs it, and drop the request if the Crew tab is no longer shown when it fires.
   - Clear `fixGpsApplyIds` in `resetSetup()`, `attachCurrentCrew()`, `resetNodeDerivedState()`, unpair, and on any `setup` change to ids different from the stored ones.
   - Put the "present or not" decision in a pure MeshKit helper, and test: a manual Check node after an unconsumed Fix GPS does not present; a crew change clears the request.

6. **Test strength (minor).** In `SimulatedNodeGpsTests.testAConfiguredNodeWithGpsOffDiffersOnlyInGpsModeAndApplyTurnsItOn`, also assert `adminVariants == ["begin", "config position", "commit"]` and `report.written`, as the 600 s executor test does.

7. **Doc (minor).** `docs/hardware.md:171`: the "what it applies" list for `tools/configure-node.sh` still says `position_broadcast_secs 600`; make it 120 (the script already writes 120).

## Files you may edit
- `Sources/MeshKit/AppSupport/NodeGpsState.swift` (and a new `Sources/MeshKit/AppSupport/FixGpsRequest.swift` if you want the item 5 helper separate)
- `Sources/MeshKit/Session/Session.swift`
- `Sources/MeshKit/Location/NodePosition.swift`
- `App/Model/AppModel.swift`, `App/Model/AppModelTypes.swift`, `App/Model/MeshRuntime.swift`, `App/Model/MeshRuntime+Events.swift`, `App/Model/MeshRuntime+Actions.swift`
- `App/Views/Crew/SetupSection.swift`, `App/Views/Crew/NodeSection.swift`
- `Tests/MeshKitTests/AppSupport/NodeGpsStateTests.swift` (and a new `FixGpsRequestTests.swift` beside it if you add the helper file)
- `Tests/MeshKitTests/Session/SessionGpsModeTests.swift`
- `Tests/MeshKitTests/Simulation/SimulatedNodeGpsTests.swift`
- `docs/hardware.md` (line 171 only)

Do not edit `spec/`, `decisions.md`, `plan.md`, or `tools/agent_usage.py` (another chat owns it). Never commit.

## Done when
- Every item has its test, written first, and it passes.
- `tools/check.sh --quick NodeGpsState SessionGpsMode SimulatedNodeGps` passes (add any other suites your changes touch; see `docs/testing-map.md`), and the App target builds for the iOS Simulator with 0 warnings. The orchestrator runs the full gate.
- Report: per item, the files changed and the test names; any question you could not settle; your model and tokens.
