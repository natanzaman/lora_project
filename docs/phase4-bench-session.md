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

## 4c bench (R1 to R5)

Plan: `docs/briefs/phase4c-plan.md` section 6. Build: main `36fb0ee` (code as `efedf11`): meshctl rebuilt into `.build-orch/debug/meshctl` at 18:0x, app built Debug into `.build-xcode` and installed on Jewsy 18:18:20 (over the old a857d77 app; crew and pairing kept). Raw output and scripts: `~/lora_hw_private/phase4c/` (`run-tx.sh` per run: fresh state dir, `--no-resume`, `--log-packets`, `nodes --json` before and after, delivery snapshots every 60 s; started by the user from the Terminal tab with `nohup`). Node A `cefe` on battery next to Jewsy (101 % at the start), node B `5e95` on USB to the Mac. Knobs on the phone by `devicectl device process launch ... -- -Receipt…` (the `--` is needed, or devicectl takes `-R…` as its own option); the app prints the active knobs only to the console, so the phone log does not record them.

**Conditions differ from 4b:** evening, channel utilization 14 to 21 % on A and 11 to 14 % on B (4b: 20 to 60 %), B's NodeDB holds only A and B. Results below are for a quieter channel than the one B12 was measured on. Correction (chat 2): A's own `nodeStats` in the phone log (about one per 1 to 2 min) read 12 to 33 % during R1 (median 23.7 %) and 10 to 31 % during arm (b) (median 20.9 %); B's NodeDB copy of A's value, used above, is sampled only twice and lags. Per-arm figures below use the phone's `nodeStats` for A.

Decisions (user, 2026-10-15): R1 also serves as R2 arm (a) (both baseline, 12 texts one per 60 s, phone locked); every R2 arm runs with the phone locked; jitter arm `-ReceiptJitterMs 9000` (0 to 9 s on top of the 3 s debounce).

### R1 diagnosis = R2 arm (a), baseline (18:58:22 to 19:10:23)

`run-tx.sh r1 12 60 600`; phone launched 18:18:20 with no knobs, locked next to A. Join: `tools/field_report.py --meshctl r1/send.jsonl --meshctl-packets r1/packets.jsonl` on the phone log pulled 19:12 (`jewsy-r1/`).

| # | B queued | heard after (s) | delivered after (s) | attempts |
| --- | --- | --- | --- | --- |
| 1 | 18:58:23 | 2.2 | 12.2 | 1 |
| 2 | 18:59:27 | 17.3 | 34.5 | 2 |
| 3 | 19:00:27 | 84.1 | 87.9 | 3 |
| 4 | 19:01:27 | 5.0 | 8.6 | 1 |
| 5 | 19:02:27 | 14.1 | 43.1 | 2 |
| 6 | 19:03:27 | 38.4 | 39.4 | 2 |
| 7 | 19:04:27 | 6.4 | 11.0 | 1 |
| 8 | 19:05:27 | 8.3 | 14.0 | 1 |
| 9 | 19:06:27 | 7.1 | 9.7 | 1 |
| 10 | 19:07:27 | 7.3 | 25.7 | 2 |
| 11 | 19:08:25 | 4.3 | 5.5 | 1 |
| 12 | 19:09:27 | 6.3 | 14.2 | 1 |

- **B: 12 of 12 delivered**, 7 on attempt 1 (first receipt), 8 within 30 s; 18 attempts in all. Median heard 7.1 s, median delivered 14.0 s, max 87.9 s.
- **Receipt join: phone sent 14 envelopes (14 receipt entries, 0 reads, 0 repeats); B heard 14, applied 14, never heard 0.** No envelope heard and not applied, so no B-side bug (plan's stop rule not triggered). No receipt envelope was lost on the air in this run.
- Phone: 14 crew-port packets from B logged (hops 0: 12, 1: 2) for B's 18 attempts, so about 4 text transmissions B to A did not reach the phone (count from the phone's link-quality lines; not traced per attempt). The 5 retried texts point at lost text copies, or a receipt that came after B's retry was due, not at lost receipts. TX queue lowest 11 free, no `packet.failed`, no refusals, no probes. A: channel utilization 15.4 % before, 21.0 % after; B 14.0 % / 11.3 %.
- **Reading for B12:** at 15 to 21 % utilization the receipt leg lost 0 of 14 (4b F2b at 20 to 60 %: about 2 of 3 lost). The loss looks load-dependent; this bench cannot reproduce 4b's load, so the arm comparison below measures a quiet channel.

