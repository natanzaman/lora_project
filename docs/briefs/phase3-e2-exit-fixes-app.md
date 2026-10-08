# Phase 3 exit fixes E2: app runtime, views, small library parts

Source: exit review of a44d624 (findings 1, 4, 5, 6, 7 and the one-line items). E1 (library marks fix) is already in the tree: the file mark store now throws `.corrupt` on EVERY load while a quarantined file exists, and the executor treats a lost mark file as "every node unconfirmed" (check reports `transactionUnconfirmed`; apply starts with the discard reboot). Edit only App/, Sources/MeshKit/AppSupport/, Sources/MeshKit/Delivery/DeliveryEngine.swift and their tests. Do not commit. Verify with the targeted swift tests plus the Simulator app build (see tools/check.sh for the exact xcodegen/xcodebuild lines, 0 warnings in Sources/ and App/).

## 1. A marked node can never be set up again (finding 1, major)
`MeshRuntime+Actions.swift` `checkNode` puts `model.setup = .failed(...)` when the report has `transactionUnconfirmed`/`transactionPending`; `applyNode` only runs from `.differences`; the failed card only offers "Try again". The executor clears a mark only through `apply` (discard reboot). Fix:
- Put the mapping "check report -> next action" in a pure helper in Sources/MeshKit/AppSupport (unit-tested): `transactionUnconfirmed` -> a "restart the node and set it up" action that runs `executor.apply`; other outcomes as today.
- In `SetupSection`, for that outcome show the explanation plus a button "Restart the node and set it up" behind a confirmation dialog (same style as the existing apply confirmation: the node restarts, about a minute, keep the phone close). It runs apply (new model entry point, e.g. `applyUnconfirmedNode()`; do not weaken the existing `applyNode(confirming:)` guard that requires the shown differences). The card should say which node is marked (by name/short id as other cards do).
- Test: helper unit test; and a Simulator note in your hand-back of how to repro (seed `Application Support/MeshKitDemo-Simulated/node-marks.json` with `{"version":1,"nodes":[1369440257]}` = 0x51A00001 = `SimulatedNode.ownNodeNum`, launch `-SimulatedNode -SimScenario configured`, Check node -> expect the new button -> Apply -> Done). Run that repro in the Simulator if you can.

## 2. App's own mark load (finding 2, app side)
`MeshRuntime.loadMarks()` (MeshRuntime.swift ~189) uses its own `FileNodeMarkStore` and, on error, keeps `markedNodes = []` although the comment says unknown marks count as marked. Make it true: on `.corrupt`, set a "marks unknown" flag that the published marks/StatusSummary treat as "restart the node before setup" (a persistent card, not a transient banner), and ensure this does not get cleared by a later successful empty load (the store now keeps throwing until a save). Share one store instance with the executor if that is simple. FailureExplainer already handles `NodeMarkStoreError`.

## 3. Old-crew data after leave / switch (finding 4)
- (a) `detachCrew` (MeshRuntime.swift ~364): take the engine out of the context (`let e = ctx.engine; ctx.engine = nil`) BEFORE the awaits so `send(text:)` cannot reach a stopping engine. Also make `DeliveryEngine.send` throw (a clear error) once the engine is stopped, and not persist. Engine unit test: send after stop throws and writes nothing.
- (b) `loadInvite` (MeshRuntime.swift ~171-177): when the stored `crewKeyId` differs from the Keychain invite's key id, clear `incoming` and remove the old `delivery-<oldKeyId>.json` before overwriting the crew name/key id. Move the decision logic into AppSupport as a pure function if practical and unit-test it.

## 4. Late results land on the wrong node (finding 5)
`applyNode` and `checkNode` catch paths (Actions ~192-195, ~225-230) must `guard context === ctx` before setting `model.setup` / calling `syncMarks`, like the success path. Also disable Unpair, Leave crew and Reconnect in the views while setup is `.checking`, `.applying` or `.restarting` (or a run is active).

## 5. Airtime governor fed duplicates (finding 6)
`MeshRuntime+Events.swift` ~110-131: feed `AirtimeGovernor.update` only when the own node's channel-utilization reading is a NEW sample (key on the own node's last-heard/telemetry time). Put the "is this a new sample" filter in AppSupport with a unit test that repeated identical readings count once.

## 6. New engine misses current airtime limits (finding 7)
`attachCrew` (MeshRuntime.swift ~320-358): call `await engine.setRetryLimits(ctx.retryLimits)` before `start()`.

## 7. One-liners
- `ping` (Actions ~281-297): consume the PingGate interval only after `session.send` succeeds.
- The "This node may hold an unsaved change" card (MeshRuntime.swift ~563): when the marked node is not the paired one, word it as another node (or hide it), do not claim it is "this" node.
- `InviteReveal`: remove `.textSelection(.enabled)` from the invite text (clipboard / Universal Clipboard).
- Wording only, no storage change: Keychain `...ThisDeviceOnly` items DO go into encrypted device backups (they restore only to the same device). Fix `storageSummary` ("Never in ... a backup") and the P3-2 sentence in decisions.md to say "not synced to iCloud and not restored to another device" instead of "not backed up".

## Out of scope
SimulatedNode memory growth, P3-1/P3-3 decisions, anything under Sources/MeshKit/NodeConfig.

Hand back: files changed, tests added, exact results (swift tests, Simulator build warnings), whether the Simulator repro ran, anything not done.
