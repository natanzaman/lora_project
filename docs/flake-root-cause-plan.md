# Flake root cause and plan (2026-10-15)

Brief: `docs/briefs/flake-root-cause.md`. Worktree `lora-4c-flake-root-cause` at 821ab3f, nothing committed.
Repro tests: `Tests/MeshKitTests/Support/FlakeReproTests.swift` (new). Test-only hook: `IntegrationEndpoint.queueStatusHoldCount` in
`Tests/MeshKitTests/Integration/IntegrationMesh.swift` (+28 lines). No production edits. Loops: 12 or 20 runs per test, load 2.2 to 2.5.

## 1. IntegrationScenarioTests:486 peak 4 (`testThirtyTextsPaceThroughASmallNodeQueueInOrder`)

**Verdict: product behaviour by design, not a slot-accounting bug; the test assumes a stronger property than the Session promises.
Confidence high (deterministic repro on both layers).**

Mechanism (Sources/MeshKit/Session/Session.swift):
- `freeSlots` is nil after every handshake (`handleConfigComplete` :763, `resetLinkState` :648) and the MockNode handshake carries no QueueStatus.
- `isEligible` :1428 returns true while `freeSlots == nil` ("an unknown count lets every sender go", tested by
  `SessionSendTests.testUnknownFreeSlotsSendFreely`). `reserveSlot` :1412 is a no-op on nil. So every `send` passes `acquireQueueSlot`
  until the first QueueStatus of the link is *handled* by the pump; the engine writes one text per attempt (`DeliveryEngine.attempt`
  awaits `sendUntilExpiry`), so "4 in the queue" needs exactly: four writes before the pump handled the first status.
- Once one status is handled the accounting is right even with late statuses: `handle(queueStatus:)` :1212 subtracts the writes sent
  after the answered one (`unanswered`), and the pump handles the stream in order (`IntegrationSessionRaceTests` covers that). So the
  only unmetered window is the start of a link, which is why the soak saw it once and reruns pass.
- Model artifact ruled out: the queue probe is a `Heartbeat`, not a packet, so `onPhonePacket` never counts it; A writes nothing but texts.
  The failure signature (overflows 0, order kept, attempts 1, peak exactly 4) matches the repro below.

Proof (repro counts): the status replies are withheld until after the fourth write, which is the loaded pump's interleaving.
```
FlakeReproTests/testWritesBeforeTheFirstQueueStatusIgnoreTheReceiptReserve   12 runs: 12 fail, 0 pass
  :31 XCTAssertLessThanOrEqual failed: ("4") is greater than ("3") - texts took the receipt reserve while the free count was unknown (4 written)
FlakeReproTests/testPeakFourWhenTheFirstFourStatusesReachTheSessionAfterTheFourthWrite   12 runs: 12 fail, 0 pass
  :93 XCTAssertEqual failed: ("4") is not equal to ("3") - the queue should have been filled up to the reserve (peak 4)
IntegrationScenarioTests/testThirtyTextsPaceThroughASmallNodeQueueInOrder (unchanged, low load)   10 runs: 10 pass
```
The second repro runs on `IntegrationSerialExecutor`, so the rest of the run (drains, wakes) is a fixed interleaving; the first needs no executor.

Fix, two options; recommendation T, decision for Natan (P changes a documented behaviour):
- **T (test, recommended):** give the mesh a known free count before the engine's first text. `IntegrationEndpoint` gets
  `primeQueueModel(_:)` (test support): sets the model, emits `Fixtures.queueStatus(free: capacity, maxlen: capacity, meshPacketId: 0)`
  on the endpoint's transport and waits until the session emitted the matching `.queueStatus` event (collector on `session.sessionEvents()`,
  not a settle). `testThirtyTexts...` calls it instead of `a.queueModel = model`. With the count known from the first write the reserve
  gating is deterministic for all 30 texts (metered regime, see the mechanism above). Regression witness: the hold-4 repro goes from
  peak 4 (fail) to peak 3 (pass) when it primes too; the Session-level repro stays red and becomes documentation of the designed window
  (flip it to assert 4 and move it next to `testUnknownFreeSlotsSendFreely`), or delete it. Record the window as a deferred finding in
  `decisions.md`: on real BLE the engine can out-run the first QueueStatus after every (re)connect, so a backlog's first writes are
  unmetered (16-slot nodes: harmless; a near-full node queue: refusals, then retries; no data loss).
