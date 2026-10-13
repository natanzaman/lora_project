# Brief: N45 + N47 exit review fixes (2026-10-13)

Agent: `meshkit-implementer`, Sonnet, effort medium (bug and minor findings, each listed with its test). Build folder `.build-impl-1/`. The batch is the staged diff on top of `ca9a4fd` (implementation brief `docs/briefs/phase3-n45-n47.md`). Do not change the git index.

## Files you may edit
- `Sources/MeshKit/NodeConfig/NodeConfigExecutor.swift`
- `App/Model/MeshRuntime+Events.swift`, `App/Views/Crew/SetupSection.swift`
- `Sources/MeshKit/AppSupport/` (one new or existing pure helper for fix 1, if you put the decision there) and its test in `Tests/MeshKitTests/AppSupport/`
- `Tests/MeshKitTests/NodeConfig/NodeConfigCheckRereadTests.swift`, `NodeConfigExecutorTests.swift`, `NodeConfigTestSupport.swift`
Nothing else; report anything that needs another file.

## Findings (as the reviewer wrote them, shortened) and fixes

**1. bug: every Check node now shows "This node is not set up for your crew" for the length of the re-read.** `refresh` puts the session into `.handshaking`; the `.state(.handshaking)` event calls `refreshStatus()` (`MeshRuntime+Events.swift` ~381-386), `Session.crewMatchHolds()` is false unless `.ready`, so `model.crewMatch = false`. `SetupSection` still shows `matchRow` while `busy` (`.checking`) (`SetupSection.swift:31-35`, `:177-184`), so the red row appears for about 3 s on every Check node and Fix GPS check. N42 fixed the same thing for the GPS line only.
Fix: in `refreshStatus`, while re-reading (`model.setup == .checking`) and the session is not `.ready`, keep the previous `model.crewMatch` (the N42 pattern). Put the decision in a pure, testable function if one fits (MeshKit `AppSupport`), else keep it in the runtime.
Test: with re-reading true, session `.handshaking` and previous match true, the shown match stays true; with re-reading false it becomes false; with re-reading true and the session `.ready`, the fresh value wins.

**2. bug (departs from spec 13.4): a fresh dump that comes back incomplete fails the check at once, with no re-read.** `NodeConfigExecutor.swift:1190` (`if alreadyFresh { throw ... }`), `:395`. Spec 13.4: "The client re-reads the dump once and, if it is still incomplete, fails without writing." A lossy fresh dump (one lost BLE frame) now fails with no second chance.
Fix: on the normal (fresh) path call `completeState(watcher:)` as before (one more re-read when incomplete). Remove `alreadyFresh` unless fix 3 needs a variant of it.
Test: a rig whose next dump drops one channel slot once and then gives a complete dump: `check` returns a report and exactly two `want_config` were sent; when both fresh dumps are incomplete, `check` throws `incompleteConfig`. Restore `testMissingChannelSlotBlocksDirectPacketsAndConfig`'s expectations to whatever is correct now and say what changed.

**3. minor: the restart-hold branch of `check` cannot be reached, and its fallback can still end the hold.** (Every timed hold comes with a mark, and `check` returns `transactionUnconfirmed` first; untimed holds exist only inside an apply.) If it were reached with an incomplete dump, `completeState` would call `refresh` and end the hold, contrary to the comment.
Fix (orchestrator choice): keep the branch as defensive code, but on that path never re-read: use the last dump and throw `incompleteConfig` if it is incomplete. Say in the comment that it is defensive (not reachable today, per the review). Keep `testARestartHoldIsNotEndedByTheCheck`, noting in it that it builds a state production does not reach; add the incomplete-dump case to it if cheap.

**4. minor: the node is not re-checked after the re-read.** The mark is checked on node X; if the link drops during the re-read and comes back to node Y, Y's dump is diffed (a marked Y could be reported as matching; spec 13.4 forbids it).
Fix: after `completeState`, `guard` the node equals the one checked for the mark, else throw `notReady` (as `runPlan` does after a restart).
Test: a scripted reconnect to another node number during the re-read; `check` throws `notReady`. If the rig cannot script that cheaply, say so and skip the test.

**Other minor (optional):** `testTheConnectGuardIgnoresTheChecksReReadButStillChecksARestart` relies on a real 100 ms `Task.sleep`; if a deterministic wait is cheap (`setGuardCheckHook`, or waiting for the guard's first check), use it.

Not in scope (deferred by the orchestrator): finding 5 (check holds the executor turn during the re-read).

## Done when
- `swift test --scratch-path .build-impl-1 -Xswiftc -warnings-as-errors` passes, zero warnings (trimmed output in the report).
- App builds: `xcodebuild -project MeshKitDemo.xcodeproj -scheme MeshKitDemo -destination 'generic/platform=iOS Simulator' -derivedDataPath .build-xcode CODE_SIGNING_ALLOWED=NO build 2>&1 | grep -E "error:|warning:|BUILD" | tail -20`.
- Report: per finding what changed and which test covers it (and whether the test fails without the fix), files changed, open questions.
