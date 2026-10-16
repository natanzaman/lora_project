# Handoff: 4c bench, chat 4 (bench DONE: R1 to R5 run, verdicts recorded)

## Commits and tree
- No commits. main at `36fb0ee`. Uncommitted: the "## 4c bench (R1 to R5)" section of `docs/phase4-bench-session.md` (chats 1 to 4) and this file. Other untracked files in main belong to other sessions. Commit only on Natan's ask, explicit `git add <these two paths>`.

## Builds (checks)
- No rebuild, no code change, no gate run in chats 2 to 4. App Debug from 36fb0ee (installed 2026-10-15 18:18:20); `.build-orch/debug/meshctl`. The hub held soaks and gates until this report: **the bench is done, they may resume.**

## Hardware state at the end (13:10, 2026-10-16)
- Jewsy CoreDevice id `548BEA48-7747-5A67-8F6D-9FF217DB0935`, bundle `com.natanzaman.meshkitdemo`; **app running since the R5 relaunch 13:02:37 with `-ReceiptWantAck 1`** (Debug knob, not shipped behaviour). Node A `cefe` on battery next to Jewsy; node B `5e95` on USB `/dev/cu.usbmodem11301`. No meshctl process left running.
- Procedure (for any rerun): launch `xcrun devicectl device process launch --device <id> --terminate-existing com.natanzaman.meshkitdemo -- -ReceiptWantAck 1` (phone unlocked); pull `xcrun devicectl device copy from --device <id> --domain-type appDataContainer --domain-identifier com.natanzaman.meshkitdemo --source "Library/Application Support" --destination ~/lora_hw_private/phase4c/jewsy-<run>` (works locked); start runs detached: `nohup perl -MPOSIX -e 'fork and exit; setsid(); exec @ARGV' ~/lora_hw_private/phase4c/<script> <args> > ~/lora_hw_private/phase4c/<name>.nohup 2>&1 &` via `run_in_terminal`; a Haiku `waiter` on the run's done line.
- Phone-sent text states: scratch script `outb.py` (per msgId `outbound` lines; in this chat's scratchpad, not kept); receipts: `~/lora_hw_private/phase4c/rdelay.py`.

## Results (full text in docs/phase4-bench-session.md, "4c bench")
| run | when | result | A util median |
| --- | --- | --- | --- |
| R1 = R2 (a) `r1` | 10-15 18:58 | 12/12, 7 attempt 1, receipts 14/14 heard | 23.7 % |
| R2 (b) jitter `r2b` | 10-15 19:12 | 12/12, 6 attempt 1, receipts 13/15 | 20.9 % |
| R2 (c) want_ack `r2c3` | 10-16 08:46 | 12/12 attempt 1, receipts 12/12, 24 tx | 11.4 % |
| R2 (d) repeat 8 s `r2d` | 10-16 09:11 | 12/12 attempt 1, receipts 23/24, 36 tx | 13.7 % |
| R2 (a) `r2a2` | 10-16 09:33 | 12/12 attempt 1, receipts 12/12, 24 tx | 21.4 % |
| R3a F1 meshctl bursts | 10:07 to 10:34 | N=1 3/3, N=4 12/12, N=8 24/24 within 30 s | 24.8 % |
| R3b phone bursts | 11:19 to 11:43 | bursts 1, 3, 4: 4/4 within 13 s each | 23.0 % |
| R4 F2 locked `r4` | 11:47 to 12:43 | 12/12 attempt 1, 5.7 to 10.2 s; 12/12 receipts `heard_on_mesh` | 13.6 % |
| R5 B10 `r5-t1/t3/t6` | kill 12:51:33, relaunch 13:02:37 | 3/3 reached phone after relaunch, receipted | n/a |

**Verdicts (plan section 6):** F1 PASS; F2 PASS; B5 PASS (no `failed` in any B `send.jsonl`; the phone's 3 `delivery.no_receipt` were texts B never got); B1 **not exercised** (phone TX queue lowest 7 free, never `free 0`, 0 probes); B10 PASS for this one run. No B15+ findings.

### Chat 4 details
- **R3b closed:** burst 4 (11:33:02 to 11:33:09) 4/4 delivered 6.2 to 10.9 s, attempt 1. Burst 2 (sent 11:26 while B had no `watch`): 4 attempts each while nobody listened; text 4 got a 5th try 11:33:55 and was **delivered** 11:34:07 (+452 s); texts 1 to 3 ended `failed` `delivery.no_receipt` at attempt 4 (11:34:45 to 11:35:32, when their 5th tries were due). Reading: the airtime governor's raised level (smoothed A util above 25 %; samples 35.7 to 41.3 %) caps texts at 4 attempts (`AirtimePolicy.raisedMaxAttempts`, B13). As designed. Gap: the phone log does not record airtime level changes, so the raise time is inferred.
- **R4:** phone `background` from 11:47:21 to the pull; receipts 3.1 to 3.3 s after each text (bare debounce), 0 `failed.5`, 0 repeats, TX queue lowest 13 free; 24 transmissions.
- **R5:** `run-r5.sh` t0 12:52:03 (about 30 s after the kill); B sent at kill +1.5, +3.5, +6.5 min. Relaunch 13:02:19 (`appLaunch` 13:02:37.8, `ready` 13:02:42.7). A handed the first two texts to the phone 0.6 and 1.4 s after `ready`; one envelope (2 entries) 13:02:47.7, heard by B 13:02:50. Third text: phone got B's 5th attempt 13:02:59, receipt 13:03:02.5, B delivered 13:03:03.5. **Procedure gap:** the +1 and +3 runs wait only 90 and 150 s, so their meshctl exited "not delivered" before the relaunch; their receipt was heard by the `r5-t6` process (`receiptsReceived` 2 entries), so their delivery is shown on the air, not in a sender's state. Next time: one sender for all three, or waits past the relaunch.
- B10 count now: a text lost once in three force-quit runs (4b first run lost one; 4b 12:07 repeat and R5 none). Cause unknown; festy hand-over line 5 stands.

### Earlier chats (kept short)
- R2 (d): A held each first receipt 1.4 to 12 s before air (firmware scheduling). R3a: 8 of 20 want_ack receipt envelopes `packet.failed.5` under bursts; 6 of them B had applied (wasted resends, about 18 transmissions), 2 B never heard (text retries recovered both). Firmware implicit-ACK behaviour, not a MeshKit bug. A's channelUtil peaked 45.9 %.
- First R3a launch died with its Terminal tab (10:16); since then every run starts detached. B's serial port blinked at 10:14:51, no effect.

## Decisions (Natan)
- 2026-10-16 about 10:00: pick R2 arm (c) want_ack. Reverse: relaunch without `-ReceiptWantAck`, and 4c-3 sets the default off.
- 2026-10-16: "yes go for pulling logs from phone while r3a runs. dont need to ask"; R3 to R5 today.
- 2026-10-16 about 11:46: "1 yes keep want_ack" for R4 and R5. Reverse: rerun R4/R5 without the knob.
- 2026-10-16: "Yes go for R5 including the relaunch."

## Decisions pending for Natan (for the hub / 4c-3; recommendation first)
1. 4c-3 receipt default: want_ack on, given R3a's burst cost? Recommend: on, with the burst cost and the untested festival load written next to the default in the spec, and a busy-channel test as its own initiative. Both morning arms (a2) and (c) tied on rate and airtime; want_ack is the only one with radio-level recovery.
2. Log airtime level changes in the phone log (a `sessionNote` on raise/relax)? Recommend yes, as a small item in a later phase, not 4c-3 (diagnostics only).

## Subagents
- Haiku `waiter` x4 in chat 4 (13.9k to 15.3k tokens each): r3b2 done 11:43:56; r4 done 12:43:38; R5 relaunch timer 13:02:09; r5 all done 13:03:04. All correct.
- Chats 1 to 3: Haiku `waiter` x4 (12k to 14k each).

## Not verified
- Why the 10-15 19:31 want_ack launch drew no Routing results.
- Why terminal tabs vanished in chat 3; why B's port blinked at 10:14:51.
- The exact airtime raise time in R3b (inferred from A's samples, not logged).
- B1 probe on hardware (never reached `free 0`).
- want_ack and every verdict under festival load (channel here 4 to 46 %, medians 11 to 25 %).

## Next chat
- No bench work left. The hub resumes soaks and gates; merge order per the hub's handoff (bench -> flake -> ensureLoaded -> P1 -> 4c-3). 4c-3 takes pending decision 1 (receipt default) using the R2 table and the R3a burst cost.
- If Natan wants the bench doc committed: `git add docs/phase4-bench-session.md docs/handoff-2026-10-15-phase4c-bench.md`, on his ask only.
