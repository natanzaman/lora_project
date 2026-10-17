# fable-40 P2B: brief I-7, crew epoch on MeshClient events (decision F40-2B-3, Natan 2026-10-17: "stamp it")

Read `docs/archive/briefs/fable40-p2b-common.md` first (absolute worktree path, rules, report format), then this. Build folder: `.build-impl-2`. Tests first.

## Why
Events buffered in a host's `events()` stream when `setCrew` returns can still belong to the old crew; the host changes its crew data outside its event loop, so it needs to tell them apart. The demo gates by crew key id (`pumpCrewKeyId`, `MeshRuntime+Events.swift` ~33-60, `MeshRuntime.swift` 121 and 225), which fails on A→B→A and leave-and-rejoin A. A monotonic epoch fixes it for every host; festy then needs no gate.

## API (exact)
- `MeshClient` keeps `crewEpoch: Int`, starting at 0, `+= 1` every time the client's crew value changes: in `setCrewNow` right where `crew = invite` is assigned (after the no-op early return and after `detachCrew`), and where `startNow`/reconcile first assigns a non-nil or differing crew. Never decreases; `stop()` does not reset it. Public read: `public var crewEpoch: Int { get }` on the actor (async access).
- `public func setCrew(_ invite: CrewInvite?) async -> Int` with `@discardableResult`: returns the epoch after the switch (the current epoch when it was a no-op, stopped, or not started). Also `MeshClientSnapshot.crewEpoch: Int` (memberwise init gets a defaulted parameter, placed so existing callers still compile).
- `MeshClientEvent.delivery(DeliveryUpdate, crewEpoch: Int)` and `.connectGuard(NodeConfigGuardEvent, crewEpoch: Int)`. The stamp is the epoch current when `attachCrew` created that engine/guard (capture it there; do not re-read at emit time). Every other case is unchanged.
- Doc comment on `MeshClientEvent` and on `setCrew`: the host rule is "keep `latestEpoch = max(snapshot.crewEpoch, setCrew's result, every stamp seen)`; drop a `.delivery`/`.connectGuard` whose stamp is below it".

## Host change
Replace the key-id gate in the demo (`pumpCrewKeyId`, `activeCrewKeyId` only where it served the gate; keep what else uses `activeCrewKeyId`) with that epoch rule: a `latestCrewEpoch` on `MeshRuntime`, set from the snapshot and from the `setCrew` result, raised by stamps seen, and the `.delivery`/`.connectGuard` handlers drop stale stamps. `Sources/meshctl/CLIWatchCommand.swift` mentions `.delivery(`: check whether it pattern-matches `MeshClientEvent`; if it does, report it (do not edit meshctl).

## Files you may edit
`Sources/MeshKit/AppSupport/MeshClient.swift`, `MeshClientTypes.swift`; tests under `Tests/MeshKitTests/MeshClient/` (`MeshClientCrewTests.swift`, `MeshClientRig.swift`, new files allowed) and any other MeshKit test that fails to compile because of the new case shape; `App/Model/MeshRuntime.swift`, `MeshRuntime+Events.swift`, `MeshRuntime+Actions.swift`.

## Tests (each written first)
1. Epoch is 0 before any crew, 1 after `start(crew: A)`, 2 after `setCrew(B)`, 3 after `setCrew(A)` (A→B→A gives a new epoch, not A's old one); `setCrew` returns it; a no-op `setCrew` (same invite) returns the same epoch and does not bump it; `snapshot().crewEpoch` agrees.
2. A delivery event from the engine before a switch carries the old epoch, one after carries the new; with events left unread across `setCrew(B)` then `setCrew(A)`, the old A stamp is below the latest.
3. `.connectGuard` events are stamped the same (the existing guard test rig may need a helper).
4. Stop then `setCrew` returns the last epoch.
Existing tests that match `.delivery(let u)` / `.connectGuard(let e)` move to the two-field shape.

## Done
Whole-package `swift test --scratch-path .build-impl-2 -Xswiftc -warnings-as-errors` passes, zero warnings. The orchestrator builds the demo app: list every `App/` change precisely. Report per the common brief.
