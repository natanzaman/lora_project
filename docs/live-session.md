# Live session: BLE, NodeConfig and payload limits on real nodes

Owner: the live-session chat (2026-10-07). First run of MeshKit's BLE transport, `NodeConfig` (spec section 13) and the Phase 2c payload limits against real nodes. Every item is **VERIFIED** (observed here, evidence given) or **UNVERIFIED** (with the reason). Raw logs stay in `lora_hw_private/live/` (outside the repo); only redacted captures are committed (`Tests/Fixtures/real/ble-*`).

Nodes: two Seeed T1000-E, firmware 2.7.26.54e0d8d, A = `!f1b1cefe` (FSTA), B = `!0a655e95` (FSTB); see `docs/hardware.md` step 1. Throwaway crew `fm24e06ac2` (`lora_hw_private/test-crew.invite`), PIN file `lora_hw_private/ble-pin.txt` (mode 600). Tools: `meshctl` built from commit `0c1a69f` (Step 0), meshtastic Python library 2.7.11 (`~/.venvs/meshtastic`) through `lora_hw_private/live/live_tool.py` (prints lengths only for keys and PSKs).

Rules for this session (user): ask before every connection and every write to a node; never touch any node but A and B; nothing on USB data during BLE items (the T1000-E switches BLE off for a serial client); **no SOS text is ever transmitted** (adding and removing the SOS channel is tested without sending a text).

## Plan (order chosen to minimise cable swaps)