### R2 arm (b), jitter 0 to 9 s (19:12:57 to 19:24:57)

`run-tx.sh r2b 12 60 600`; phone relaunched 19:12:33 with `-ReceiptJitterMs 9000`, locked next to A. Phone log pulled 19:31:10 (`jewsy-r2b/`), join with `--since 2026-10-15T19:12:30 --until 2026-10-15T19:26:00` (output `r2b/field_report.txt`).

| # | B queued | heard after (s) | delivered after (s) | attempts at delivery |
| --- | --- | --- | --- | --- |
| 1 | 19:12:57 | 5.9 | 15.8 | 1 |
| 2 | 19:14:01 | 5.3 | 6.8 | 1 |
| 3 | 19:15:01 | 5.7 | 16.8 | 1 |
| 4 | 19:16:01 | 4.7 | 11.8 | 1 |
| 5 | 19:17:01 | 2.6 | 29.8 | 2 |
| 6 | 19:18:01 | 71.8 | 80.6 | 3 |
| 7 | 19:18:59 | 21.5 | 27.7 | 2 |
| 8 | 19:19:57 | 78.7 | 186.7 | 4 |
| 9 | 19:21:01 | 4.7 | 9.1 | 1 |
| 10 | 19:22:01 | 3.5 | 32.3 | 2 |
| 11 | 19:23:01 | 20.4 | 24.2 | 2 |
| 12 | 19:24:01 | 15.2 | 19.6 | 1 |

- **B: 12 of 12 delivered**, 6 on attempt 1, 9 within 30 s. B heard 13 crew-port packets from A and applied 13 receipt entries. A's channel utilization 21.0 % before and after (the NodeDB value did not change, so it may be stale); B 9.0 % to 19.1 %.
- **Receipt join: phone sent 15 envelopes (15 receipt entries, 0 reads, 0 repeats); B heard 13, applied 13, never heard 2.** No envelope heard and not applied. 2 of 15 lost on the air (arm (a): 0 of 14).
- **Knob took effect:** first receipts left the phone 4.5 to 9.4 s after the text arrived (median 6.8 s over the 12 first receipts; arm (a): 3.0 to 3.2 s, the bare debounce). Re-receipts for B's retries left 23 to 108 s after the first copy, as expected.
- Phone: 15 crew-port packets from B (hops 0: 13, 1: 2) for B's 21 attempts, so about 6 B-to-A text copies did not reach the phone; with 2 receipts lost, most of the 6 retried texts were text-leg losses, not receipt losses. TX queue lowest 13 free, no `packet.failed`, no refusals, no probes. A's channel utilization (phone `nodeStats`) 10 to 31 %, median 20.9 %.
- Versus arm (a): first-receipt 6/12 vs 7/12, within 30 s 9/12 vs 8/12, receipts lost 2/15 vs 0/14. No clear difference at this load (one run each); jitter shows no gain here.

### R2 arm (c), want_ack on receipts

Phone relaunched 19:31:25 with `-ReceiptWantAck 1` (after pulling `jewsy-r2b`), locked next to A.

