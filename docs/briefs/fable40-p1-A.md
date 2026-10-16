# Brief P1-A: AtomicJSONFile + AppStateStore + NodeMarkStore (fable-40 Phase 1, #6)

Implementer: Opus, high (data-loss class). Build folder `.build-impl-1`. Never commit or stage. Orchestrator owns git, `plan.md`, `decisions.md`.

## Goal
Extract the atomic 0600 write and the `.corrupt-<ms>` quarantine (0600, pruning) that exist as near-copies in `AppState.swift` (store part, lines ~255-377: `FileAppStateStore`, `writeOwnerOnly`, `moveAside`, `pruneCorruptFiles`) and `NodeConfig/NodeMarkStore.swift` (~lines 61-80 load policy, 142-165 quarantine/atomic write) into ONE new public helper `Sources/MeshKit/AppSupport/AtomicJSONFile.swift`, and move both stores onto it. `DeliveryStore.swift` is NOT touched (Phase 2; it is also a Phase 4 file).

## Design (fixed; do not widen)
- `AtomicJSONFile` is a `Sendable` public struct/class over a file `URL` (+ `MeshClock`) that does only: (a) atomic write: temp file created 0600 next to the target, fchmod 0600, iOS file protection key as today, write loop with EINTR, fsync, close, rename; creates the directory 0700; (b) quarantine: move the file aside as `<name>.corrupt-<ms>` (`-n` suffix on collision), copy if move fails, chmod 0600, prune to the newest N (keep today's constant, `keptCorruptFiles`); (c) a read helper that returns raw `Data?` (nil when missing).
- It owns NO version or validation policy. Each store keeps its own policy and calls the helper:
  - AppState: `load()` throws `AppStateError.newerVersion` for a newer file and never quarantines or overwrites a newer file (`save` re-checks the stored version first); an undecodable file is quarantined and `load()` returns nil. Behaviour identical to today.
  - NodeMarks: fail closed on a newer version, quarantine other mismatches, "a quarantined file but no file = corrupt" rule exactly as in `NodeMarkStore.swift:61-80`. Behaviour identical to today.
- The one intended behaviour change: NodeMarks' quarantined copy becomes 0600 (the old code at `:142-158` did not chmod it). Add a test for it.
- Keep `FileAppStateStore(url:clock:)` and `FileNodeMarkStore(url:)` initialisers and all public API unchanged (festy_app uses them). Public types `Sendable`, memberwise public init, short `///` comments saying why.
- Quarantine file naming and pruning order must stay byte-compatible with today's (existing fixture tests and on-disk files from the shipped app).

## Files you may edit/create
- NEW `Sources/MeshKit/AppSupport/AtomicJSONFile.swift`
- `Sources/MeshKit/AppSupport/AppState.swift` (store part only; leave the `AppState` value type alone)
- `Sources/MeshKit/NodeConfig/NodeMarkStore.swift`
- NEW `Tests/MeshKitTests/AppSupport/AtomicJSONFileTests.swift`
- Existing AppState store tests and NodeMark store tests (find them with grep; only to add cases, never weaken one).

## Tests first (each must fail without the change where it is new behaviour)
AtomicJSONFile: atomic replace leaves old content intact when the write fails midway (e.g. unwritable directory) and leaves no temp file; file mode is 0600 and directory 0700; corrupt file quarantined with `.corrupt-<ms>`, mode 0600, collision suffix, pruning keeps the newest N; missing file reads nil. Stores: existing AppState/NodeMark fixture files still load; NodeMarks quarantined copy is 0600; AppState never overwrites or quarantines a newer-version file; NodeMarks fails closed on newer, quarantines other mismatches, and the "quarantined but no file" rule. Existing store tests are the oracle: run them unchanged first.

## Commands
`swift build --scratch-path .build-impl-1`, `swift test --scratch-path .build-impl-1 --filter <Name>`; finish with the full `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors 2>&1 | tail -30`. No warnings. Do not run `tools/check.sh`.

## Report
Files created/changed, tests added, test results, any open question (do not decide design questions).
