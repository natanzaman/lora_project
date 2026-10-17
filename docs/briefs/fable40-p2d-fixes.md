# Brief: fable-40 2D review fixes (minor, tests and one simulator line)

Build folder `.build-impl-1/`. Edit only: `Tests/MeshKitTests/Delivery/DeliveryFileStoreAtomicTests.swift`, `Tests/MeshKitTests/Simulation/SimulatedNodeFriendTimeTests.swift`, and `Sources/MeshKit/Simulation/SimulatedNode.swift` (`moveFriend` only). Do not stage or commit.

Findings from the exit review (as written):

1. The two failed-save tests ("read-only dir" and "parent is a file") assert "no temp file left", but `open(O_CREAT|O_EXCL)` fails (EACCES/ENOTDIR) before any temp file exists, so that assertion cannot fail; the cleanup is covered at helper level elsewhere. Fix: keep those tests but drop or reword the misleading "no temp file" claim to what they prove (old file byte-identical, save throws), and add one test where the store's `url` is a non-empty directory: `save` throws, the directory and its content are untouched, and no `.<name>.tmp-*` file exists in the parent (the rename step fails after the temp file was created, so cleanup is really exercised). Confirm this test fails if the `unlink` cleanup in `AtomicJSONFile.writeOwnerOnly` were absent (reason about it; do not edit that file).
2. `testANewerVersionIsQuarantinedAndALaterSaveLeavesTheCopyAlone` has no control showing quarantine came from the version check and not from a decode failure caused by the JSONSerialization round trip. Add the control: the same patched dictionary with `version = currentVersion` loads (non-nil, not quarantined). Also pin version 0 and a negative version as quarantined ("any other version").
3. `moveFriend` calls `clock.nowMs()` inside `locked {}`. Read `let now = clock.nowMs()` before the lock and use `now` inside it (as `answerPositionRequest` does). Do not touch `positionPacket`.
4. `SimulatedNodeFriendTimeTests` (a) and (d) build a separate `ManualClock()` only to borrow its start time. Use `rig.clock.nowMs()` after `SimRig.make` (or a named constant) so the test does not depend on two clocks agreeing.

Done: the affected tests pass; `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` is green (report counts). Report as usual.