- **First attempt `r2c` (19:33:54) cut short:** it was started from the chat's `!` shell instead of the Terminal tab, and that shell killed the job about 10 min in (last writes 19:43:31; no `send exit` or `done` line, no snapshots, no `nodes-after`). Partial, not used for the pick: 10 queued, 8 delivered, 5 on attempt 1, 7 within 30 s, 2 still pending at the kill (text 5 at attempt 5, text 9 at attempt 3). Rerun as `r2c2` from the Terminal tab, same phone launch.
- **No Routing result for any want_ack receipt (open, traced in the r2c3 join):** in the partial `r2c` window the 9 receipt envelopes logged only `packet.handed_to_node`; none got `packet.heard_on_mesh` (the Routing ACK the firmware sends on an overheard rebroadcast) or `packet.failed.5` (its MAX_RETRANSMIT NAK), and no `unknown_routing_result` note came either (`docs/briefs/phase4c-firmware-notes.md` Q3 says one of the two always reaches the phone). Receipt delay was the bare debounce, 3.1 to 3.2 s. The phone's own texts did get `heard_on_mesh` on 2026-10-14 (27 times), so the outcome path works.
- **Knob check, 2026-10-16 08:41:** relaunch with `devicectl ... --console ... -- -ReceiptWantAck 1`, console to `console-r2c2.txt`, only the knob line read: `receipt knobs: wantAck=true`, no ignored-argument warning. Detaching the console ended the app; relaunched 08:41:41 the same way without `--console`. So the launch argument reaches `DeliveryConfig`.
- **Second attempt `r2c2` (08:43:22) stopped by me at 08:44 with the user's OK:** again started from the chat's `!` shell. Rerun as `r2c3` from the Terminal tab (`run_in_terminal`, 08:46:44), phone locked next to A, morning channel (2026-10-16).

#### `r2c3`, want_ack, 2026-10-16 08:46:44 to 08:58:45 (morning channel)

`run-tx.sh r2c3 12 60 600 "R2c wantack"` from the Terminal tab; phone launched 08:41:41 with `-ReceiptWantAck 1`, locked next to A. Phone log pulled 09:08:11 (`jewsy-r2c3/`), join `--since 2026-10-16T08:46:30 --until 2026-10-16T09:00:00` (output `r2c3/field_report.txt`).

- **B: 12 of 12 delivered, 12 on attempt 1, 12 within 30 s** (heard 2.8 to 6.2 s, delivered 5.5 to 10.1 s, median about 6.6 s). 12 attempts in all.
- **Receipt join: phone sent 12 envelopes, B heard 12, applied 12, never heard 0.** Receipt delay 3.1 to 5.7 s (median 3.3 s).
- **want_ack took effect this time:** every receipt logged `packet.handed_to_node` then `packet.heard_on_mesh` (12 of 12 Routing ACKs). So last night's partial `r2c` window (0 of 9 Routing results with the same launch command) remains unexplained; it is excluded from the pick.
- TX queue lowest 14 free, no `packet.failed`, no refusals, no probes. A's channel utilization (phone `nodeStats`) 7.3 to 18.4 %, median 11.4 % (last night's arms: medians 20.9 to 23.7 %). B 1.9 % before, 15.7 % after. A battery 75 %.
- Not comparable with last night's (a) and (b) on load; the fresh morning baseline decides.

### R2 arm (d), repeat after 8 s, 2026-10-16 09:11:09 to 09:23:10 (morning channel; chat 3)

`run-tx.sh r2d 12 60 600 "R2d repeat"` from the Terminal tab; phone launched 09:08:11 with `-ReceiptRepeatAfterMs 8000`, locked next to A. Phone log pulled 09:24:45 (`jewsy-r2d/`), join `--since 2026-10-16T09:10:50 --until 2026-10-16T09:24:00` (output `r2d/field_report.txt`).

- **B: 12 of 12 delivered, 12 on attempt 1, 12 within 30 s** (heard 2.5 to 13.1 s, median 3.7 s; delivered 5.9 to 16.6 s, median 11.5 s). 12 attempts in all.
- **Receipt join: phone sent 24 envelopes (12 first, 12 `isRepeat`), B heard 23, applied 23, never heard 1** (the repeat for text 12; its first receipt had already delivered it). **Knob took effect:** each repeat left 8.1 to 8.6 s after its first receipt (receipt delay from the text's arrival 3.1 to 3.3 s). Every text was delivered by its first receipt; no repeat was needed in this run.
- Per-text trace (B's clock vs the phone's): the phone handed each first receipt to A 4.3 to 6.1 s after B queued the text, but B heard it 7.5 to 16.6 s after queueing, so A held the first receipt 1.4 to 12 s before it went on the air. Repeats reached B about 1 s after the phone handed them over. Likely A's radio scheduling (its rebroadcast of B's text and the channel-access backoff come first); firmware behaviour, not a MeshKit bug. This is why delivered times run higher than in (c) despite the same first-attempt rate.
- TX queue lowest 13 free, no `packet.failed`, no refusals, no probes. A's channel utilization (phone `nodeStats`) 9.2 to 21.3 %, median 13.7 %. A battery 74 % to 73 %.
- Airtime: 12 text sends + 24 receipt envelopes = 36 transmissions (c: 24). A's `airUtilTx` (rolling 1 h) 2.32 to 2.92 % over the run (c: 2.78 to 2.73 %; a: 2.21 to 3.03 %; b: 3.10 to 3.89 %); the rolling hour also carries the previous arm's traffic, so the transmission count is the cleaner comparison.

