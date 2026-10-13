# Phase 4 field tests

The Phase 4 test matrix with pass criteria (plan.md "Phase 4"). Written 2026-10-13. Nothing here has been run; every row is **UNVERIFIED** until its session record says otherwise. Pass thresholds marked *proposed* are the orchestrator's starting numbers, accepted by the user on 2026-10-13 (P4-3); a session may still change one, and says so in its record.

Standing rules: `docs/hardware.md` (raw output to `lora_hw_private/`, never print or screenshot an invite, PIN or key, ask before every connection to a real device, never confirm the SOS sheet). Phone logs are pulled from the app's Logs section (Share) and analysed with `tools/field_report.py` (Phase 4a).

## Setup

- **Nodes:** A `!f1b1cefe` (T1000-E, paired to Jewsy, iPhone 16 Pro), B `!0a655e95` (T1000-E, paired to the iPhone 13, or on the Mac over USB for bench runs), R `!5c276bfd` (T-Echo Plus, relay; not yet paired to a phone over BLE).
- **Solo outdoor layout:** B plus the iPhone 13 parked at a fixed point (about 1.5 m up, app running, phone locked); the user walks with Jewsy plus A. R goes on its tripod between the two for multi-hop.
- **Intervals under test:** the configured ones (A: smart position, 600 s timer, about 25 m; B: 120 s since 2026-10-13; device telemetry 1800 s). A run that changes them says so.
- **Measurement sources:** the phone's JSONL log (delivery states with timestamps, hops/SNR/RSSI on incoming packets, node stats, TX queue, phone battery, node-to-phone distance in field-test mode; 4a adds the missing ones), `meshctl watch --json` on a Mac-attached node, and the user's notes (distance, place, weather, how the node was worn).

## Matrix

| ID | Test | Where | Procedure | Pass criterion | Session |
| --- | --- | --- | --- | --- | --- |
| F1 | **N50 burst** | bench | B on the Mac over USB (`meshctl watch --json` running), A plus Jewsy across the house. (a) `meshctl send-text --crew-file <crew> --count N --every 2` for N = 1, 4, 8, 3 runs each, 3 min apart; (b) the same 4-text burst typed on the phone to the crew, 3 runs. | Measurement first, no pass/fail (user decision P4-2). Report per run: heard and delivered latency per text, app retries, `MAX_RETRANSMIT` count, B's lowest TX-queue free, channel utilization and airUtilTx before and after. The later fix must pass: a 4-text burst delivers all 4 within 30 s in 3 of 3 runs (*proposed*). | 4b |
| F2 | **Phone locked 60 min** | bench | Jewsy plus A, phone locked in another room, app in the background. B on the Mac sends a crew text every 5 min (12 texts). | 12 of 12 texts reach "delivered" on the Mac; the phone's log shows each received and a receipt sent while locked; B's position on the phone is no older than 2 broadcast intervals when unlocked (*proposed*). | 4b |
| F3 | **App killed or phone off** | bench | Jewsy force-quit, then switched off. From B: a position request to A, and a text. | A answers the position request within 10 s with the app killed and with the phone off; the text is delivered (ticks) within 60 s of reopening the app (*proposed*). | 4b |
| F4 | **Node battery, full day** | bench + day bag | A, B (and R) fully charged, on battery at the configured intervals, no USB. Battery comes from the device telemetry in the phone log (node stats) plus `meshctl nodes` at the start and end. | Report %/h per node. T1000-E projects at least 24 h at the configured intervals (*proposed*; the 2026-10-07 indoor estimate was about 1.5 %/h). | 4b (starts), runs on its own |
| F5 | **Phone battery, 4 h** | normal day | Run 1: Jewsy paired to A, phone in the pocket, app in the background. Run 2: no node (phone-GPS mode), same use. Phone battery is sampled into the log. | Node mode uses less phone battery per hour than phone-GPS mode (*proposed*: at least 20 % less). | any day after 4a |
| F6 | **Range, open ground** | outdoor | Solo layout. Stop at about 100, 250, 500, 1000, 1500, 2000 m (then further while texts still arrive). At each stop: 5 crew texts 20 s apart from Jewsy, one ping (30 s gate). Note line of sight, height, terrain. | Report the delivery rate, heard and delivered latency, SNR and RSSI per distance. "Range" is the farthest stop with at least 4 of 5 delivered. Useful for the prototype at 1 km or more line of sight (*proposed*). | 4d |
| F7 | **Delivery rate and latency** | outdoor | Folded into F6 (same stops) and F9. | At stops inside the range: at least 95 % delivered, median time to delivered under 15 s (*proposed*). | 4d |
| F8 | **Reconnect after the node goes out of BLE range** | outdoor or house | Leave A on a table, walk Jewsy out of Bluetooth range (about 30 m or more, until the app shows the link down), queue 2 texts, walk back. | The app reconnects within 30 s of being back in range with no user action, and both queued texts go out and are delivered (*proposed*). | 4b or 4d |
| F9 | **Multi-hop through R** | outdoor | From F6, pick a spot where A and B cannot hear each other (5 of 5 texts fail). Put R on its tripod between them, as high as possible. 5 texts each way, one ping; then R off, 5 texts (control). | With R on: at least 4 of 5 delivered each way, incoming packets show 1 hop (hops away from the log); with R off: the control fails, which proves the hop. | 4d |
| F10 | **Crowd** | event | F6 and F7 in a crowd, at the next festival or busy park. Note crowd density. | Report against F6/F7; no separate threshold. | when an event is available |
| F11 | **Position accuracy** | outdoor | Field-test mode on (phone GPS runs next to the node; P4-1). Open sky 10 min standing, 10 min walking; then node on a lanyard and in a pocket, 10 min each. The phone app must stay in the foreground ("when in use" location only). | Report the node-to-phone distance (median and 95th percentile) per placement, with the phone's own accuracy next to it. No coordinates are stored. | 4d |
| F12 | **T1000-E vs T-Echo Plus (and X1 later)** | outdoor + bench | R paired to a phone over BLE (first BLE use of R: ask first), then F4, F6 and F11 on R. | Report side by side with A/B. X1 when it exists (plan.md "Swap in the X1 later"). | 4e |
| F13 | **Text sent while the recipient's phone is off its node** | bench | iPhone 13 Bluetooth off (B on battery, no client), Jewsy sends 1, then 5 texts; turn the iPhone 13's Bluetooth back on. | All texts reach "heard" while the phone is away; all reach "delivered" within 60 s of the iPhone 13 reconnecting (*proposed*). Count what the node held. | 4b |

## Session order (user decision P4-3: bench first, then outdoor)

1. **4a (software):** the instrumentation batch, `docs/briefs/phase4a-field-instrumentation.md`. Two chats: build, then exit review.
2. **4b (bench, with the user):** F1, F2, F3, F8 (house version), F13; start F4. Pull the logs, run `tools/field_report.py`, write `docs/phase4-bench-session.md`. Decide the N50 fix from the F1 numbers.
3. **4c (software, if F1 shows a fix is needed):** the N50 fix batch, then F1 again.
4. **4d (outdoor, with the user):** F6, F7, F9, F11, F8 if not done. Session record `docs/phase4-outdoor-session.md`.
5. **4e:** R over BLE and F12; F5 and F10 whenever a day or an event allows.

Phase 4 is done when F1 to F9, F11 and F13 have a result (pass, fail with a finding, or a decided limit) and F12 has R's numbers; F10 and the X1 may stay open.
