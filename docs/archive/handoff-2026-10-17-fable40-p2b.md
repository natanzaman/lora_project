# Handoff report: fable-40 Phase 2 group 2B (MeshClient)
- Commit(s): `a863e31` step 0; `c90290d` round 1 (MeshClient, PairingState, BLENodeDiscovery, async `restored`); `e3bbb35` round 2 (SimulatedWorld, F40-2A-2); `728367d` round 3 (demo port); `c4cc010` docs; `301d901` chat-1b handoff; `158a80c` exit-review fixes (I-6) + decisions/plan; `260758b` this report; `c52fc8a` crew epoch (I-7, F40-2B-3 resolved by Natan: "stamp it"); I-8 commit (see the log, "P2B I-8"): epoch on `.pairingChanged` + `CrewEpochGate` after the Opus-high review of I-7 (Natan chose 1A). Branch `lora-fable40-p2b-meshclient` (from main `eb6c745`), not pushed, not merged. Working tree clean except the untracked `tools/ref_python/.venv` symlink (never add it).
- Gate: `tools/check.sh` on the final tree `c52fc8a`: ALL CHECKS PASSED on the third attempt; the first two failed ONLY on `SessionConnectErrorTests.testFailedConnectIsKeptUntilAConnectSucceeds` (2A test, `SessionConnectErrorTests.swift:95`, "timed out waiting for a condition"; passes alone 3 of 3 and in the earlier gates of today; flakes under whole-suite load; hub: fix it in 2A, I did not edit `Session/*` tests). swift build 0 warnings; swift test x3 (2027 tests per run, 0 failures, 2 skipped); iOS Simulator build and demo app build 0 warnings; xcodegen reproducible; Python vectors 1224 cases; Python unit tests 294; field report tests 34; secret scan 0 findings in 931 files.
- What changed (2B in total):
  - `MeshClient` actor + `MeshClientTypes` (pairing, Session, engine, executor, guard behind one facade; one-at-a-time intents; event stream with snapshot).
  - `PairingState` (flat-compatible with `AppState`), `FilePairingStateStore`.
  - `NodeDiscovery`/`BLENodeDiscovery` moved into MeshKit; `BLETransport.restored(central:)` is async, and now also takes `matching:` to find the paired id anywhere in the restore list.
  - `SimulatedWorld` in `MeshKit/Simulation`; F40-2A-2 fixed in `CrewMemberRow.rows`.
  - Demo app ported onto `MeshClient` (`DemoPairingStore`, `DemoWorld`).
  - Exit-review fixes (below).
- Decisions I made (that the user should know about):
  - Resume with the node missing keeps the pairing (design 2.3); `pair`/`setCrew`/`unpair` before `start()` are no-ops (challenged by the review, F40-2B-6).
  - `MeshClient` forces `autoReconnect = true` (a session ending in `.stopped` left the link stuck). Reverse: drop `forcingReconnect` and handle `.stopped` in `publishLink`.
  - A failed first pairing stops its parts at once and finishes (file check, release, events) as an intent; `stop()` waits for it. Reverse: revert the `failPairing` part of `158a80c`.
  - Crew epoch (I-7): `MeshClient.crewEpoch`, `setCrew` returns it, `MeshClientSnapshot.crewEpoch`, `.delivery`/`.connectGuard` stamped; demo `latestCrewEpoch` replaces the key-id gate (`adopt` raises the gate to `epochBefore + 1` before `setCrew`, relying on exactly +1 per change). `.session`/`.sender`/`.nodeConfig` not stamped. Reverse: revert `c52fc8a`. `setCrewNow` bumps the epoch also for `setCrew(nil)` when only the saved pairing names a crew (key lost).
  - `MeshClient.stop()` drops the crew invite from memory.
  - I-8 (review of I-7, Natan 1A): `.pairingChanged(_, crewEpoch:)` is the switch point in stream order (every epoch bump emits one, also at start over a same-crew mirror, without a save); the host clears there; `CrewEpochGate` is the tested host rule; the demo pre-raise is gone and the guard handler re-checks the stamp. Reverse: revert the I-8 commit. `adopt` on a stopped or unstarted client no longer clears old data (no switch point). Re-check (Opus medium): no regressions, 2 wording fixes done, F40-2B-7 (older demo `adopt` early return) deferred.