### R2 arm (a) again, fresh morning baseline `r2a2`, 2026-10-16 09:33:15 to 09:45:16

`run-tx.sh r2a2 12 60 600 "R2a baseline"` from the Terminal tab; phone launched 09:24:47 with no knobs, locked next to A. Phone log pulled 09:51:07 (`jewsy-r2a2/`), join `--since 2026-10-16T09:33:00 --until 2026-10-16T09:46:00` (output `r2a2/field_report.txt`).

- **B: 12 of 12 delivered, 12 on attempt 1, 12 within 30 s** (heard 2.9 to 22.4 s; delivered 5.6 to 23.4 s, median about 9.8 s). 12 attempts.
- **Receipt join: phone sent 12 envelopes, B heard 12, applied 12, never heard 0.** Receipt delay 3.1 to 3.2 s (bare debounce); outcomes `packet.handed_to_node` only, as expected without want_ack.
- TX queue lowest 12 free, no `packet.failed`, no refusals, no probes. A's channel utilization (phone `nodeStats`) 8.5 to 25.0 %, median 21.4 % (busier than (c)'s 11.4 %). `airUtilTx` 2.68 to 3.17 %. 24 transmissions.

### R2 pick (user, 2026-10-16 about 10:00): arm (c), want_ack

| arm | when | A util median | attempt 1 | within 30 s | receipts heard / sent | transmissions |
| --- | --- | --- | --- | --- | --- | --- |
| (a) `r1` | 10-15 evening | 23.7 % | 7/12 | 8/12 | 14/14 | 32 |
| (b) jitter `r2b` | 10-15 evening | 20.9 % | 6/12 | 9/12 | 13/15 | 36 |
| (c) want_ack `r2c3` | 10-16 morning | 11.4 % | 12/12 | 12/12 | 12/12 | 24 |
| (d) repeat 8 s `r2d` | 10-16 morning | 13.7 % | 12/12 | 12/12 | 23/24 | 36 |
| (a) `r2a2` | 10-16 morning | 21.4 % | 12/12 | 12/12 | 12/12 | 24 |

- The morning arms tie on first-receipt rate (12/12); (a2) and (c) tie on airtime (24); (d) costs 12 extra envelopes. The rule leaves (a2) vs (c) to the user. Picked (c): the only arm with a radio-level recovery for a lost receipt (the firmware resends a broadcast up to 3 times when it hears no rebroadcast), at no extra airtime when nothing is lost, and every receipt gets a Routing outcome in the phone log.
- **Quiet channel caveat:** every morning arm ran at 11 to 21 % on A; none reached 4b's 20 to 60 % where about 2 of 3 receipts were lost. At festival load the trade is open: in a dense mesh some neighbour nearly always rebroadcasts, so the implicit ACK confirms only that the receipt left A's neighbourhood; on a congested channel the resends add airtime when it is scarcest and bypass the app's airtime governor (firmware-side). Bounded (3 resends of one batched envelope). UNVERIFIED under load; a busy-channel test is a separate initiative.
- Phone relaunched 09:51:22 with `-ReceiptWantAck 1`. The console knob check at 09:51:08 failed (devicectl: device locked), so the knob is confirmed from the R3 phone log's Routing outcomes instead.

