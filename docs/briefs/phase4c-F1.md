# Phase 4c fixes F1: review 1 findings (Session, Delivery), N69, N70, checklist gaps

Implementer: `meshkit-implementer` method, **Opus, effort high** (Session probe and N69 are state-machine changes; decision P4-17). Regression test first for each behaviour change, seen failing, then the fix.

**Repo:** the worktree `/Users/natanzamanzadeh/lora_project/.claude/worktrees/lora-phase4c-chat2-review`. Work only there. Your agent file names the main checkout; read it as this worktree. Build folder: `--scratch-path .build-impl-1` only (another implementer uses `.build-impl-2` on `Sources/meshctl/` and `tools/`; never touch those).

## Read first (once each)
- `.claude/agents/meshkit-implementer.md` (method, report format), `CLAUDE.md` Conventions and Working rules.
- `spec/PROTOCOL.md` section 11 (Delivery policy), whole.
- `decisions.md` "Phase 4c decisions" P4-7 to P4-17, N69, N70.
- `docs/briefs/phase4c-B.md`, `phase4c-C.md` (what the code was written from).
- `docs/briefs/phase4c-S-checklist.md` (properties P1 to P30).
- The files you edit, whole before editing (`Session.swift` and `DeliveryEngine.swift` are actors with state machines).

## Files you may edit (nothing else)
`Sources/MeshKit/Session/Session.swift`, `SessionTypes.swift`; `Sources/MeshKit/Delivery/DeliveryEngine.swift`, `DeliveryTypes.swift`, `PacketSender.swift`; `Sources/MeshKit/Transport/BLE/BLECentral.swift` (doc comment only); tests under `Tests/MeshKitTests/Session/` and `Tests/MeshKitTests/Delivery/` (new files allowed, e.g. `Tests/MeshKitTests/Delivery/DeliveryReceiptChecklistTests.swift`). If a fix needs another file (e.g. `Diagnostics/`, `Simulation/`), stop and report.

