# fable-40 P2B: exit review brief (meshkit-code-reviewer)

Review the code group 2B added or changed. Worktree (read only; do not edit anything outside your build folder): `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-p2b-meshclient`, branch `lora-fable40-p2b-meshclient`, review range `eb6c745..HEAD`. Build folder for any confirming test run: `.build-review`. Read each named file once, then report. Design: `docs/archive/briefs/fable40-p2b-design.md` (sections 2, 3, 5, 11, 12 matter most). Decisions already taken are in `decisions.md` (F40-2B-1 to 5): challenge them in a separate list, do not count them as findings.

## Paths
- `Sources/MeshKit/AppSupport/MeshClient.swift`, `MeshClientTypes.swift`
- `Sources/MeshKit/AppSupport/PairingState.swift`, `PairingStateStore.swift`, `AppState.swift` (embeds `PairingState`), `StatusSummary.swift`
- `Sources/MeshKit/AppSupport/NodeDiscovery.swift`, `BLENodeDiscovery.swift`
- `Sources/MeshKit/Transport/BLE/BLETransport.swift` (`restored(central:)` now async)
- `Sources/MeshKit/Simulation/SimulatedWorld.swift`
- Demo app: `App/Model/MeshRuntime.swift`, `MeshRuntime+Actions.swift`, `MeshRuntime+Events.swift`, `DemoPairingStore.swift`, `AppServices.swift`, `App/Debug/SimulatedWorld.swift`
- Tests (to judge coverage, not to review line by line): `Tests/MeshKitTests/MeshClient/*`, `AppSupport/PairingState*`, `BLENodeDiscoveryTests`, `BLE/BLETransportRestoreTests`, `Simulation/SimulatedWorldTests`

Out of scope (owned by other groups; if you see a bug there, list it under "other groups" with file and line): `Sources/MeshKit/Location/*`, `Delivery/DeliveryEngine.swift`, `Sources/MeshKit/Session/*`, `Sources/meshctl/`.

## Focus (most important first)
1. **Pairing-state data loss.** Flat encoding drift (the persisted `PairingState` inside `AppState` must still decode old `AppState` files); quarantine and `newerVersion` handling in `FilePairingStateStore` versus `FileAppStateStore` (policy parity: a corrupt or newer file must never be overwritten by an empty state); `DemoPairingStore` saving (every save path, ordering against crew switch, unpair and app termination); a save that races with `setCrew`/`unpair`.
2. **Crew switch order (design R1) and the stale-event gate.** Can old-crew `.delivery` or `.connectGuard` events reach the host after `setCrew` returned? The demo currently drops them until the key id of the next `.pairingChanged` matches (F40-2B-3). Say whether the race is real inside `MeshClient` and whether a crew generation stamped on events would be the right fix.
3. **Generation checks in the pumps** (event, position and delivery pumps): a pump task from a previous Session must not publish into a new one; `stop()` during `start()`, during a restore, during connect, during an intent; intents running one at a time; `pair`/`setCrew`/`unpair` before `start()` being no-ops.
4. **`BLETransport.restored(central:)` async**: cancellation and timeout (a cancelled or timed-out restore still returns a transport when the restore list has an id: Hub and Natan decided this on 2026-10-16), leaks of the continuation, double resume, state left behind in the central.
5. **Demo behaviour changes from the port (I-5)**: reconnect link row, unpaired queue after a crew switch, `pairedNodeName` after unpair (known, F40-2B-5), resume with the node missing keeps the pairing.
6. `BLENodeDiscovery`/`SimulatedWorld`: scan lifecycle, duplicate ids, interval clamping, anything that can hang a scan or leak a task.
7. Sendable and actor-isolation problems, public API that leaks internal types, secrets (crew key, PIN, invite) reaching logs, `description`s or diagnostics.

## Method
Follow your agent file (severity scale: contract-breaking, security, data-loss, bug, minor; numbered findings with file and line, how each was confirmed, fix, a test that would catch it). You may run existing tests in `.build-review` to confirm a finding. Check `git status` is unchanged when you finish. Report list: findings; challenges to documented decisions; other groups; test-coverage gaps worth closing.
