# Brief: N48 + N49 exit review fixes (2026-10-13)

Agent: `meshkit-implementer` (the same one that built `phase3-n48-n49.md`), Sonnet, effort medium. Build folder `.build-impl-1/`. Same file list as `phase3-n48-n49.md`; nothing else. Review: meshkit-code-reviewer (Opus 5.5, high), static only.

## Fix (all confirmed by the orchestrator)
1. **bug** `NodeConfigExecutor.swift` `settleHandshake` (~1284): `base` is read after `await session.state()`, so a handshake that finishes in that actor hop is already counted and the wait runs its full `checkRefreshMs` while the session is ready. Fix: take `watcher.snapshot()` before the state read, and after the inner wait times out nothing else is needed. Test if you can make it deterministic with an existing seam (complete the handshake between the snapshot and the state read; assert the check ends without advancing the clock); if not, say so.
2. **bug** `SetupSection.swift` (~44): the Apply dialog now lives on the `Section` and stays open after `model.setup` leaves `.differences` (link drop: "Apply 0 settings", a button that does nothing). Fix: hold `@State private var applyIds: [String]?`, set it where `confirmApply` is set today (Apply button, `presentFixGpsApply`), use `confirmationDialog(_:isPresented:titleVisibility:presenting:)` with those ids, and close it (`applyIds = nil`) in an `onChange(of: model.setup)` when the state is no longer `.differences` with the same ids. `applyNode(confirming:)` gets the presented ids.
3. **minor (test)** `testALinkThatWentDownDuringTheReReadAddsNoWait` does not reach the `!s.linkUp` exit. Make it: re-read parked, cancel the check so the wait starts while `.handshaking`, then `rig.stop()` without advancing the clock; assert `CancellationError`. Confirm it fails with `|| !s.linkUp` removed, then restore.
4. **minor** the `checkRefreshMs` comment says a queued SOS waits "at most this long"; state the real bound: the re-read's timeout plus the settle wait (about 2x, 3x with the spec 13.4 second re-read; the session's own 30 s handshake timeout drops the link sooner). Mention the settle wait in `check`'s doc comment.
5. **minor (test)** `testACheckGivesUpAfterCheckRefreshMsNotRefreshMs` builds a second executor on the same Session; build the rig with the custom timeouts instead.

Not fixed (orchestrator): the real 100 ms sleep in the guard test (same idiom as 11 other tests); `presentFixGpsApply`'s 0.6 s re-check (needs a check without a re-read, not reachable today). The 15 s + 15 s worst case stays (decision kept: a queued SOS should wait for a handshake that is still finishing rather than fail `notReady`).

## Done when
Same as `phase3-n48-n49.md` (full `swift test` with `-warnings-as-errors` in `.build-impl-1/`, App build). Report per fix what changed and the test result, and for fix 3 the fail-without result.