## Fixes (reviewer's words, condensed; the fix is decided unless marked)
1. **Bug (R1-1): when a refusal restores nothing, the hold-off does not end with "flush everything at once".** `DeliveryEngine.swift` ~1154-1157 with `restore` ~1410: `restore` sets `flushAllAfterHoldOff = true` even with 0 entries restored; the next pass sees `pending` empty and clears the flag while the hold-off still runs, so a text arriving at refusal + 9 s goes at its own debounce (+12 s) instead of at the hold-off's end (+10 s). Spec 11 Receipts: "When the hold-off ends (after the latest refusal, if there were several), every pending entry is flushed at once". Fix: clear the flag only once the hold-off has ended (or when a flush-all pass completes). Test: write an envelope, re-receipt its pair in a later envelope, refuse the first (0 restored, as in `testAPairCarriedByALaterEnvelopeIsNotRestoredByALateRefusal`), receive a new text at refusal + 9 000 ms; no envelope at +9 999 ms, one at +10 000 ms (J = 1).
2. **N69 (bug, decided: fix):** `Session` forgets a packet once a `Routing` failure arrives, so a later refusing `QueueStatus` never reaches the engine. Reviewer's sizing: in `Session.handleRouting`, when a Routing failure arrives for a pending entry with `handedToNode == false`, emit `.failed` but keep the entry until its `QueueStatus` (or `prunePending`); keep the current removal for `tooLarge` and for entries already handed to the node. The engine treats `.failed` as a no-op for texts and receipts, so a later `.rejectedByNode` restores a receipts envelope (spec 11 Receipts) and refunds a text's attempt (spec 11 Node refusals). Check that the slot accounting is unchanged (no double refund, `IntegrationSessionRaceTests`). Tests at the Session level: Routing failure then refusing QueueStatus for the same id delivers `.rejectedByNode` to the sender's stream; Routing failure then `res` 0 adds nothing; an end-to-end Delivery test through a real `Session` + `MockTransport` if the harness allows (else say why).
3. **Bug against P4-12 (R1 minor 4): the probe backoff 15/30/60 s cannot reach 60 s.** `Session.swift` ~837-840 with ~1406-1411: the backoff restarts whenever the slot line empties, and with the default 30 s `queueWaitTimeoutMs` every stuck spell empties it about every 35 s, so probes run about 15 s after each new waiter. P4-12 (user) says "backing off 15/30/60 s". Fix: restart the backoff only when a waiter becomes eligible and is written, or when a `QueueStatus` shows free above every waiter's reserve (the stall ended), not when the line merely empties by timeout. `testTextAtFreeStuckOnItsReserveTimesOutAsToday` pins today's behaviour: change it to the new rule and say so. Test: a stall longer than 2 minutes with waiters timing out and being re-queued sees probes at 15, +30, +60, +60 s.
4. **Minor (R1-5):** `PacketSender.swift` ~57 `OutgoingPacket.positionRequest` keeps slot reserve 0, so pings compete with receipts for the last 4 slots; brief C lists "requests" among the reserve-4 senders and `docs/festy-integration.md` says the same. Fix: `positionRequest` carries `OutgoingPacket.defaultTrackedSlotReserve`. Test: its `slotReserve` equals the default.
5. **Minor (R1-7):** `Session.swift` ~890-900 `note(.queueProbe)` is emitted before the write, so a failed probe write logs both `queue_probe` and `heartbeat_failed`. Fix: note it only after the write succeeded. Test: a failing write emits no `queueProbe`.
6. **Minor (R1-6), doc only:** `BLECentral.swift` ~192-194, the comment says a switched-off radio "is reported as .poweredOff" after the timeout; now true only when `waitsWhilePoweredOff` is false. Fix the comment. (The `.poweredOff` → `.resetting` 0-5 s poll is accepted; no change.)
7. **N70 (decided: strip reads from repeats):** the development-only `receiptRepeatAfterMs` repeat re-sends read entries, which breaks spec 11 "at most one read entry per pair". Fix: a repeat carries the original's receipt entries only; a repeat whose original held only reads is not sent. Update `DeliveryReceiptKnobTests` accordingly. Test: an envelope with 2 receipts and 1 read repeats as 2 receipts, 0 reads; a reads-only envelope is not repeated.
8. **Stale test names:** `DeliveryReadReceiptTests.testAReReceiptOfAReadTextGoesOutInBothListsAndTheSixtySecondLimitStillApplies` and `DeliveryEventTests.testADuplicateEventIsReReceiptedAtMostOncePerMinute` name the old 60 s limit; rename to the 20 s rule if their bodies use it (check; if a body still uses 60 s, report it).

## Checklist gaps (`docs/briefs/phase4c-S-checklist.md`)
The orchestrator's draft map (from test names) says these may be uncovered or only partly covered. For each, check the existing tests; add a test where it is missing (cheap ones only, all in the Delivery harness); report per property "covered by <test>" or "added <test>" or "not practical: why":
- P5 a duplicate matching a pending entry restarts the 3 s flush timer and starts no 20 s clock.
- P6 a duplicate absorbed by the 20 s limit restarts no timer.
- P8 restore never adds a read entry for an event.
- P11 `res` 7 for a receipts envelope: done with, never written again.
- P12 a `QueueStatus` whose packet id matches no tracked receipts envelope changes nothing.
- P13 a read added to a pending receipt carries the receipt's queue time (dropped at 30 min of the receipt).
- P16 a re-sealed envelope has a fresh non-zero packet id and the current node number as `fromNode` (fresh nonce is already asserted).
- P21 a receipts batch refused by the client as `notConfiguredForCrew`, or finding no free slot, keeps its entries and writes nothing.
- P23 after the first answer, a later `Routing` reply for the same id restores nothing again.

## Done when
- Each fix and gap test above is in, tests written first for behaviour changes.
- `swift build --scratch-path .build-impl-1 --build-tests` with 0 warnings; `swift test --scratch-path .build-impl-1 --filter 'Session|Delivery|Integration|Simulat'` passes, run twice.
- Report: per item, the test name(s) and the change; the checklist table (P-id → test); files touched; open questions. Never touch Bluetooth, serial or `meshctl` against a port; never print a key, invite or PIN. Do not stage or commit.
