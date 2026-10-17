# Brief: fable-40 Phase 2 group 2D (store and simulator)

Orchestrator: session `(fable-40) P2D: store and simulator`, branch `claude/lora-fable40-p2d-store-sim-508171` (cut from `main` `4292c94`). Plan: `docs/briefs/fable40-p2.md` (section 3 rows "6 rest" and "15", section 4 "Wave 1" bullet 2D and the "Shared file" paragraph). Evidence: `docs/briefs/fable40-post-p4-review-findings.md` Table 1 rows 6 and 15. Decisions: `decisions.md` F40-4, F40-D1.

Two pieces, two implementers in parallel on disjoint files. Never edit a file outside your piece's list. Do not read `docs/` beyond this brief; do not run `tools/check.sh`; never stage or commit.

Group 2A edits `DeliverySnapshot` (everything above the `/// One JSON file, written atomically` doc comment in `Delivery/DeliveryStore.swift`) and `NodePosition` construction in parallel: do not touch those regions.

## Piece S: `FileDeliveryStore` onto `AtomicJSONFile` (Opus high, build folder `.build-impl-1/`)

Data-loss class: the file holds the outbound queue, pending receipts and the replay window.

Files you may edit:
- `Sources/MeshKit/Delivery/DeliveryStore.swift`: only the `FileDeliveryStore` actor (from `/// One JSON file, written atomically` to the end of the file).
- `Tests/MeshKitTests/Delivery/DeliveryFileStoreTests.swift`, and a new `Tests/MeshKitTests/Delivery/DeliveryFileStoreAtomicTests.swift` if you want a separate file.

Read first, once: `Sources/MeshKit/AppSupport/AtomicJSONFile.swift` (the helper: `read()`, `write(_:)`, `quarantine()`, `hasQuarantinedFile()`, `keptCorruptFiles`), the `FileDeliveryStore` part of `DeliveryStore.swift`, and `Tests/MeshKitTests/Delivery/DeliveryFileStoreTests.swift`. For the pattern, `Sources/MeshKit/AppSupport/AppStateStore.swift` already uses the helper.

What to do:
1. Tests first (run them green against the current code where they only pin behaviour that must not change; each test for new behaviour must fail before the change):
   - an existing on-disk file at each of versions 1, 2 and the current version (build the bytes by hand, not by calling the new save) still loads with queue, pending receipts and replay window intact;
   - a file with a NEWER version (currentVersion + 1) is quarantined (`<name>.corrupt-<ms>`, 0600, bytes identical to the original), `load()` returns nil, and a later `save` writes a fresh file without touching the quarantined copy (the store's own version policy, F40-4: it quarantines a newer file, unlike `AppStateStore` which leaves it in place; keep that);
   - an undecodable file is quarantined and `load()` returns nil; a file that exists but cannot be read (mode 000 or a directory in its place) THROWS and is not quarantined (skip the mode-000 case when running as root);
   - crash-safe write: when `save` fails (for example the target directory is read-only, or the url's parent is a file), `save` throws, the previous file is byte-identical and no `.tmp-` file is left in the directory; a successful save leaves exactly one file and no temp file;
   - the existing mode, directory-mode, prune and same-millisecond tests keep passing unchanged.
2. Replace the store's private copies (`writeOwnerOnly`, `posixError`, `moveAside`, `pruneCorruptFiles`, the directory creation in `save`) with an `AtomicJSONFile(url:clock:keptCorruptFiles: Self.keptCorruptFiles)` held by the actor. Keep unchanged: the public API (`init(url:clock:)`, `public let url`, `public static let keptCorruptFiles = 3`, `load`, `save`), the version policy (versions `1...DeliverySnapshot.currentVersion` load; any other version, and any decode error, quarantine and return nil), the JSON encoder settings (`.sortedKeys`), and the doc comment on the type (adjust only where the text names removed code). Quarantine must not happen for a read error: `file.read()` throws as it is.
3. Do not edit `AtomicJSONFile` (shared with `AppStateStore`). The deferred minors in F40-D1 (wall-clock quarantine names, stray temp files after a crash, `fsync` versus `F_FULLFSYNC`) stay deferred: if you find the move makes one worse, report it, do not fix it.

Done: the new tests pass; `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` is green for the whole package (report the counts); no `FileDeliveryStore` caller needed a change (check with grep over `Sources`, `Tests`, `App`).

## Piece F: `Friend.positionTimeMs` (Sonnet high, build folder `.build-impl-2/`)

Today `SimulatedNode.Friend` has no time, so the node-info dump (what the phone reads in the handshake) stamps every friend's `lastHeard` and `Position.time` with "now": a friend last seen ten minutes ago looks fresh, and the host's NodeDB age is wrong.

Files you may edit:
- `Sources/MeshKit/Simulation/SimulatedNode.swift`: the `Friend` struct and `moveFriend` only.
- `Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift`: `nodeInfo(_:nowMs:)` and `protoPosition`'s time only. Never touch how `NodePosition` is constructed anywhere (group 2A changes it) and never touch `positionPacket` (a live position packet is stamped "now", which is right).
- Tests: a new `Tests/MeshKitTests/Simulation/SimulatedNodeFriendTimeTests.swift` (use `SimulatedNodeTestSupport.swift` for the rig; `ManualClock`, no sleeps).

Read first, once: the `Friend` struct and `moveFriend` in `SimulatedNode.swift`, `nodeInfo`/`protoPosition` in `SimulatedNode+Firmware.swift`, `Tests/MeshKitTests/Simulation/SimulatedNodeTestSupport.swift`, and the position test at `SimulatedNodeSessionTests.swift` near line 100 for how a test reads the dump.

What to do:
1. `Friend` gains `public var positionTimeMs: Int64?` (ms since epoch, when the friend's `position` was taken; nil = unknown), a trailing `init` parameter `positionTimeMs: Int64? = nil` (existing call sites keep compiling), `Equatable` unchanged.
2. `nodeInfo(_:nowMs:)`: `lastHeard` and the dump's `Position.time` come from `friend.positionTimeMs` when set (seconds, same clamping as today), else `nowMs` as today. A friend without a position keeps `lastHeard = now`.
3. `moveFriend` records `positionTimeMs = clock.nowMs()` on the friend (under the same lock as the position update), so a later reconnect dump reports when the friend last moved.
4. Tests first, each fails before the change: (a) a friend with `positionTimeMs` ten minutes before the clock appears in the handshake NodeDB with that `lastHeard` and position time (assert on the decoded values the way the neighbouring tests do); (b) a friend with a position but no `positionTimeMs` still gets "now" (regression pin); (c) after `moveFriend` at time T and the clock advanced, a fresh connect reports T, not the later time; (d) a friend without a position keeps `lastHeard = now` even with `positionTimeMs` set.

Done: new tests pass; `swift test --scratch-path .build-impl-2 -Xswiftc -warnings-as-errors` is green for the whole package (report the counts). Report anything in the demo App (`App/Debug/SimulationDriver.swift`) that would want to pass the new field; do not edit it.
