# Handoff: Phase 4c chat 1 (receipt path, burst limits, meshctl harness)

- **Tree:** worktree `.claude/worktrees/relaxed-swirles-d871e4`, branch `claude/relaxed-swirles-d871e4`, cut from `77f10f0`. Committed as `2201a8b` (68 paths, explicit `git add`), merged into chat 2's branch as `525d402`, and on `main` since `efedf11` (fast-forward, 2026-10-15). At the time of writing nothing was committed yet; corrected by the lora hub on 2026-10-15. Unstaged: only `tools/ref_python/.venv`, a symlink to the main checkout's venv so the gate runs in the worktree. **Never commit it.**
- **Gate** (`tools/check.sh` on the staged tree, 2026-10-15 01:10, after D's last change):
  ```
  PASS  swift build, 0 warnings
  PASS  swift test x3   (run 1: 1775 tests, 1 skipped, 0 failures; runs 2-3: 1774, 1 skipped, 0 failures)
  PASS  iOS Simulator build, 0 warnings in Sources/
  PASS  xcodegen output reproducible
  PASS  demo app iOS Simulator build, 0 warnings in Sources/ and App/
  PASS  Python vectors: PASS: 1224 cases checked in 5 file(s)
  PASS  Python unit tests: Ran 294 tests
  PASS  field report tests: Ran 30 tests
  PASS  secret scan   (rerun after staging the two checklist copies: 789 tracked files, 0 findings)
  SKIP  festy_app untouched (dropped 2026-10-14)
  ALL CHECKS PASSED
  ```
- **Simulator check** (`-SimulatedNode -SimReset -SimQuickJoin 1`, iPhone 16 simulator, gate build): B11 VERIFIED, the held friend text shows "1:07 AM · arrived 1:13 AM". B4 VERIFIED: with the Debug "Auto receipts" off, a text sent at 01:13:58 showed a red mark on the bubble plus "Failed: no receipt" under it at about 01:23 (5 attempts). A late receipt reviving it (B6) is covered by tests only. Tip: Debug toggles need a press of about 0.2 s; a quick tap does not register.

## Spec 11 (S1, S2; Draft 9 unchanged, no wire or vector change, so no Python reference run)
- **Re-receipts:** the limit is 20 s, not 60 s. The text explains why 20 s, gives the 20 000 ms boundary, and adds that a pending reads-only entry gets the receipt added.
- **Receipts:** a refused envelope (first `QueueStatus` for its packet id with `res` not 0 or 7) restores its entries with their age. Restored entries are not duplicated, do not count as an arrival and do not start the re-receipt clock. A `10 s x J` hold-off applies, then a flush of everything, freshly sealed. Entries are tracked for 15 s after the write, within one connection only. The 30 min drop is now inclusive.
- **Events** and **Read receipts:** the "20 s" wording; restored reads still obey "reads off".
- **Spec adversary** (Opus, high): all 12 wording findings were folded into the text above, with no behaviour change from the user's decisions. Its 30-property checklist and case table are now in `docs/briefs/phase4c-S-checklist.md` and `phase4c-S-cases.md`. **Not done in chat 1:** a map of which properties became tests. Chat 2 lists the ones that did not.

## D1 firmware notes (`docs/briefs/phase4c-firmware-notes.md`, firmware v2.7.26)
- **Q1:** the firmware pushes a `QueueStatus` (res 0, id 0) when `free` changes after a write was answered at 0 free. It is lost if no phone is reading.
- **Q2:** `res` 32 means the packet was dropped and never queued.
- **Q3:** a `want_ack` broadcast is implicitly acked by any rebroadcast, with up to 3 retransmits and `MAX_RETRANSMIT` after about 25–55 s.
- **Q4:** a full queue evicts by priority. DEFAULT (64) never evicts and loses to strangers' traffic of the same priority.
- **Q5:** a heartbeat gets one live `QueueStatus` at no airtime. Any nonce except 1 works (nonce 1 broadcasts NodeInfo). A local admin get is the fallback.
- **Q6:** the to-phone queue holds 32 packets. Texts replace the oldest; other packets are dropped when it is full; one in-flight packet is lost on close. This is relevant to B10.
- **Q7:** relays spread over 0.5–8 s per hop. The suggested receipt jitter is 1–8 s (inferred).

## Batches (files are in `git diff --cached --stat`)
- **A1** (Sonnet session): H1–H5. Changes:
  - meshctl: `--no-resume`, utilization in `nodes --json`, receipt ids in `watch --json`, line-by-line `send-text --json`, `--log-packets`.
  - New tests: `CLIBenchHarnessTests`.
- **A2** (same session): the `--receipt-jitter-ms`, `--receipt-want-ack`, `--receipt-repeat-after-ms` and `--receipt-priority` flags, which need `--crew-file` and print a warning on stderr. Also `CLIPacketLog.finish()`, and the flaky CLI test fixed without a sleep.
- **B** (Opus high subagent): the slot reserve (`OutgoingPacket.slotReserve`) and the stale-zero probe (a heartbeat 15 s after the queue sits at 0 free, backing off 15/30/60 s). 21 tests in `SessionQueueProbeTests`.
  - The orchestrator's follow-up added the reserve cap at a quarter of the reported queue length, with a length of 0 treated as unknown.
- **C** (Opus high subagent): changes:
  - S1 and S2 in `DeliveryEngine` (the refusal log, a connection epoch, the hold-off and flush-all).
  - The knobs `receiptJitterMs`, `receiptWantAck`, `receiptRepeatAfterMs` and `receiptPriority`.
  - C5: the `receiptsEnvelope` diagnostic carries the packet id and msg ids, and there is a `receiptsRequeued` kind.
  - The `DeliveryUpdate` shape change, for festy.
  - B6 tests and festy #32.
  - New tests: `DeliveryReReceiptLimitTests`, `DeliveryReceiptRefusalTests`, `DeliveryReceiptKnobTests`, `DeliveryLateReceiptTests`.
  - It also ran mutation checks.
- **D** (Sonnet session): changes:
  - B13 (raised level: 4 attempts, factor 2).
  - B8 (with Bluetooth powered off, `connect` waits with no timeout and can be cancelled).
  - B11 (`arrivedLabelMs`).
  - B4 bubble.
  - Debug launch arguments for the knobs (`ReceiptKnobs.parse`).
  - The "held text (6 min old)" Debug button.
  - New tests: `AirtimeRaisedLevelTests`, `BLETransportPowerWaitTests`, `ReceiptKnobsTests`.
- **E** (Sonnet subagent, finished after the usage-limit reset): changes:
  - `field_report.py`: a Receipts section, and `--meshctl-packets` to join the phone's receipt packet ids with the other node's packet log.
  - 7 new tests.
- **Orchestrator:**
  - `decisions.md`: P4-7 to P4-17, N56 to N70, N55 closed.
  - `docs/festy-integration.md`: the 0.3.0 API change, the slot reserve, and hand-over items 2 and 4.
  - The `testing-map.md` rows.
  - B6/B10/N55 log checks, by structure only.

## Judgment calls (reverse each in `decisions.md`)
- **Reserve cap** at a quarter of the queue length (P4-11): without it, a node with 4 slots never takes a text.
- **Probe nonce:** never 0 or 1. The firmware notes suggest 0, but any nonce except 1 behaves the same.
- **`receiptPriority` knob:** added because the firmware notes show DEFAULT loses on a full queue. The default is unchanged; the bench decides.
- **Batches as sessions or subagents:** batches ran as subagents where the app does not allow starting a session from an automated turn (B, C, E).

## Open, for chat 2's review
- **N69:** `Session` forgets a packet after a `Routing` failure, so a later refusal never reaches the engine (rare).
- **N70:** the repeat knob re-sends reads. Spec 11 lists no exception for that.
- **E's "applied" count** includes envelopes that meshctl's engine dropped as replays, so it slightly over-counts.

## Subagents and sessions (output tokens from transcripts; input tokens not counted)
- **Subagents:**
  - D1: Sonnet, about 8k.
  - Spec adversary: Opus, about 13k.
  - B: Opus, about 21k.
  - C: Opus, about 30k.
  - Reserve-cap fix: Opus, small.
  - E: Sonnet; it was hit by the usage limit and rerun.
- **Sessions:** A1/A2 and D ran as Sonnet sessions (`local_0363be85…` and `local_790919da…`). Exact totals come from `tools/agent_usage.py` in chat 2.
- **Findings:** all reported issues were real; the reserve-cap stall came from a 4-slot integration test. No noise worth noting.

## UNVERIFIED (needs a phone, node or air)
- The B1 probe on firmware.
- Every receipt arm (jitter, want_ack, repeat, priority).
- B8 on a real phone.
- B10 (to-phone queue loss).
- The slot reserve under real relay load.
- N50 (4 of 4 within 30 s).

## Next: chat 2 (exit review, plan section 5)
1. Merge `main` (53c7d2c) into this branch.
2. **Review 1:** `meshkit-code-reviewer`, Opus, high, on B, C, S, `BLETransport.swift` and `AirtimePolicy.swift`. B and C were written on Opus, so the reviewer shares the author's model.
3. **Review 2:** Opus, medium, on A1, A2, E and the rest of D.
4. **Fixes:** Opus for B/C files, Sonnet otherwise; effort medium for bugs and minor findings, high for data-loss or state-machine findings; regression test first. Fix re-checks on Opus, medium.
5. Map the checklist properties to tests.
6. Run the gate, update the `plan.md` Progress log and cost line (`python3 tools/agent_usage.py --logs ~/.claude/projects/-Users-natanzamanzadeh-Documents-claude --match lora_project --total --since 2026-10-15`), and commit when the user says so.
7. Then the 4c bench chat (plan section 6), after the F4 close-out.
