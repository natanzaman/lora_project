# Brief: root-cause the two remaining flaky tests (2026-10-15)

Worktree: `.claude/worktrees/lora-4c-flake-root-cause`, branch `lora-4c-flake-root-cause`, cut from `lora-4c-flake-hardening` (821ab3f). Merge order stays bench -> flake -> ensureLoaded -> P1 -> 4c-3; this branch rides after the flake branch.

## Why
A full-suite soak (18 runs of the 1805-test suite, load ~13) found two failures that pass on rerun:
1. `Tests/MeshKitTests/Integration/IntegrationScenarioTests.swift:486` `testThirtyTextsPaceThroughASmallNodeQueueInOrder`: `XCTAssertEqual failed: ("4") is not equal to ("3") - the queue should have been filled up to the reserve`. Seen once in 9 runs on the old timer code. Capacity 4, the reserve keeps 1 slot free for receipts, so 4 texts in the node queue would mean the Session's slot accounting let a text take the reserved slot. Possibly a real product bug, possibly a test-model artifact (for example the model counting a non-text packet, or counting before a drain is recorded).
2. `Tests/MeshKitTests/Simulation/SimulatedCrewAttachTests.swift:113` `testASecondSessionOnTheSameMockTransportDoesNotHandshake`: `XCTAssertFalse(ready, ...)`. Seen 3 times in 18 runs (both arms). The test pins a race: a stopped session's pump still reads the shared event stream, so the second session usually loses `.connected`. Under load it sometimes wins. The test asserts a nondeterministic outcome.

Rerunning is not a fix. Each must end with a deterministic test (fails the same way every run before any fix, passes every run after) and a root-cause fix in whichever layer is wrong.

Logs: `.claude/worktrees/lora-4c-sleep-until-proof/docs/proof-logs-sleep-until/fullsoak/` (summary.txt, per-suite logs).

## Also in scope: review the tests made today
- `lora-4c-flake-hardening` test changes: `git diff efedf11 821ab3f -- Tests`.
- The uncommitted proof work in `.claude/worktrees/lora-4c-sleep-until-proof` (read only there): `Tests/MeshKitTests/Support/SleepUntilProofTests.swift`, the ManualClock hooks (`git -C <that worktree> diff -- Tests/MeshKitTests/Support/ManualClock.swift`). Its handoff: `docs/handoff-2026-10-15-sleep-until-proof.md` there. Ignore its two soak-only edits (removed waits in SessionRestartHoldTests and DeliveryPersistenceTests); they are not proposals.
For each: does it test what it claims, deterministically, without pinning a race or a timing outcome? Findings by severity with file:line.

## Rules
- Production code changes only for a proven bug, with its failing test written first.
- Never commit `tools/ref_python/.venv` (an untracked symlink for check.sh). Commits only by the orchestrating session, with explicit `git add <paths>`.
- No hardware. No soaks longer than 20 repetitions of a single test; the full gate `tools/check.sh` at most once per stage.
- Test command: `swift test --filter <Class>/<method>` from the worktree root; full gate `tools/check.sh`.