### R3(a) F1 rerun, want_ack, 2026-10-16 10:07:52 to 10:34:13

`run-r3a.sh --receipt-want-ack` from the Terminal tab (phone relaunched 09:51:22 with `-ReceiptWantAck 1`, locked; want_ack confirmed by `heard_on_mesh` on the first receipt in a 10:08:26 pull). The launch died at about 10:16 after the three n=1 runs, while sleeping before n4r1 (its Terminal tab had gone; no Mac sleep or shutdown in `pmset -g log`; cause unknown). Remainder started 10:18:12 as `run-r3a-rest.sh` (n = 4, 8; same schedule) under `perl -MPOSIX -e 'fork and exit; setsid(); exec @ARGV'`, so it no longer depends on the tab; R3b to R5 start the same way. Also: B's port `/dev/cu.usbmodem11301` was missing for an instant at 10:14:51 (`nodes-before` of n1r3 failed with "No such file"); back within a minute, n1r3's send was unaffected. Phone log pulled 10:35:01 (`jewsy-r3a/`); join in `r3a-field_report.txt` plus a per-envelope join across the nine `packets.jsonl`.

| N | runs | delivered | within 30 s | attempt 1 | delivered after (s) |
| --- | --- | --- | --- | --- | --- |
| 1 | 3 | 3/3 | 3/3 | 3/3 | 6.1 to 7.5 |
| 4 | 3 | 12/12 | 12/12 | 11/12 | 6.2 to 21.6 |
| 8 | 3 | 24/24 | 24/24 | 23/24 | 4.7 to 17.0 |