| Block | Cable | Items |
| --- | --- | --- |
| 1 | A on USB data | identify A, factory reset, 1, 2 (N14 `reboot_count`), 3, 4, 5, 6 (channel add/remove only), 8, 9, 12 (refusals), 13 (and the N11 gate), 14 and N14, N13, 15 (A). **Done, except the finding below** |
| 2 | A on USB data, B powered on nearby | 11 (160-byte texts A to B, broadcast and direct; 161 refused; 232 refused locally) |
| 3 | A and B power only, over BLE | BLE scan, pairing and the macOS dialog, handshake, `--wait-ack`, 10-minute watch (item 10, A's own position echo), power cycle and reconnect, out of range and back, `record` to `Tests/Fixtures/real/ble-*`, 7 (configure-node over BLE), SOS channel add/remove over BLE (no text), 12 (pairing with the PIN file), 15 (B), write limits, deadlines (M7) |

## Results

USB block (node A, serial) and BLE block (A and B, macOS 14 Terminal.app). "Evidence" is in `lora_hw_private/live/` (raw logs, outside the repo) and `Tests/Fixtures/real/ble-handshake-and-traffic/`.

| # | Item | Result | Status |
| --- | --- | --- | --- |
| 1 | check-only on a factory node | 11 differences (`channel[0].name/psk/position_precision`, `lora.region/channel_num`, `position.position_broadcast_secs/broadcast_smart_minimum_distance`, `bluetooth.fixed_pin`, `telemetry.device_update_interval`, `owner.*`), nothing written. `tools/configure-node.sh --check-only` lists the same 11 | VERIFIED |
| 2 | configure-node over USB, readback, one reboot | From region UNSET (the app's first-run path): exit 0, `configured: true`, 8 writes (`set_channel 0`, `begin_edit_settings`, `set_config lora/position/bluetooth`, `set_module_config telemetry`, `set_owner`, `commit_edit_settings`), 15.8 s including reboot and reconnect. No session passkey needed. Keys generated once the region was set (32/32 bytes). The script then reports "already configured" (27 ok) | VERIFIED |
| 3 | second run writes nothing | `configured: true`, `written: []`, no reboot | VERIFIED |
| 4 | `position_broadcast_secs` 600 | 600 after the run (channels before config, no coercion even from UNSET) | VERIFIED |
| 5 | extra channel at index 2 removed | check-only reported `channel[2].role`; configure-node wrote `set_channel 2 DISABLED` in 0.69 s, no reboot; next run clean | VERIFIED |
| 6 | SOS channel add/remove | USB: add 0.20 to 0.21 s, remove 0.41 to 0.43 s (3 runs), `QueueStatus` res 0, no reboot. BLE (Python library): both writes ran without error and A had no extra channel afterwards (meshctl check-only); timing not measured (the library's QueueStatus hook saw nothing over BLE). **No SOS text was sent** (user rule): `meshctl sos` and the text on LongFast are not run | channel add/remove VERIFIED; `meshctl sos` and the text UNVERIFIED |
| 7 | configure-node over BLE | check-only over BLE: `configured: true`, about 5 s. Two real transactions over BLE (owner `FSTA2`/`FA2`, then restored to `FSTA`): each `begin_edit_settings`, `set_owner`, `commit_edit_settings`, `remaining: []`, 31 s and 34 s wall time for connect, commit, reboot, reconnect and readback. The private key arrives over BLE (security section, `private_key` 32 bytes, zeroed by the capture redaction; public key 32). Exact time from the commit to the link drop was not logged | VERIFIED (drop timing UNVERIFIED) |
| 8 | interrupted SOS recovered | Leftover enabled channel 1 (private test channel, made with the Python library): check-only reported `channel[1].role`, configure-node removed it. The Ctrl-C of `meshctl sos` itself was not run (it transmits) | recovery VERIFIED; the interrupt UNVERIFIED |
| 9 | direct send refused with an extra channel | `send-text --to !0a655e95` (plain) with channel 1 enabled: `error: could not send: extraChannelEnabled`, exit 1, nothing sent | VERIFIED |
| 10 | own position echo | A's own `POSITION_APP` broadcast reached the client with `fromMe: true` (09:49:20, channel 0, 600 s timer after the reboot). A's device telemetry (battery) echoed the same way | VERIFIED |
| 11 | payload limits | 160-byte ASCII crew text A to B over BLE: delivered in 47 s (one retry at 20 s; B decoded it 2.5 s after A queued it, the receipt came back late). 160-byte text of 54 characters (`€` x 53 + `x`): delivered in 28 s, decoded as 54 characters. Refused before sending: 161-byte crew text (`invalidBody`, exit 2), 232-byte plain broadcast (231 limit), 220-byte plain direct (219 limit). A 231-byte plain broadcast was handed to the node, acked in 5 s and received by B (231 bytes, 0 hops). Direct 219-byte text and a 4-byte direct text A to B both failed with `NO_CHANNEL`: B could not decode them after A's factory reset (finding F4). A crew text is always a broadcast, so "direct crew text" does not exist | broadcast 160/231 VERIFIED; direct text over BLE UNVERIFIED (F4) |
| 12 | PIN rules, pairing | Local: no PIN file, 123456, `012345`, 5 digits refused (exit 2); `--dev-keep-node-pin` warns and runs; the PIN is in no log. Pairing with the PIN from the file worked on A and on B (one macOS dialog, about 10 s including typing) once each node had been rebooted after its last USB session (finding F5) | VERIFIED |
| 13 | check-only with another crew; N11 gate | Second throwaway crew `fm2bf661da`: check-only reports exactly `channel[0].name` and `channel[0].psk`, writes nothing. **N11 live:** `send-text --crew-file <other crew>` refused up front (exit 1, nothing sent); `watch --crew-file <other crew>` warned that receipts are held | VERIFIED |
| 14 | discard reboot | **Firmware mechanism VERIFIED** (Python library): a transaction holds its settings in RAM (a new connection read 900 s while the saved value is 1800 s), `reboot_seconds` 2 without a commit discards them, uptime shows the reboot. **meshctl's own path: defect F1** (below), fixed. **Re-run on A over USB with the fixed tree** (a Cursor/Grok session, same pty proxy, cut right after `begin_edit_settings`): a reboot written into the dead port was not counted as confirmed (no false report); after the port came back the reboot was the first admin write; when meshctl could see the new handshake it reported `confirmed`; A kept its saved configuration (owner `FSTA`, check-only clean). Run 1 (proxy died when USB vanished): meshctl repeated to the 90 s deadline and reported delivered, restart not seen (the node had restarted). A second reboot landing as the port returned restarted A once more (harmless, per spec). The pty proxy is a harness, not a real cable pull | VERIFIED (dead-link case and confirmed case) with the pre-review fix; the later review fixes (cancel holes) are tested with fakes only |
| 15 | telemetry | Both nodes' check-only matches (1800 s). On air: B's device telemetry reached A (RSSI -20, SNR 12, 0 hops, decoded on the crew channel); A's own telemetry went out at 09:43 and 09:48 (echoed to the client) | VERIFIED |
| N13 | QueueStatus for `TOO_LARGE` | 232-byte `PRIVATE_APP` broadcast through the Python library: `QueueStatus` `res` 7 with `mesh_packet_id` = the packet id, then `ROUTING_APP` `TOO_LARGE` from our own node; nothing on air. (Not `meshctl watch --json`: the serial port has one client at a time) | VERIFIED |
| N14 | `reboot_count` | Always 0 (before and after factory reset, commit reboot, discard reboots; `meshctl nodes` shows `rebootCount` 0). It cannot confirm a reboot on 2.7.26 | VERIFIED (no signal) |
| N15 | discard reboot pending across runs | After the failed run (F1) A still held an open transaction: a channel written afterwards was visible in RAM and lost at the next reboot | VERIFIED (hazard) |
| BLE scan | `ble-scan` lists nodes | Found `FSTB_5e95` (-43 dBm) and `FSTA_cefe` (-45 dBm); A is not visible while a USB serial client is attached | VERIFIED |
| BLE handshake | connect, pair, drain | 68 messages in about 2 s (my_info, 2 node_info, 8 channels, 10 configs, 16 module configs, complete), then live traffic. Max write with response 512, without response 244, ATT MTU 247 | VERIFIED |
| BLE send | `send-text --wait-ack` | Plain 8-byte text: `handedToNode` 5 s after connect, `heardOnMesh` 5 s later | VERIFIED |
| BLE watch | 25 minutes | Stable; A's position and telemetry echoes; B's position, NodeInfo and telemetry heard over the air | VERIFIED |
| BLE reconnect | node power cycle | Link lost at 09:44:13, `ready` again 26 s later, no dialog | VERIFIED |
| BLE range | out of range (foil, 2 min) | Link timeouts 09:45:01 to 09:45:25, five connect attempts (20 s timeout each, backoff up to about 30 s), `ready` 3 s after the foil came off, 174 s outage | VERIFIED |
| M7 | deadlines for a first pairing | First pairing with the dialog open: about 10 s from connect to handshake; the 20/60/90 s deadlines were never close | VERIFIED |
| Phase 1b assumptions | drain rule, FromNum reboot rule, write-with-response | Drain until empty and coalesced reads worked (68 messages); write-with-response worked at all sizes used (up to 231-byte payloads); the FromNum "lower value means reboot" rule did not fire (every restart showed as a link loss); the dialog blocks the connect while open, once the node is in a good state | drain/write VERIFIED; FromNum rule UNVERIFIED |

## Finding F1 (decided: fix (a)+(c), implemented and tested with fakes): meshctl's discard-reboot confirmation can be wrong (N14, reproduced live)

Spec 13.4 says a client that failed inside the transaction sends `reboot_seconds` 2 and reports the reboot as confirmed when "the link went down and a new handshake completed". On a real node:

1. A pty proxy (`lora_hw_private/live/pty_proxy.py`, a harness, not a real cable pull) forwarded `meshctl configure-node --owner FSTX` to A and cut the link right after `begin_edit_settings`.
2. meshctl got no `QueueStatus` for the begin (10 s), sent the discard reboot, and the frame was written to a link whose real port was closed (the proxy logged `write_to_node_failed`), so **the node never received it**. meshctl then reconnected, completed a new handshake and printed: "begin_edit_settings failed inside the configuration transaction ... nothing was committed. The node rebooted and dropped the half-written settings".
3. A had **not** rebooted (uptime continuous) and still held the open transaction: a channel written afterwards was visible in RAM and disappeared at the next reboot. I cleaned it up with a reboot.

So the report was wrong, and a later write on that node would not have been saved (N15, observed). Two weaker facts: a first, earlier run in which the cut came after the commit left A with the new owner `FSTX` and meshctl reported "commit_edit_settings was sent but not confirmed ... check-only" (correct, per spec); I restored `FSTA`. And the harness keeps meshctl's side of the pty open, so meshctl saw a missing `QueueStatus`, not a clean disconnect; a real cable pull is the clean-disconnect case the spec describes (the reboot is then written after the reconnect). The defective case is a link that looks open but is dead, which is also what a stalled BLE link looks like.

Options (spec change, so your decision):
- (a) Require the reboot's own `QueueStatus` (res 0) before counting it as sent; if it is missing, send the discard reboot again after the next handshake, and only call it confirmed when a reboot sent on a live link was acknowledged and the link then went down and came back.
- (b) Always send one more discard reboot after any reconnect that follows a failed transaction (idempotent and cheap: the node reboots once more).
- (c) Report honestly that the reboot is **unconfirmed** whenever its `QueueStatus` was not seen, and tell the user to power cycle (what meshctl already does for the commit).

Decision (user): (a) plus (c). Spec 13.4 rewritten; implemented in `NodeConfigExecutor`; exit-review fixes: the connect guard after an abandoned discard (every handshake of the pending window), the deadline, node-pinned send, and, from the second review, cancellation (a reboot waiting for the write lock, a cancelled apply). Re-run on hardware: see item 14. Open: N24 to N30 in `decisions.md`.

## Log

- 08:45 A identified on USB (serial `118ED6F073A44FEF`, `/dev/cu.usbmodem101`): crew-only from Phase 0, `reboot_count` 0.
- 08:46 factory reset of A (user approved): region UNSET, default channel, keys empty, PIN default.
- 08:47 to 08:49 items 1 to 4 (above); `tools/configure-node.sh --check-only` agrees with meshctl at every step.
- 08:49 to 08:52 SOS add/remove x3, item 5, items 8 and 9, item 12 local half, item 13.
- 08:50 discard mechanism (Python library), N14.
- 08:53 to 08:59 three runs through the proxy (F1); A cleaned with a reboot at about 09:00; owner restored to `FSTA`.
- 09:01 N13. Final check of A: `configured: true`, one channel (0, `fm24e06ac2`), `FSTA`.

## Findings F4 and F5

- **F4:** after a node's factory reset (new key pair), the peer holds the old public key and cannot decode PKI direct texts (`NO_CHANNEL` NAK 2 to 5 s after hand-off; local refusals take under 0.3 s). Position requests and broadcasts are not affected.
- **F5:** the T1000-E refuses BLE pairing after any USB serial client until it reboots (firmware source and macOS log; details in the field notes). My first guess, that meshctl failed too fast, was wrong and is withdrawn.

## Field notes for setting up nodes (read before the next session)

Order of work
1. Do every USB step first, over USB serial. **A USB serial client makes the T1000-E refuse all BLE pairing until it reboots** (firmware 2.7.26 source, `NRF52Bluetooth.cpp`: `shutdown()` installs `onUnwantedPairing`, `resumeAdvertising()` never restores the real handler, only boot does). Symptom: the node still advertises and connects, then drops the link about 60 ms after macOS receives the "Passkey Entry" request ("Encryption is insufficient", macOS error 719, your PIN entry later fails with 122). Looks like a client or PIN problem; it is neither.
2. So: finish the serial work, send `reboot_seconds` 2 as the last serial command, wait about 20 s, **unplug**, then use BLE. Never open the serial port again before the BLE work is done (even a read-only `info`).
3. The same applies to a node that was used over USB hours ago and not rebooted since (B was in this state).

Pairing on macOS
- Needs the node unplugged and rebooted (above). Then one `meshctl nodes --ble <id>` shows the macOS dialog, you type the PIN from the file, and the call completes (about 10 s including typing). The bond survives node power cycles and reboots; no dialog afterwards.
- Do not retry in a loop and do not stop the client while the dialog is open: each attempt restarts pairing and re-opens the dialog.
- `meshctl` started from the Claude desktop app is killed by macOS (SIGABRT, TCC: the parent app has no Bluetooth usage string; meshctl prints nothing). Run it from Terminal.app (first run asks for Bluetooth permission: click Allow before the connection attempt, or that attempt fails).
- The macOS Bluetooth log (`/usr/bin/log show --predicate 'process == "bluetoothd"'`; plain `log` is a zsh builtin) prints the passkey in clear text. Mask it before copying anything.
- Chrome and the Meshtastic web client behave the same (same cause); they are not a workaround.

Things that differ from earlier assumptions
- `MyNodeInfo.reboot_count` is always 0 on 2.7.26 (factory reset, commit reboot, discard reboot). Not a reboot signal. The uptime in the NodeDB device metrics works as a check but is up to a minute stale.
- `configure-node` from a factory node with region UNSET works (15.8 s, 8 writes, keys generated, `position_broadcast_secs` stays 600). The factory reset left `device_telemetry_enabled` true (Phase 0 saw false); the interval was "never".
- The private key and public key (32 bytes each) arrive over BLE in the config dump; meshctl's capture redaction zeroes the private key (length kept).
- Real BLE limits (T1000-E to macOS): max write with response 512, without response 244, ATT MTU 247. Connect, pair and full handshake: 1 to 3 s once paired. `configure-node --check-only` over BLE: about 5 s.
- Node power cycle: the link drops and `watch` reconnects by itself in 26 s (22 s of that is the node booting). Out of range (foil, 2 min): link lost with "connection timed out", retries every 20 s timeout plus backoff up to about 30 s, back 3 s after the node returned. No dialog.
- Over the air with about 40 strangers in range: a 160-byte crew text reaches B in 2.5 to 14 s, its receipt took 11 to 40 s to come back; both sends were delivered after one retry. A 231-byte plain broadcast and its mesh ack: 5 s. Plan for tens of seconds, not seconds.
- A's own telemetry and position broadcasts are echoed to the client (`fromMe`); a friend's position broadcast arrived over BLE with RSSI -18, SNR 11.
- A serial port has one client at a time; so does one BLE node. Two nodes can be used at once (A on serial or BLE, B on BLE).
- A factory reset gives the node a new key pair. The other node keeps the old public key, so direct (PKI) texts to the reset node may fail until the keys are exchanged again (see the open item below).

Tools used (all outside the repo, `lora_hw_private/live/`): `live_tool.py` (Python library: `info`, `sos-add-remove`, `add-private N`, `tx-open`, `reboot-now`, `n13`, `pos-request`), `pty_proxy.py` (simulated cable pull), `ble_pair_probe.py`, `term_run.sh` (runs a command in Terminal.app and returns its log; closes its own window).

## State of the nodes (paused 2026-10-07, after the BLE block)

- **A** (`!f1b1cefe`): configured by `meshctl configure-node` (the app's NodeConfig), exactly the plan of spec 13.3: crew channel `fm24e06ac2` at index 0 (derived PSK, precision 32), nothing else enabled; role CLIENT, rebroadcast ALL, region US, LONG_FAST, hop limit 3, `channel_num` 20; GPS enabled, broadcast 600 s, smart on, minimum distance 25 m, GPS update 120 s; BLE FIXED_PIN with the PIN from `ble-pin.txt`; environment telemetry off, device telemetry on every 1800 s; owner `FSTA`/`FSTA`. Not set by us: `tx_power` (30), `node_info_broadcast_secs` (10800). After the Grok hardware re-run (USB, serial client attached across a reboot) A refuses BLE pairing until it has booted once with the cable out: the user was told to unplug, power off, power on and leave it unplugged through boot (to be confirmed with one BLE check-only). Configuration after the re-run: owner `FSTA`/`FSTA`, check-only clean over USB.
- **B** (`!0a655e95`): configured, paired with this Mac, powered on, unplugged, BLE-clean.
- Nothing is connected to either node. Do not plug in USB serial on A or B before the BLE work is done: a serial client makes the node refuse BLE pairing until it is rebooted (field notes).

## Pause point: what is left (resume here)

1. F1 fix (a)+(c): DONE in the working tree, uncommitted (`Sources/MeshKit/NodeConfig/*`, `Session.swift`, `CLIConfigureNodeCommand.swift`, new tests `NodeConfigDiscardTests`, `CLIConfigureNodeDiscardTests`, `SessionNodePinnedSendTests`). Implementer: 904 tests, 0 failures, 0 warnings. Orchestrator ran `tools/check.sh`: ALL CHECKS PASSED (build 0 warnings, tests x3, iOS build, 704 Python vector cases, 214 Python tests, secret scan 0 findings, festy_app clean). Gap: the node-pinned reboot send has Session-level tests only; no executor-level fail-before test (not reproducible deterministically).
2. Reviewer re-check of the fix (reviewer finding 1 was contract-breaking): NOT done. Either `meshkit-code-reviewer` or Grok in Cursor (read-only prompt given to the user).
3. Optional hardware re-run of the discard test through `pty_proxy.py` on A over USB; afterwards reboot A with no serial client and unplug it.
4. `plan.md`: status row and Progress log entry; then `tools/check_secrets.py`, explicit `git add`, commit, HANDOFF REPORT.
Uncommitted and not yet committed: spec 13.4 rewrite, `decisions.md` (N24–N29, F3, F4), this file, the staged fixture `Tests/Fixtures/real/ble-handshake-and-traffic/`.
