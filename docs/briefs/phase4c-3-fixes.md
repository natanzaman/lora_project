# Brief: Phase 4c-3 exit-review fixes (2026-10-16)

Worktree: `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-4c3-receipt-default-timers` (branch `lora-4c3-receipt-default-timers`, HEAD b1d068b). Work and run everything there. Build folder: `.build-impl-1` (pass `--build-path .build-impl-1` to `swift build` / `swift test`). Never commit; never touch `spec/`, `decisions.md`, `plan.md`, `Package.swift`, `proto/`, `Sources/MeshProto/`, `docs/`.

Read first: this brief; `docs/briefs/phase4c-3.md` (what the batch did, item C is N71); `spec/PROTOCOL.md` section 11, the **Receipts.** paragraph only; `decisions.md` N71 and T2. Reviewer: `meshkit-code-reviewer`, Opus high. Findings below are as the reviewer wrote them, triaged by the orchestrator. Each fix gets a regression test that fails on b1d068b and passes after the fix; check that by temporarily reverting the fix and report the failing line. Where a test is impractical, say why in your report instead of forcing one.

## Fixes

**F1 (contract-breaking, narrow race; N71 through another door).** `Sources/MeshKit/Delivery/DeliveryEngine.swift` `flushChunk` (about line 1252) with `restore` (about line 1450). `flushPass` checks the hold-off, then calls `flushChunk`, which first awaits `sendIsGated()`, a hop to the Session actor during which the engine is free. If the events task handles a `rejectedByNode` for an earlier envelope during that wait, `restore` sets `receiptHoldOffUntilMs` and cancels `inFlightReceiptSend`, which is still nil (it is set only in `sendReceiptsCancellably`). When the query returns, `flushChunk` re-checks `senderState` but not the hold-off, seals the chunk and writes it, against spec 11 "from a refusal until `10 s x J` after it ... the client writes no `Receipts` envelope". Trigger: chunk 1 written, loop continues to chunk 2, chunk 1's QueueStatus `res` 32 is handled while chunk 2's gate query is pending.
- Fix: right after the gate query, next to the `senderState` re-check, add `guard clock.nowMs() >= receiptHoldOffUntilMs else { return false }`. Confirm there is no `await` from that guard to `inFlightReceiptSend = send` (seal, `nextChunk`, Task creation are synchronous). The flush loop's guard after `flushChunk` returns false already keeps `flushAllAfterHoldOff`; check that this new early return leaves no 5 s `receiptBlockedUntilMs` block and nothing sealed.
- Test (in `Tests/MeshKitTests/Delivery/DeliveryReceiptRefusalTests.swift`): a `DeliveryFakeSender` whose gate query (`sendRefusal(for:)` or whatever `sendIsGated` calls) suspends on its second call until the test releases it. Chunk 1 written; hold chunk 2's gate query; refuse chunk 1 (`res` 32); release the query. Assert only one envelope is written until the hold-off ends, chunk 2's entries are still pending, and both chunks' entries go out together after the hold-off.

**M1 (minor bug).** `DeliveryEngine.swift` `sendReceiptsCancellably` (about line 1336): `defer { inFlightReceiptSend = nil }` clears the handle unconditionally. If `start()` runs during `stop()`'s `await t.value`, two `flushChunk` calls can overlap, and the old call's `defer` clears the new send's handle, so a refusal would not cancel it. Fix: clear only if it is still this send (`if inFlightReceiptSend == send { inFlightReceiptSend = nil }`; `Task` is `Equatable`). Test if you can drive two overlapping sends deterministically with the existing fakes; otherwise report why not.

**M2 (minor).** `Sources/meshctl/CLIArguments.swift` around lines 492 to 526: `--receipt-want-ack` alone still prints the "development/bench knobs ... not the shipped behaviour" warning, though it now sets the shipped default (P4-18). Fix: do not print the warning when `--receipt-want-ack` is the only `--receipt-*` flag given (any other receipt knob, including `--receipt-no-want-ack`, still warns). Tests in the existing CLI parse test file that covers these flags: `--receipt-want-ack` alone gives no warning; `--receipt-no-want-ack` and another knob each still warn.

**M3 (minor, test support).** `Tests/MeshKitTests/Support/ManualClock.swift` `sleep(forMs:)` (about line 169) runs `runSleepHook()` before the `ms <= 0` early return, so a zero or negative relative sleep uses up a `beforeNextSleep` hook or a `jumpBeforeEachSleep` / `jumpAtFirstTouch` jump without registering. Fix: return before running the hook when `ms <= 0`. Check `sleep(untilMs:)` (about line 177) for the same pattern with `deadline <= now`, and decide by what the existing proof tests rely on (they must still pass and still fail on the old sources); report what you did. Test: a zero sleep leaves a `beforeNextSleep` hook in place for the next real sleep.

**M4 (minor, partial).** `Sources/MeshKit/Support/MeshClock.swift` protocol-extension default `sleep(untilMs:)`: `deadline - nowMs()` traps for a deadline near `Int64.min`. Fix: read `now` once, return when `deadline <= now`, then `sleep(forMs: deadline - now)` (no subtraction before the guard). Test: a conformer that implements only `nowMs`/`sleep(forMs:)` (the legacy clock in `SleepUntilProofTests` or a new one) returns at once for `Int64.min`. Out of scope (rejected, pre-existing and unreachable): the `SystemClock.sleep(forMs:)` nanosecond multiplication overflow.

**M5 (coverage).** The N71 regression test (`testAChunkWaitingForASlotWhenTheFirstIsRefusedIsNotWrittenInsideTheHoldOff`) cannot tell whether a cancelled send set the 5 s `receiptBlockedUntilMs` block: with the default `jitterFraction` 0.25 the hold-off is at least 7.5 s and hides it. Strengthen it (or add a sibling test) with a config where the block would show, for example `rejectedRetryDelayMs` small enough (and jitter set) that the hold-off ends before `sendErrorRetryDelayMs` would; assert everything goes out at the hold-off end, not 5 s after the cancel. Show it fails if the cancel path sets the 5 s block.

## Not to change
- `CLISendTextCommand.swift` burst spacing (implementer note 4): left as is (recorded under T2).
- `restore` tie order (note 5): not a bug.
- N72, N74.

## Files you may edit
- `Sources/MeshKit/Delivery/DeliveryEngine.swift`, `Sources/MeshKit/Support/MeshClock.swift`, `Sources/meshctl/CLIArguments.swift`.
- `Tests/MeshKitTests/Delivery/DeliveryReceiptRefusalTests.swift`, `Tests/MeshKitTests/Delivery/DeliveryTestSupport.swift`, `Tests/MeshKitTests/Support/ManualClock.swift`, `Tests/MeshKitTests/Support/SleepUntilProofTests.swift`, and the existing CLI test file that tests the receipt flags (name it).
- Nothing else. If something else needs to change, stop and report it.

## Done when
- `swift build --build-path .build-impl-1` has zero warnings and `swift test --build-path .build-impl-1` passes (full suite once; quote the "Executed N tests" line). Do not run `tools/check.sh`; the orchestrator runs the gate.
- Report per finding: files changed, test names, the fail-on-old-code line, anything left untested and why, and open questions.