- **F1 pass:** 4 of 4 within 30 s in 3 of 3 runs. 8-text runs: longest receipt hold 19.1 s (first-copy delay of the oldest entry), A's TX queue lowest 7 of 16 free, 0 refusals, 0 probes, so no hold over 30 s with a free slot and no refused receipt lost. (4b's F1(a) at 50 to 60 % load failed every 4- and 8-text run.)
- Phone: 39 texts received once each, 20 receipt envelopes (41 entries: 39 plus re-receipts for B's 2 retried copies), A's channel utilization 6.3 to 45.9 %, median 24.8 %.
- **want_ack under bursts (observation, not a MeshKit bug):** 12 envelopes got `heard_on_mesh` (4.3 to 44 s after sending), **8 got `packet.failed.5`** (33 to 41 s), all in the 4- and 8-text runs. Of the 8, B had heard and applied 6 (so A's 3 resends each were wasted airtime, about 18 transmissions) and never heard 2 (10:18:44 and 10:27:35; B's text retries recovered both within 30 s). Likely cause: B, busy sending a text every 2 s, does not rebroadcast the receipt in time, so A hears no implicit ACK. `DeliveryEngine` treats a receipt envelope's outcome as log-only, so no wrong state follows. Bears on the pick: under bursty load want_ack costs up to 3 extra transmissions per envelope whether or not the receipt arrived.

### R3(b) phone bursts, want_ack on B (`watch --receipt-want-ack`), 2026-10-16 (partial; chat 3)

`run-r3b-watch.sh 15 --receipt-want-ack` (detached, 11:05:37 to 11:21:37), then `run-r3b2-watch.sh 12 --receipt-want-ack` (copy writing to `r3b2/`, 11:31:08 to 11:43:08). Jewsy unlocked in the chat, plugged in. Phone log pulled 11:31:48 (`jewsy-r3b/`); per-text states from the phone's `outbound` lines.

- Burst 1 (11:19:58 to 11:20:07): **4 of 4 delivered, 6.0 to 10.5 s**. Burst 3 (11:31:17 to 11:31:32): **4 of 4 delivered, 6.5 to 12.9 s**. User saw two ticks on both.
- Burst 2 (11:26:26 to 11:26:35) went out while no `watch` ran on B (the first watch had ended 11:21:37; my gap): `heardOnMesh` 2.7 to 15.4 s, no receipt (one tick). Not a clean run; it doubles as a check that the phone's retries deliver once B listens again (open).
- Burst 4 (11:33:02 to 11:33:09, chat 4; `r3b2` ended 11:43:56, phone log pulled 11:45 as `jewsy-r3b2/`): **4 of 4 delivered, 6.2 to 10.9 s**, all on attempt 1. B received the 4 texts 0.9 to 1.8 s after the phone queued them and sent 2 receipt envelopes (3 + 1 entries) with want_ack.
- **R3b verdict: PASS.** Bursts 1, 3 and 4 (B listening): 12 of 12 delivered within 13 s, all on attempt 1, so 4 of 4 within 30 s in 3 of 3 runs. A's channel utilization (phone `nodeStats`) 10.3 to 41.3 %, median 23.0 % over 11:19 to 11:45.
- **Burst 2 after B listened again:** the phone had tried each text 4 times (+0, about +20, +60, +150 s) while no watch ran, all `heardOnMesh` (A rebroadcast, no receipt). Text 4 got a 5th attempt at 11:33:55 (+440 s): B received it at 11:33:56 and the phone shows it **delivered** at 11:34:07 (+452 s). Texts 1 to 3 ended `failed` with `delivery.no_receipt` at attempt 4, at 11:34:45, 11:35:04 and 11:35:32, the times their 5th attempts were due. Reading: the airtime governor had raised the level (A's smoothed utilization above 25 %; samples 35.7 to 41.3 % around 11:29 to 11:34), and the raised level caps a text at 4 attempts (`AirtimePolicy.raisedMaxAttempts`, decision B13), so records that had used 4 attempts got their verdict instead of a 5th try; text 4's 5th try came just before the raise. B never received texts 1 to 3, so this is not a B5 case (B5 is about texts the receiver logged). As designed, not a MeshKit bug. Gap: the phone log does not record airtime level changes, so the raise time is inferred, not seen.

Decision (user, 2026-10-16 about 11:46): keep want_ack for R4 and R5 despite R3a's `failed.5` resends ("1 yes keep want_ack"); the burst cost is recorded for 4c-3's default decision.

### R4 F2 rerun, want_ack, phone locked (chat 4)

`run-tx.sh r4 12 300 600 "R4 locked" --receipt-want-ack`, started detached 11:47:37 (perl `setsid`, from Terminal tab c1); phone launch 09:51:22 with `-ReceiptWantAck 1` kept, Jewsy locked next to A from about 11:46.
Run 11:47:37 to 12:43:38 (`send exit 0`); phone log pulled 12:45 with the phone still locked (`jewsy-r4/`), `rdelay.py` over 11:47 to 12:44.

- **B: 12 of 12 delivered, all on attempt 1**, 5.7 to 10.2 s after queueing (median about 7 s). B logged 12 `receiptsReceived` and heard 12 crew-port packets from A.
- **Phone, locked:** the app went to `background` at 11:47:21 (Natan locked the phone) and logged no other scene change until the pull. It received each of the 12 texts once and sent 12 receipt envelopes, one entry each, 3.1 to 3.3 s after the text arrived (the bare debounce). Every envelope logged `packet.handed_to_node` then `packet.heard_on_mesh`: 12 of 12 Routing ACKs, 0 `failed.5`, 0 repeats.
- TX queue lowest 13 free, no `packet.failed`, no refusals, no probes. A's channel utilization (phone `nodeStats`) 4.0 to 27.0 %, median 13.6 %. 24 transmissions (12 texts + 12 receipts).
- **F2 verdict: PASS** (12 of 12 delivered on B; each received and receipted while the phone was locked). In 4b's F2 (cut short after 8 texts) 2 texts ended `failed: no receipt` although the phone had receipted them. This run had a quieter channel.

### R5 B10 repeat, force-quit, 2026-10-16 12:51 to 13:03 (chat 4)

Natan force-quit the app (said "12:51"; the phone log's last `scenePhase` before the launch is `background` at 12:51:33.47, taken as the kill). `run-r5.sh` started detached at 12:52:03 (its t0), so B's texts went out at 12:53:03, 12:55:03 and 12:58:04: kill +1.5, +3.5 and +6.5 min. Relaunch by `devicectl ... --terminate-existing ... -- -ReceiptWantAck 1` at 13:02:19 (phone unlocked); the app logged `appLaunch` 13:02:37.83 (kill +11.1 min). Phone log pulled 13:04 (`jewsy-r5/`).

| text | B sent | B attempts before relaunch | phone received | phone receipt (envelope) | on B |
| --- | --- | --- | --- | --- | --- |
| +1.5 min | 12:53:03 | 3 (all `heardOnMesh`) | 13:02:43.3 | 13:02:47.7 (2 entries, with +3.5), `heard_on_mesh` 13:02:53 | receipt heard 13:02:50 by the `r5-t6` process |
| +3.5 min | 12:55:04 | 3 | 13:02:44.1 | same envelope | same |
| +6.5 min | 12:58:04 | 4, 5th at 13:02:55 | 13:02:59.2 | 13:03:02.5 (1 entry), `heard_on_mesh` 13:03:07 | **delivered 13:03:03.5, attempt 5** |

- After the relaunch: `ready` 13:02:42.7 (4.9 s after `appLaunch`); the node handed over the two texts it had held, 0.6 and 1.4 s after `ready`, each once (hops 0); the third came on B's 5th attempt. The first envelope out was 5 read markers (the app was in the foreground on an unlocked phone). Every envelope got `packet.heard_on_mesh` (want_ack).
- **B10 verdict: PASS, 3 of 3 texts reached the phone after the relaunch and were receipted; none lost.** The first two were held by node A through the 11-minute force-quit. Procedure gap: `run-r5.sh` gives the +1 and +3 runs only 90 and 150 s of wait, so their meshctl processes had exited (`not delivered within 90s/150s (state: heardOnMesh)`) before the relaunch, and the receipt for them was heard by the still-running `r5-t6` process (`receiptsReceived` 2 entries at 13:02:50), which does not own those records. So "delivered" for those two is shown on the air, not in a sender's state. A real sender (the app, or one long `watch`) would mark them delivered. Fix for a future run: one sender process for all three texts, or every wait past the relaunch.
- B10 is now "a text lost once in three force-quit runs" (4b: the first run lost one, its 12:07 repeat lost none; R5: 0 of 3 lost). Cause still unknown, so the festy hand-over line 5 stands.

### 4c bench verdicts (plan section 6 pass criteria; chat 4, 2026-10-16 13:10)

| criterion | verdict | evidence |
| --- | --- | --- |
| F1 | **PASS** | R3a: 4 of 4 within 30 s in 3 of 3 runs (N=8 24/24; longest receipt hold 19.1 s, A's queue lowest 7 free, 0 refused). R3b: phone bursts 4 of 4 within 13 s in 3 of 3 runs. A's utilization median 24.8 % (R3a), 23.0 % (R3b), peaks 41 to 46 %. |
| F2 | **PASS** | R4: 12 of 12 delivered on B, all attempt 1; each received and receipted on the locked phone. A median 13.6 %. |
| B5 | **PASS** | No `failed` state in any B `send.jsonl` (R1 to R5). The phone's 3 `delivery.no_receipt` (R3b burst 2) were texts B never received. |
| B1 | **not exercised** | The phone's TX queue never reached `free 0` (lowest 7, R3a), so the probe was never due; 0 probe notes. Stays covered by the 4c tests only. |
| B10 | **PASS (one run)** | R5: 3 of 3 texts sent during the force-quit delivered after the relaunch. |
| R2 pick | (c) want_ack | user, about 10:00; kept for R4 and R5 (user, about 11:46). |

- Caveat for every verdict: the channel ran at 4 to 46 % on A (medians 11 to 25 %), quieter than 4b's 20 to 60 %. want_ack's burst cost (R3a: 8 of 20 envelopes `failed.5`, 6 of them wasted resends) and its behaviour under festival load stay open for 4c-3's default decision and a separate busy-channel test.
- No B15+ findings: nothing seen in R1 to R5 is a MeshKit bug. Diagnostic gaps only: the phone log does not record airtime level changes (R3b burst 2), and `run-r5.sh` lets the +1 and +3 senders exit before the relaunch (R5).