- Decisions needed from the user:
  1. (resolved by Natan 2026-10-17, see I-7 above.) New: the 2A flake above is a hub follow-up.
  2. F40-2B-5 (demo `pairedNodeName` not cleared on unpair): recommend defer.
  3. F40-2B-6 challenges (silent no-ops before `start()`, `stop()` not waiting for in-flight unpair/detach teardowns): recommend a small follow-up before the 0.4.0 tag.
- Contradictions with docs/plan/spec: design 2.2 comment "the pairing is gone" for node-not-found on resume is wrong; followed 2.3 (pairing stays).
- Exit review (`meshkit-code-reviewer`, Opus xhigh; nothing contract-breaking, security or pairing-state data loss; the flat encoding, store policy parity and `DemoPairingStore` order were checked and are fine):
  | finding | severity | verdict | fixed? |
  |---|---|---|---|
  | 1 `failPairing` outside the intent queue (old crew's delivery file recreated; new pairing's link overwritten) | bug | confirmed | `158a80c`, tests `MeshClientTeardownTests` |
  | 2 resume sends `.connecting` before the session exists, never again | bug | confirmed | `158a80c` |
  | 3 restored BLE transport keeps the 20 s connect timeout | bug (UNVERIFIED on device) | confirmed | `158a80c` |
  | 4 `autoReconnect: false` leaves the link stuck | bug | confirmed | `158a80c` |
  | 5 `stop()` during `unpair()` saves late | bug | confirmed | `158a80c` |
  | m1 version-line coupling PairingState/AppState | minor | confirmed | test added |
  | m2 SimulatedWorld duplicate ids scanned twice | minor | confirmed | `158a80c` |
  | m3 restore matched only the first id | minor | confirmed | `158a80c` |
  | m4 demo `leaveCrew` order | minor | confirmed | `158a80c` |
  | m5 crew key kept after `stop()` | minor | confirmed | `158a80c` |
  | m6 `removeDeliveryFile` ignores errors | minor | deferred (F40-D1) | no |
  | crew-gate question (F40-2B-3) | decision | host-side race real, no race inside MeshClient | `c52fc8a` (epoch) |
  - Fix re-check (Opus medium, on the failPairing diff): no deadlock; 3 follow-up gaps (failed session retrying behind the queue, same-node re-pair queued ahead, queued A→B→A kept the recreated file). Fixed by stopping the parts immediately and a crew-switch counter; the re-check was not repeated after that last change (gate green, `MeshClient` filter 36 tests pass).
  - Rejected findings: none.
- Subagents: I-1 259k, I-2 87k, I-3 107k, I-4 83k, I-5 249k, I-5b 36k (Sonnet medium), exit reviewer 276k (Opus xhigh), I-6 fixes 158k (Opus high), fix re-check 54k (Opus medium). The reviewer ran no tests; real finds, no noise. Cost line (all lora work since 2026-10-16, `agent_usage.py --total`): total weighted 177.4M; orchestrator 87% (opus 145.5M, sonnet 7.6M); subagents 14%; orchestrator average context 148.4k per call.
- UNVERIFIED: real Bluetooth restore and `BLENodeDiscovery.shared` on a device; the restored-transport timeout fix on a device; the demo ran only against the simulated node and was not re-run after the I-6 changes (builds clean); the demo was not run after I-8 (builds clean, no unit-test target); the "setCrew queued before a failed pairing's teardown" ordering and the A→B→A variant have no deterministic test (code-reviewed only); interplay with 2E (hub merges later).
- Deferred findings added to decisions.md: F40-2B-3 (updated), F40-2B-6 (new); F40-2B-5 stays.
- Next chat: hub merges 2B (rebase on main first; global git hooks), reruns the gate on the rebased branch, decides F40-2B-3, then Wave 3 Fable review and tag 0.4.0 on Natan's go; festy adopts in its own chat. If `SessionConnectErrorTests.testFailedConnectIsKeptUntilAConnectSucceeds` flakes, it is a 2A test (did not flake in the final gates).