- **P (production, Opus medium, only on Natan's go):** while `freeSlots == nil` and `unanswered` is non-empty, `isEligible` returns false
  (the first write of a link doubles as the probe; `armUnansweredExpiry` already bounds the wait by `unansweredWriteExpiryMs` = 5 s and
  `expireUnanswered` releases the slot). Cost: firmware that never answers with QueueStatus degrades to one write per 5 s
  (`testUnknownFreeSlotsSendFreely` and 9 other `sendsQueueStatus = false` tests must change). Regression test: the Session-level repro as
  written (fails 4 > 3 now; passes with 1 written, then one per status). Not recommended for a flake fix.

## 2. SimulatedCrewAttachTests:113 (`testASecondSessionOnTheSameMockTransportDoesNotHandshake`)

**Verdict: test bug; the assertion pins a scheduler race. No product bug (two Sessions on one transport is outside the contract:
Session.swift :34 "The only reader of transport.events"). Confidence high.**

Mechanism: `MockTransport.events` is one `AsyncStream` (:23) and `SimulatedNode.makeTransport()` returns the same transport (:129).
`Session.stop()` :268 never cancels the pump (:536, "started once, never cancelled", needed because the stream cannot be re-iterated),
so after `stop()` the first session's reader is parked on `next()` again. AsyncStream hands each event to the earliest pending reader
(FIFO array of continuations; stdlib behaviour, not re-verified from source). For the second session: `.connecting` goes to the old
reader; `.connected` to whichever re-registered first; the handshake burst is yielded while the new reader is still inside
`receive(.connected)` -> `beginHandshake`, so the old reader (back on `next()` after one hop) usually takes `my_info` and the second
session drops its link ("handshake finished without my_info", Session.swift :730) -> `waitingToReconnect` on a ManualClock = never ready.
Under load the old reader's hop is late and the new one wins enough events: 3 of 18 soak runs. Both outcomes are legal schedules.

Proof:
```
FlakeReproTests/testASecondSessionHandshakesWhileTheFirstReaderIsAwayFromTheStream   20 runs: 20 pass (second session ready)
  (the first reader is parked inside an event it handles: a `rebooted` makes it re-handshake and a SendGate holds that write)
FlakeReproTests/testAStoppedSessionKeepsItsReaderAndTheNodeHandsOutOneTransport   12 runs: 12 pass
SimulatedCrewAttachTests/testASecondSessionOnTheSameMockTransportDoesNotHandshake (unchanged, low load)   10 runs: 10 pass (second never ready)
```
Unproven: the "never ready" arm cannot be forced deterministically from test code (it needs the old reader to win one hop; no hook short of
a production one in the pump). A variant that released the first Session and relied on its reader exiting on a marker event was 31/32:
the reader's exit is itself a hop race. Dropped.

Fix (Sonnet, test rewrite, `Tests/MeshKitTests/Simulation/SimulatedCrewAttachTests.swift`): delete the race assertion and the test; replace
with the two FlakeRepro tests moved into that file (same names, doc comment keeps the stuck-card story and states the rule: a rebuilt
session needs its own transport because the stream has one reader at a time and a session's reader lives as long as the session).
Nothing goes from fail to pass here; the done criterion is 20/20 on the replacements and the old test gone. Deferred finding for
`decisions.md`: `MeshTransport.events` as a single-reader stream is the reason; a per-subscriber stream would make rebuilds safe (contract
change, not for 4c).

## 3. Review of today's tests (all confirmed by reading; none is a real flake)
- minor `Tests/MeshKitTests/Location/LocationSourceSelectorTests.swift:22` `AsyncStream(unfolding: { [self] ...})` stored in `self.stream`:
  retain cycle (feed <-> stream). Test-only leak; `[unowned self]` or do not store the stream. Counting logic (`pulls > yielded`) is right
  because the selector pulls only after handling the previous value.
- minor same file :190, :337: `sleeperCount == 0` after `waitHandled` + `settle` is a negative assertion; under load it can miss a late-armed
  handover (false pass), never a false fail. Acceptable; note it in the comment.
- minor proof worktree `ManualClock.beforeNextSleep` fires for whichever task sleeps next; `SleepUntilProofTests` (a) is safe only because it
  first checks `registrations` is stable. Scope it by `rank` like `jumpAtFirstTouch` before it lands in 4c-3. `sleep(untilMs:)` with a
  past deadline registers nothing, so `waitForSleeper(after:)` cannot see a zero-wait sleep; document it.
- note for 4c-3: `MeshClock.sleep(untilMs:)` as a new protocol requirement breaks outside conformers; add an extension default
  (`sleep(forMs: deadline - nowMs())`) and check festy_app for `MeshClock` conformers.
- ok `CLIProcess.swift` reader threads + DispatchGroup: tests what it claims (all bytes in before `drain` returns); the 10 s XCTFail is the
  right failure for a pipe held open by a grandchild. `DeliveryExpiryTests` wake/re-park loop: `hasSleeper(after:)` accepts any new sleeper,
  exact only because the harness has one. `DeliveryReadReceipt/Checklist/Events` `parked(at:)` deadlines: exact, deterministic.
  `SessionRestartHoldTests` backoff wait: deterministic (clock does not move between the drop and the wait). `IntegrationSoakTests` blackout
  under the serial executor: right rationale. Both proof tests: deterministic by construction (hook runs in the sleeping task), 50/50 each arm.

## 4. Order, done criteria, models
1. Sonnet, medium: T above (`IntegrationMesh.swift` priming helper, `IntegrationScenarioTests.swift:470`, move the two issue-1 repros into
   `IntegrationSessionRaceTests.swift`, the Session-level one flipped to document the window; delete `FlakeReproTests.swift` once moved).
2. Sonnet, medium: SimulatedCrewAttachTests rewrite as in section 2. Same change as step 1 (one implementer; no shared files with step 3).
3. Opus, high (only if Natan picks P): Session `isEligible`/`acquireQueueSlot`, the Session-level repro as its regression test, the
   `sendsQueueStatus = false` tests adjusted.
4. Orchestrator: `decisions.md` deferred findings (unmetered first writes; single-reader transport stream); the two review minors (step 1
   implementer, same change).
5. Done: every moved/new test 20/20 in a `swift test --filter` loop; `IntegrationScenarioTests/testThirtyTexts...` 20/20; one `tools/check.sh`
   run green; `git status` shows only the named files (never `tools/ref_python/.venv`). Opus high review of the diff with this plan as brief.
Reviewer must check: the priming waits for the *handled* status (session event), not a settle; `queueStatusHoldCount` defaults to 0 and stays
test-only; the crew-attach replacements assert no negative outcome through `eventually`; nothing in Sources/ changed unless step 3 ran.
Open question: the hold-4 repro's determinism after T rests on `IntegrationSerialExecutor` (falls back to timed polling if the runtime hooks
are missing); keep it under `IntegrationSerialExecutor.run`.
