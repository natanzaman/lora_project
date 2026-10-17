# Brief: fix the SessionConnectErrorTests flake (fable-40, before 0.4.0)

Hub: local_257350c5. Worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-fable40-session-connect-flake` (branch `lora-fable40-session-connect-flake`, from main `73ed567`). Work only in this worktree. Do not commit; the hub commits.

## Goal
`Tests/MeshKitTests/Session/SessionConnectErrorTests.swift` `testFailedConnectIsKeptUntilAConnectSucceeds` times out at the `.ready` wait (line ~95, `await sessionWaitFor { if case .ready = await session.state() ... }`) in about 3 of 5 full `tools/check.sh` runs (2026-10-17). It passes alone. Commit `43b4aef` already added `await sessionAssertTrue(await clock.waitForSleepers(1))` before `clock.advance(byMs: 600_000)`; that closed one race but not all of them. Find the remaining cause and fix it where it lives: in the test (or the test support) if it is a test-ordering bug, in `Sources/MeshKit/Session/` if it is a real lost wakeup or a real retry bug. Real bugs only: do not rewrite the test into something weaker, and do not raise timeouts as the fix unless you show the wait is starved and nothing else is wrong.

## Hypotheses to check first (not conclusions)
1. `waitForSleepers(1)` counts a sleeper that is not the reconnect backoff (e.g. a leftover connect/handshake timeout, or the `advance(byMs: 1)` step interacting with a sleeper that registers late), so the 600 s advance still lands before the backoff sleep parks.
2. After the retry starts, reaching `.ready` needs a second clock advance (a handshake/config step that sleeps on the `ManualClock`), which the test never does.
3. The `eventually`/`sessionWaitFor` budget (about 2 to 4 s of real time) is starved under whole-suite parallel load.

## Read
- `Tests/MeshKitTests/Session/SessionConnectErrorTests.swift` (whole file)
- `Tests/MeshKitTests/Support/ManualClock.swift` (whole file)
- the `Session` reconnect path in `Sources/MeshKit/Session/` (grep `waitingToReconnect`, `lastConnectError`, the backoff sleep); read only the sections you need
- `docs/testing-map.md` for the suites that cover Session

## Files you may edit
- `Tests/MeshKitTests/Session/SessionConnectErrorTests.swift`
- `Tests/MeshKitTests/Support/ManualClock.swift` (only if the race is in the helper; then check every other caller still passes)
- files in `Sources/MeshKit/Session/` only if the cause is a real Session bug; say so plainly in your report with the evidence, and add a regression test that fails without the fix

## Commands
- Iterate: `swift test --scratch-path .build-impl-1 --filter SessionConnectErrorTests` (run 25 times in a loop to measure), and the same under load: run `swift test --scratch-path .build-impl-1 --filter SessionConnect` while `swift test --scratch-path .build-impl-1 --parallel` (or the whole suite) runs, or use `tools/check.sh --quick SessionConnect` alongside a full `swift test`.
- Show the failure reproduced (count out of N) BEFORE the fix, and the pass rate AFTER the fix under the same load.
- Final: `tools/check.sh` in this worktree, twice in a row, both ALL CHECKS PASSED. Copy the summary lines.

## Done
- Root cause stated in 2 to 5 lines with evidence (a log line, a sleeper count, a timing).
- Fix in the right place; before/after reproduction numbers; two green full gates in a row.
- Report: files changed, the diff summary, the commands and their results (copied), open questions. No commit.
