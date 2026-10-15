# Phase 4b bench session (build a857d77, 2026-10-14)

Session record for `docs/field-tests.md` F1 to F4, F8, F13. Raw output stays in `~/lora_hw_private/phase4b/` (outside the repo). Times are local (PDT). Written during the session; numbers are first reads and get a full `tools/field_report.py` pass at the end.

## Setup

- App a857d77 installed on Jewsy (iPhone 16 Pro) on 2026-10-13 16:53; meshctl built from a857d77 into `.build-orch/debug/meshctl`. The tree has since moved on (Spec Draft 9, festy integration commits, another chat's uncommitted work); nothing was rebuilt, so every result here is for a857d77.
- Only one phone available (the iPhone 13 is away). **F13 is adapted:** B on the Mac sends with meshctl, Jewsy is the receiver with Bluetooth off (user agreed 2026-10-13).
- Node A `cefe` with Jewsy across the house, **on battery** (98 % at 10:19, not on a charger as first planned). Node B `5e95` on the Mac, `/dev/cu.usbmodem11301`, confirmed by `meshctl nodes` at 10:07. A heard by B at hops 0, SNR 8 to 12.
- `meshctl nodes --json` has no channel utilization or airUtilTx, so B's before/after values for those are not recorded; A's come from the phone log (`nodeStats`).

## F1(a): meshctl bursts from B (10:08 to 10:35)

Script `~/lora_hw_private/phase4b/f1/run-f1a.sh`: N = 1, 4, 8, 3 runs each, 3 min start to start, `--every 2 --wait 120`.

| Run | Start | Delivered | Heard after (s) | Delivered after (s) | Attempts | Note |
| --- | --- | --- | --- | --- | --- | --- |
| n1r1 | 10:08 | 1/1 | 5.9 | 35.6 | 2 | |
| n1r2 | 10:11 | 1/1 | 2.4 | 7.0 | 1 | |
| n1r3 | 10:14 | 1/1 | 3.5 | 8.6 | 1 | |
| n4r1 | 10:17 | 4/4 | 10 to 24 | about 60 to 65 (all at once) | 2 to 3 | fails the 30 s target |
| n4r2 | 10:20 | 4/4 | 10 to 49 | 89 to 128 | 3 to 4 | fails |
| n4r3 | 10:23 | 0/4 | 2 of 4 heard | none in 120 s | 3 to 4 | overlapped the user's 4 phone texts (10:25:19 to 10:25:28); not a clean run |
| n8r1 | 10:26 | 0/8 | 1 of 8 heard | none in 120 s | 3 to 4 | A's queue saturated (below) |
| n8r2 | 10:29 | 0/8 | none | none in 120 s | 3 to 4 | phone received 8/8, held the receipts |
| n8r3 | 10:32 | 0/8 | none | none in 120 s | 2 to 3 | phone received 8/8, held the receipts |
| n4r4 | 10:52 | 0/4 | none, never handed to B | | 0 to 1 | harness problem H1, not radio data |

Caveat for every run from n4r3 on: see **H1** (meshctl resumed earlier unfinished texts, so the load was higher than N).

### What the phone log shows (Jewsy, pulled 10:45, `~/lora_hw_private/phase4b/jewsy-1045/`)

- Channel utilization (A's `nodeStats`) rose from 22 % (10:19) to 50 to 60 % (10:24 to 10:30), back to 6 to 20 % after 10:39. 50 different stranger nodes were heard between 10:19 and 10:45 (`ignored_packet` notes); A relays them (rebroadcast ALL).
- A's TX queue (`txQueue`, 16 slots) went to **0 free at 10:26:48** and stayed at 0 to 1 until at least 10:28:47. In the same window: 3 × `packet.rejected.32` (receipt writes refused by A; code 32 is very likely the firmware's queue-full error, UNVERIFIED) and 4 × `packet.failed.5` (`MAX_RETRANSMIT`) on the phone's own retries.
- **10:28:35 to 10:36:21: the phone wrote nothing to A** although it had received every text of n8r2 and n8r3. Four receipt envelopes (5, 9, 8 and 2 receipts) went out together at 10:36:21, when A next reported 15 free. B's 120 s waits had ended by then, so B logged 0 delivered and "A not heard since 10:26:40".
- No reboot of A and no Bluetooth drop in the window (airUtilTx kept rising, no handshake). The user's reboot of A was before 10:19.

## F1(b): 4-text bursts typed on Jewsy, B as crew peer (`watch`, clean state dir)

B ran `meshctl watch` 10:56 to 11:06 with a fresh state dir (H1). The user typed 4 texts per run. Phone log pulled 11:07 (`~/lora_hw_private/phase4b/jewsy-1107/`). B received all 12 texts 1 to 7 s after they were sent and sent each receipt about 3 s after receiving. The phone's TX queue never went below 11 free, and B's never below 12.

| Run | Start | Delivered | Heard after (s) | Delivered after (s) | All 4 within 30 s |
| --- | --- | --- | --- | --- | --- |
| b1 | 10:57:11 | 3/4 | 3.8 to 21.4 (one never "heard") | 5.5, 10.5, 33.5; `b1 3` **failed: no receipt** (10:59:17) | no |
| b2 | 10:59:43 | 4/4 | 2.6 to 22.1 | 7.9, 37.9, 42.2, 78.9 | no |
| b3 | 11:03:01 | 4/4 | 5.1 to 13.1 | 6.0, 42.2, 44.0, 47.2 | no |

So 0 of 3 runs meet the target, with no queue saturation this time. The delay is on the receipt path: B answers within about 3 s, but the phone sees the receipts 30 to 70 s later or not at all. The user's screenshot (11:06) matches: 11 ticks, `b1 3` "Failed: no receipt".

Trace of `b1 3` (`…1fbebe`): sent 10:57:20; B received it at 10:57:27 and sent a 2-receipt envelope at 10:57:32 (most likely `b1 3` and `b1 4`); the phone never got that envelope. The phone retried at 10:57:37 and 10:58:14; B received both duplicates and sent single receipts at 10:57:42 and 10:57:45, and the phone got one of them at 10:57:57, which matched `b1 4`. B sent no receipt after the 10:58:14 retry. The phone marked the text failed at 10:59:17. B sent a 1-receipt envelope at 11:01:01, which the phone received at 11:01:02, and the text stayed "failed".

## F13 (adapted): texts sent while Jewsy's Bluetooth is off (11:11 to 11:21)

Script `~/lora_hw_private/phase4b/f13/run-f13.sh`, fresh state dir per run. Jewsy's Bluetooth was off from 11:11:27 to 11:18:47; the user turned it on later than planned, so the two runs merged into one off period.

- **"F13 t1"** (B, 11:12:30): heard in 3 s. B's 300 s wait ended at 11:17:50 with the phone still away (its receipt went out after that).
- **"F13 t5" 1/5 to 5/5** (B, 11:18:31 to 11:18:39, phone still away): 1/5 heard at 11:18:51; 2/5 to 5/5 heard only after the reconnect (11:20:05 to 11:20:26, after B's retries). All 5 delivered at 11:20:25 to 11:20:26.
- Phone: Bluetooth on 11:18:47, link `ready` 11:18:54 (7 s, no user action). **A handed over all 6 held texts** at 11:18:54 to 11:18:56, oldest first, none doubled (user confirmed on screen). Receipt envelopes went out at 11:19:02, 11:19:02, 11:19:07, 11:19:40 and 11:19:44 (11 receipts for 6 texts; B's retries arrived as duplicates and were receipted again). A's TX queue fell to 2 free at 11:19:44. Channel utilization 46 % at 11:20.
- **Result:** the node holding the texts **PASS** (6 of 6, one held for 6.5 min). Delivered within 60 s of reconnect: **FAIL**, 98 s after Bluetooth on (91 s after `ready`). "Heard while the phone is away": 2 of 6 before the reconnect, though the 5-text burst had only 8 to 16 s with the phone away, so this part is not a fair test.

## F3: app killed, then phone off

Position requests from B with the Meshtastic Python CLI (`~/.venvs/meshtastic`, `--request-position --dest '!f1b1cefe' --ch-index 0`); texts from B with meshctl (fresh state dir). Output in `~/lora_hw_private/phase4b/f3/`.

**Part 1, app killed** (the user force-quit the app at about 11:24; the app's last log line before that was `background` at 11:21:48):
- Position request 11:24:36: **no answer** in 30 s. Repeat at 11:27:45 (after A's 3 min limit): **answered in about 2 s**, full precision. Counted as a pass for "A answers with the app killed". Why the first went unanswered is open (an earlier request within 3 min that we cannot see, or the reply lost).
- Text "F3 killed" from B at 11:28:30, heard 11:28:35. App reopened 11:33:31, link `ready` 11:33:35. **The text never reached the phone**: no `incomingText` after the relaunch (log pulled 11:35 with live traffic up to then), not on screen; a second force-quit and relaunch at about 11:43 did not bring it either. A did not reboot (airUtilTx kept counting). **FAIL.**

**Part 1 repeat, app killed again** (12:06:27 `background`, the user force-quit at about 12:06; B listened only until 12:12:24, a timing slip on my side, so B's tick is UNVERIFIED):
- "F3 killed 2" from B at 12:07:13, heard 12:07:17. App reopened 12:18:44, link `ready` 12:18:49, **text received 12:18:49, receipt sent 12:18:54** (10 s after reopening), held on A for 11 min. On screen: sent 12:07, received 12:18, 0 hops. **PASS.**
- So the force-quit loss in the first run did **not** reproduce: 1 text lost, 1 held and delivered.

**Part 2, phone off** (Jewsy switched off by 11:50; switched on at about 12:01, which was later than planned, 11:53):
- Position request 11:50:13: **answered in 3 s**, full precision, phone off. **PASS.**
- Text "F3 off" from B at 11:50:45, heard 11:50:49. B's 8 min wait ended at 11:59:17, before the phone was on, so B logged "not delivered"; that is a test-timing slip, not a finding.
- Phone: app launched 12:02:16, link `ready` 12:02:22, **"F3 off" received at 12:02:22 (6 s after launch), receipt sent 12:02:27 (11 s after launch).** Seen on screen. Phone side **PASS** (within 60 s of reopening). B's side **UNVERIFIED**: nothing was listening when the receipt went out, so the "delivered" tick on B was not observed.
- So A holds a text for a phone that is off (here about 11 min) and hands it over at reconnect. The force-quit text (Part 1) is the one that vanished.

## F8 (house version): reconnect after leaving Bluetooth range (12:21 to 12:24)

A on a table; the user walked Jewsy out of range with B listening as a crew peer (fresh state dir). Phone log pulled 12:26 (`~/lora_hw_private/phase4b/jewsy-1226/`).

- User left 12:21:31. **Link down 12:21:50** (`waitingToReconnect`, 2 attempts, then `connecting` stayed pending: iOS held one outstanding connect request and did not cycle).
- Two texts queued by the user at **12:22:57 and 12:23:03** (state `queued`, nothing sent).
- **Reconnected on its own at 12:23:22** (`handshaking`), link `ready` 12:23:26 with no taps. Both texts handed to A at 12:23:26 to 12:23:27, heard on the mesh 12:23:40 to 12:23:41, **both delivered at 12:23:51** (25 s after `ready`, attempts 2).
- Time back in range: the user says they walked back and the link came up while they were sending the "queued 2 messages" report, i.e. at about 12:23:20, so the reconnect came within seconds of being in range (no exact in-range time was taken).
- **Result:** reconnect with no user action **PASS**; both texts delivered **PASS**; "within 30 s of being back in range" **PASS** by the user's account, not timed.

## F2: phone locked (partial: 8 of 12 texts)

Jewsy locked in another room next to A from 12:31:44, app in the background (never opened), A connected over Bluetooth. B sent one crew text every 5 min from 12:32:28 with `meshctl send-text --count 12 --every 300` (fresh state dir). **The run was cut short at text 8 (13:07:44): the chat session that owned B's sender ended, which killed the process; texts 9 to 12 were never sent.** The phone was still locked at 14:17 and its log was pulled then without unlocking (`~/lora_hw_private/phase4b/jewsy-1420/`).

| # | Sent | Phone received | Phone receipt sent | B's result |
| --- | --- | --- | --- | --- |
| 1 | 12:32:28 | 12:32:29 | 12:32:32 | delivered 12:32:34 (att 1) |
| 2 | 12:37:48 | 12:37:50 | 12:37:53, 12:38:14, 12:40:30 | delivered 12:43:06 (att 5): 5.3 min |
| 3 | 12:42:46 | 12:42:49 | 12:42:52 (2 receipts), 12:43:07 | delivered 12:43:06 (att 2) |
| 4 | 12:47:47 | 12:47:56 | 12:47:59 | delivered 12:48:01 (att 1) |
| 5 | 12:52:47 | 12:52:49 | 12:52:52, 12:53:17, 12:54:19 | **failed: no receipt** 13:02:47 (att 5) |
| 6 | 12:57:44 | 12:57:46 | 12:57:50 | **failed: no receipt** 13:07:04 (att 5) |
| 7 | 13:02:47 | 13:02:50 | 13:02:53, 13:03:16, 13:05:20, 13:07:33 | delivered 13:07:44 (att 5): 5 min |
| 8 | 13:07:44 | 13:07:46 | 13:07:49, 13:08:06 | delivered 13:08:20 (att 2) |

- **The locked phone did its part: 8 of 8 texts received 1 to 9 s after sending, a receipt sent within 3 to 4 s of each, no session drop, one app launch, no reconnect.** iOS did not throttle Bluetooth while the app was in the background with the screen locked, for 36 min.
- **Delivered on B: 6 of 8** (3 within 30 s). Texts 5 and 6 never got a receipt back although the phone sent them 1 to 3 times each; 2 and 7 took 5 min. The loss is on the receipt path (phone, A, air, B), the same as F1's B5/B7. Nothing here points at the lock.
- B's position on the phone: 24 updates in 49 min, median gap 120 s, largest gap 241 s (twice the 120 s interval). Borderline **PASS** for "no older than 2 broadcast intervals". A's position: median 120 s, largest gap 170 s.
- **Result:** "phone log shows each text received and a receipt sent while locked" **PASS (8 of 8)**; "12 of 12 reach delivered on the Mac" **FAIL (6 of 8 sent, 4 not sent)**, cause the receipt path, not the lock. A full 12-text run with a proper listener is still needed for the 12 of 12 number.

### F2b: full 12-text rerun (14:26 to 15:22)

Same setup, started from a script in the Terminal tab (`~/lora_hw_private/phase4b/f2b/run-f2b.sh`, snapshots of B's delivery state every minute). A was meant to charge in the other room but its battery went 93 % to 92 % (4.09 V to 4.08 V) over the hour, so it was probably not charging; B 101 %. Phone log pulled 15:23 while still locked (`~/lora_hw_private/phase4b/jewsy-1523/`).

| # | Sent | B: heard after | B: delivered after | B attempts | Phone receipts sent (times after receipt of text) |
| --- | --- | --- | --- | --- | --- |
| 1 | 14:26:07 | 15 s | 281 s | 5 | +3, +21, +141, +278 s |
| 2 | 14:31:27 | 7 s | 44 s | 2 | +3, +29 s |
| 3 | 14:36:25 | 7 s | 7 s | 1 | +3 s |
| 4 | 14:41:25 | 8 s | 171 s | 4 | +3, +19, +167 s |
| 5 | 14:46:25 | 5 s | **failed** | 5 | +3, +21, +148 s |
| 6 | 14:51:25 | 10 s | 52 s | 2 | +3 (2 receipts), +28 s |
| 7 | 14:56:25 | 6 s | **failed** | 5 | +3, +25, +146 s |
| 8 | 15:01:25 | 6 s | 6 s | 1 | +3, +28 s |
| 9 | 15:06:25 | 11 s | 25 s | 2 | +3, +18 s |
| 10 | 15:11:25 | 9 s | **failed** | 5 | +3, +28, +168 s |
| 11 | 15:16:25 | 10 s | 169 s | 4 | +3 (2 receipts), +20, +136 s |
| 12 | 15:21:25 | 5 s | 9 s | 1 | +3 s |

- **Phone (locked 56 min, app never opened): 12 of 12 texts received 1 to 3 s after B sent them, receipts sent for all, 29 envelopes, all accepted by A (`handed_to_node`), TX queue never below 13 free, no `rejected` or `failed` results, no reconnect, one launch.** The lock is not a factor.
- **B: 9 of 12 delivered, 3 failed (no receipt after 10 min, 5 attempts); only 3 of 12 delivered within 30 s on the first try (texts 3, 8, 12), 3 more under a minute.** Every failure and every slow delivery had the phone's first receipt sent 3 s after the text; the first receipt reached B in at most 4 of 12 cases, and at best 9 of 29 envelopes demonstrably reached B. The receipt leg (phone, A, air, B) loses about two thirds of its packets here, although B to A (the texts) worked on the first transmission 12 of 12 times.
- **F2 verdict:** phone side **PASS (12 of 12, receipts sent while locked)**; "12 of 12 reach delivered on the Mac" **FAIL (9 of 12)**. B's position freshness is a PASS from the first run.

## F4: node battery, full day (2026-10-14 16:05 to 2026-10-15 16:14)

Both nodes on battery, no USB, configured intervals (A: smart position and 600 s timer; B: 120 s position; telemetry 1800 s). B in the room with A, no phone attached to B; Jewsy paired to A, app in the background, never force-quit.

- **Start readings:** B 101 % (4.20 V) at 15:22 (last `meshctl nodes` before it was unplugged); A 91 % (4.063 V) at 16:04:26 from the phone log (A: 92 % at 15:22, not charged). Phone log copy at the start: `~/lora_hw_private/phase4b/jewsy-f4start/`.
- **End of run (tomorrow):** plug B into the Mac (ask first), read `meshctl nodes` for B's battery and voltage, pull Jewsy's log (A's `nodeStats` about once a minute) and run `tools/field_report.py` on it. Report %/h per node; the 24 h target is at least 24 h projected from 100 %.
- **Caveat:** the app may rotate or prune old log files; the start copy above is the safeguard. B's battery has only the two readings, so its %/h is an average over the whole run.
- **End readings (2026-10-15):** B 56 % (3.80 V) at 16:14:26 from `meshctl nodes` over USB (`~/lora_hw_private/phase4b/f4end/`). A 49 % at 16:13:30 from the phone log (`field_report.py`, report in the same folder; phone log copy `~/lora_hw_private/phase4b/jewsy-f4end/`); B's node list agrees (A 49 %, 3.77 V).

| Node | Start | End | Hours | Drain | Projected from 100 % |
| --- | --- | --- | --- | --- | --- |
| A (T1000-E, phone attached over Bluetooth, smart position + 600 s) | 91 % 16:01:26 | 49 % 16:13:30 | 24.2 | 1.7 %/h | about 57 h |
| B (T1000-E, no phone, 120 s position) | 101 % 15:22 | 56 % 16:14:26 | 24.9 | 1.8 %/h | about 55 h |

- **F4 verdict: PASS.** Both nodes project more than twice the 24 h target. B's start reading of 101 % was taken on USB power, so its true drain may be slightly lower. A's drain was 2.3 %/h while the phone was connected (91 % to 74 % by 23:26) and 1.7 %/h overnight with no phone (74 % to 51 % by 12:38), so the Bluetooth link costs about 0.6 %/h (one run, two points per segment).
- **Phone:** Jewsy drained 8.7 %/h over the 8.7 h the app logged, not charging (45 % at 23:27). Other phone use is not separated out.
- **B14 (app, open question, moved out of Phase 4): the app did not reconnect after a background link drop, and the phone then died.** At 23:27:43 the link to A dropped. The app made 4 reconnect attempts in 36 s (two `connect_failed`, one `want_config_write_failed`), logged `waitingToReconnect` attempt 5 at 23:28:19, and then logged nothing until a new launch at 12:38:31 the next day, when the phone was at 5 % and charging. The phone was at 45 % at 23:27 and draining about 8.7 %/h, so it most likely ran flat around 04:30. That explains most of the 13 h gap, as the user suspected. It does not explain the roughly 5 h between the last attempt and the likely shutdown, when the phone was on and the app made no attempt. Likely cause, unverified: the backoff waits on a timer, and iOS suspends a background app that has no pending Bluetooth request, so the timer never fires. The usual fix is a pending `CBCentralManager.connect`, which does not time out and wakes the app when the node is back. **User decision (2026-10-15): not part of Phase 4.** It becomes its own initiative, a long-run test that a locked phone left alone stays connected to its node or reconnects by itself.

## Findings

Ids are for this session; each becomes an N-id in `decisions.md` when triaged.

- **B1 (app, bug, likely N50 root cause; hypothesis):** after A reports 0 free slots, the app stops writing to A until a later QueueStatus arrives. None arrived for 7.5 min (10:28:47 to 10:36:21), so receipts sat on the phone and the sender saw "not delivered" for texts that had arrived. Look at the slot gating in `Session.swift` (`freeSlots`, `SlotWaiter`, `unanswered` expiry) for a stale `free = 0` with no timeout or probe. To confirm in 4c with a test that holds the queue at 0 and then goes silent.
- **B2 (protocol/app, design):** one receipt envelope per incoming text during a burst doubles the packet count on a busy channel. Receipts batched over a short window (the phone did batch 5 to 9 per envelope once released) would cut airtime. Input for the N50 fix.
- **B3 (mesh, environment):** the bench is not quiet: about 50 stranger nodes in 25 min, channel utilization 20 to 60 %, and a crew-only node relays all of them (rebroadcast ALL, `docs/hardware.md`). Burst limits must be set for a busy channel, not a quiet one. Ties to N55 (packet_heard volume): check the hourly count from this log.
- **B4 (app, behaviour to confirm):** the user's 4 texts sent while B was not answering ended `failed (delivery.no_receipt)` at 10:28 in the log; the user saw nothing that looked like a failure. Check what the Texts UI shows for `no_receipt` (expected: a clear "not delivered" state).
- **B5 (MeshKit delivery, bug candidate):** a lost receipt envelope is not reliably repaired. B received all three copies of `b1 3`, but the last retry (10:58:14) drew no receipt, so a text that arrived ended "failed: no receipt". Check `DeliveryEngine`'s duplicate handling: a duplicate of an already-receipted text should always re-trigger its receipt (rate limited per message, not dropped). The phone app and meshctl share this code.
- **B6 (app, bug candidate):** a receipt that arrives after the text is marked failed seems not to revive it (the 11:01:02 envelope; `b1 3` still "failed" at 11:06). UNVERIFIED which text that receipt was for (H3). If confirmed, a late receipt should move failed → delivered.
- **B7 (radio, observation):** with no queue saturation, 7 of 12 texts still took 33 to 79 s to be delivered, almost all of it on the receipt path. Collisions between the phone's burst, B's receipts and stranger traffic are the likely cause. The N50 fix has to cover receipts (batching, jitter) and not only the sender's pacing.
- **B8 (app, minor):** with Bluetooth powered off (11:11:27 to 11:18:47) the app kept cycling `connecting` / `waitingToReconnect`, 16 attempts. It should wait for `poweredOn` instead. Reconnect after power-on was quick (7 s), so this is only waste.
- **B9 (receipts after a reconnect):** the phone answered 6 held texts with 5 envelopes (11 receipts) within 42 s, but B saw "delivered" only 98 s after Bluetooth came back. The receipts waited in A's queue behind B's retries and relayed stranger traffic. Same root as B7: after a reconnect, held texts plus sender retries make a burst. Input for the N50 fix (one combined receipt envelope for everything handed over at reconnect).
- **B10 (cause unknown, seen once in two force-quit runs): a text sent while the app is force-quit was lost once.** The repeat (12:07, same procedure, kill noted to the second) was held 11 min and delivered, so this is not reproducible on demand. Differences between the two runs that might matter: in run 1 the first position request to A went unanswered (the second, 3 min later, was answered), the app had been backgrounded for about 3 min before the kill, and the gap between kill and send was about 4 min (run 2: under 1 min). Keep it open at "seen once"; the 4c plan below stays. Original description: "F3 killed" was heard on the mesh but never handed to the phone after two relaunches, while in F13 (Bluetooth off, app alive) A held 6 texts for up to 6.5 min and handed all of them over, and in F3 Part 2 (phone fully off) A held "F3 off" for about 11 min and handed it over. So the loss is specific to a force-quit with the phone and its Bluetooth still on. One run only: it needs repeating before it is called a bug (see F3 repeat below). Candidates: (a) after a force-quit, iOS keeps the Bluetooth link "up" for a while and A pushes the text into a dead link and drops it (this fits the two other cases best); (b) the app's CoreBluetooth state restoration (`bluetooth-central` background mode plus a restore identifier in `CoreBluetoothCentral`) behaves differently after a force-quit; (c) the firmware clears its to-phone queue on some disconnect paths. Next step (4c): repeat with timestamps on both sides, the force-quit time noted to the second, and B sending at 1, 3 and 6 min after it; read the firmware's PhoneAPI close/queue code. Delivery engine view: the sender (B) never got a receipt and would retry; check whether its retries reached A after the relaunch (they did not within B's 300 s).
- **B11 (app, minor UI):** incoming texts show the arrival time, not the sender's time: "F13 t1" was sent 11:12:30 but shows 11:18 (when the phone got it). For held texts this hides the delay; show the sent time, or both when they differ by more than a minute. (The user reports the message details do show both sent and received, e.g. sent 12:07, received 12:18, 0 hops; only the bubble shows the arrival time.)
- **B12 (receipt path, bug candidate, strengthens B5/B7):** in F2 the phone sent receipts for text 5 three times (12:52:52, 12:53:17, 12:54:19) and B never got one; text 6 the same. Both ended "failed: no receipt" for texts the phone had received within 2 s. Open question for 4c: do those receipts leave A at all (A's TX queue, `packet.rejected` or `MAX_RETRANSMIT` results on the phone side), or do they leave and get lost? The F2 phone log has `packetResult` lines for them (17 results in the window); read them next to B's side.
- **B12 update after F2b (the main open question for 4c): why do receipts from A to B get lost about two thirds of the time while texts from B to A do not?** The phone gave every receipt to A within 3 s (F2b: 29 of 29 accepted, queue never low). Candidates, none checked: (a) A holds the receipt behind its relayed stranger traffic and position/telemetry broadcasts and the radio collides or defers (channel utilization 20 to 60 %); (b) A is a battery T1000-E with a weaker or different antenna position than B, so A to B is the weak direction at the bench distance (SNR at B was 10 to 12 dB, which argues against); (c) B's firmware or `meshctl` drops the receipt (replay-window or duplicate handling) while the sender is waiting: in F1(b) and F13 B sent receipts to the phone with similar traffic and the phone got them. To separate them, B needs a packet log while it sends: see H5.
- **H5 (meshctl, gap, needed for 4c):** `send-text` crew mode does not log the packets B hears, only the delivery states, so a lost receipt cannot be told from a dropped one. Add `--log-packets FILE` (same JSON as `watch`) to `send-text`, then repeat 12 texts with B's packet log next to the phone's receipt times (a text's receipts leave A about 3 s after the text).
- **H4 (harness, process):** a long unattended test run owned by a chat session dies with that session. Run future 60 min tests from a script started with `nohup` in the Terminal tab, not as a session background job, and write each result to disk as it arrives (`meshctl send-text --json` printed nothing until the end, so B's `delivery.json` was the only record).
- **H3 (meshctl, gap):** `watch --json` `receiptsSent` lists counts, not message ids, so a lost receipt cannot be traced to its text from B's side.
- **H1 (meshctl, harness bug):** `send-text` reloads the state dir and resends every unfinished text from earlier runs before the new ones, so back-to-back burst runs pile up (11 unfinished in B's state by 10:52; n4r4 never handed a text to the node, first write refused). For tests: a fresh `--state-dir` per run, or a flag to skip resumed texts. For F1(a) re-runs: redo n4r3, n8r1 to n8r3 with a fresh state dir per run.
- **H2 (meshctl, gap):** `nodes --json` lacks channel utilization and airUtilTx for my node; F1 wants them before and after each run.

## For the festy integration (hand-over list)

Things the festy app and the MeshKit integration need to know or carry over, from this session:

1. Bursts of 4+ texts do not deliver within 30 s on a real (busy) channel with a857d77; 8-text bursts saturate the node's 16-slot TX queue. Until the N50 fix (4c) lands, the festy UI should not encourage rapid multi-send (no "send to all" loops, no auto-resend on tap) and should show "heard" vs "delivered" honestly.
2. A "not delivered" can be a held receipt (B1), not a lost text. Festy's delivery display must tolerate receipts arriving minutes late and update the state when they do.
3. Every festy-side automatic send (roster announces, events, position requests) competes for the same 16 slots and the same channel. Budget them against the node queue, not just against airtime; the Draft 9 announce limits (5 min stranger limiter, 24 to 36 min cycle) are the right direction.
4. Even typed 4-text bursts with no queue pressure deliver in 30 to 80 s, and a lost receipt can turn an arrived text into "Failed: no receipt" (B5, B6). Festy's UI should treat "failed: no receipt" as "may not have arrived", not "did not arrive", and allow a late receipt to fix it.
5. **Force-quitting the app lost an incoming text once in two runs (B10, not reproduced).** Until it is understood, festy must not rely on texts arriving after a force-quit. It could tell users to leave the app running (not swipe it away) at the festival, and when the app comes back it could ask the crew for anything missed, e.g. a "what did I miss" request once the roster and event sync exist. Ties to the festy cloud path: messages that also go through the cloud when there is signal would cover this.
6. Show a held text with its sent time (B11), so "sent 6 min ago, arrived now" is visible.
7. Crew nodes relay strangers at festivals (rebroadcast ALL): expect channel utilization well above the bench's 60 % in a crowd (F10).

## Not verified yet

- B1 is a hypothesis from log timing; the code path is not read yet.
- `packet.rejected.32` meaning (queue full) is UNVERIFIED.
- F1(b) phone-side delivered times; F2, F3, F8, F13, F4 not run yet.
