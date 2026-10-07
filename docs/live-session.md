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

| # | Item | Result | Status |
| --- | --- | --- | --- |
| 1 | check-only on a factory node | 11 differences (`channel[0].name/psk/position_precision`, `lora.region/channel_num`, `position.position_broadcast_secs/broadcast_smart_minimum_distance`, `bluetooth.fixed_pin`, `telemetry.device_update_interval`, `owner.*`), nothing written. `tools/configure-node.sh --check-only` lists the same 11 | VERIFIED |
| 2 | configure-node over USB, readback, one reboot | From region UNSET (the app's first-run path), exit 0, `configured: true`, `remaining: []`, 8 writes (`set_channel 0`, `begin_edit_settings`, `set_config lora`, `position`, `bluetooth`, `set_module_config telemetry`, `set_owner`, `commit_edit_settings`), 15.8 s including the reboot and reconnect. No session passkey needed. Keys appeared after the region was set (32/32 bytes). `tools/configure-node.sh --check-only`: 27 ok, "already configured" | VERIFIED |
| 3 | second run writes nothing | `configured: true`, `written: []`, no reboot | VERIFIED |
| 4 | `position_broadcast_secs` 600 | 600 after the run (channels written before the config; no coercion to 3600 even from UNSET) | VERIFIED |
| 5 | extra channel at index 2 removed | check-only reported `channel[2].role`; configure-node wrote `set_channel 2 DISABLED` in 0.69 s with no reboot; the next run was clean | VERIFIED |
| 6 | SOS over USB | Add 0.20 s and remove 0.41 s (3 runs: 0.20 to 0.21 and 0.41 to 0.43), `QueueStatus` res 0, no reboot. **No SOS text sent** (user rule), so the text on LongFast and `meshctl sos` are not run | add/remove VERIFIED; `meshctl sos` and the text UNVERIFIED |
| 7 | configure-node and SOS channel over BLE | Block 3 | pending |
| 8 | interrupted SOS recovered | Leftover enabled channel 1 (private test channel, made with the Python library): check-only reported `channel[1].role` and configure-node removed it. The Ctrl-C of `meshctl sos` itself was not run (it transmits) | recovery VERIFIED; the interrupt UNVERIFIED |
| 9 | direct send refused with an extra channel | `send-text --to !0a655e95` (plain) with channel 1 enabled: `error: could not send: extraChannelEnabled`, exit 1, nothing sent | VERIFIED |
| 10 | own position echo | Needs a position broadcast during a watch (600 s timer): Block 3, 10-minute watch over BLE | pending |
| 11 | 160-byte texts, 161 and 232 refusals | Block 2 (needs B) | pending |
| 12 | PIN rules | Local half: no PIN file, 123456, `012345` and a 5-digit file are refused with exit 2 before any connection; `--dev-keep-node-pin --check-only` warns twice and runs; the PIN value appears in no log file. Pairing with the PIN from the file: Block 3 | local VERIFIED; pairing pending |
| 13 | check-only with another crew; N11 gate | Second throwaway crew `fm2bf661da`: check-only reports exactly `channel[0].name` and `channel[0].psk`, writes nothing. **N11 live:** `send-text --crew-file <other crew>` refused up front ("the node is not configured for this crew ... nothing was sent", exit 1); `watch --crew-file <other crew>` printed the held-receipts warning | VERIFIED |
| 14 | discard reboot | **Mechanism VERIFIED** (Python library): a transaction holds its settings in RAM (a new connection read 900 s while the node's saved value is 1800 s), and `reboot_seconds` 2 without a commit discards them (1800 s again; uptime shows the reboot). **meshctl's discard path: a defect was found, see Finding F1** | mechanism VERIFIED; meshctl path DEFECT, decision needed |
| 15 | telemetry matches | A: `device_telemetry_enabled` true and interval 1800 after the app's configure (check-only clean). B: Block 3 | A VERIFIED; B pending |
| N13 | QueueStatus for `TOO_LARGE` | 232-byte `PRIVATE_APP` broadcast through the Python library: `QueueStatus` `res` 7 with `mesh_packet_id` = the packet id, then `ROUTING_APP` `TOO_LARGE` from our own node; nothing on air. (Not `meshctl watch --json`: the serial port has one client at a time; the QueueStatus was read inside the Python client.) | VERIFIED |
| N14 | `reboot_count` | Always 0: before the factory reset, after it, after the commit reboot, after two discard reboots (and `meshctl nodes` shows `rebootCount` 0). **It cannot confirm a reboot on 2.7.26.** Uptime from the NodeDB works as a reboot check, but it is stale by up to a minute | VERIFIED (no signal) |
| N15 | discard reboot pending across runs | See F1: after the failed run a transaction was left open on A | see F1 |
| BLE | scan, pairing, handshake, deadlines (M7), write limits, watch, power cycle, range | Block 3 | pending |

## Finding F1 (needs the user): meshctl's discard-reboot confirmation can be wrong (N14, reproduced live)

Spec 13.4 says a client that failed inside the transaction sends `reboot_seconds` 2 and reports the reboot as confirmed when "the link went down and a new handshake completed". On a real node:

1. A pty proxy (`lora_hw_private/live/pty_proxy.py`, a harness, not a real cable pull) forwarded `meshctl configure-node --owner FSTX` to A and cut the link right after `begin_edit_settings`.
2. meshctl got no `QueueStatus` for the begin (10 s), sent the discard reboot, and the frame was written to a link whose real port was closed (the proxy logged `write_to_node_failed`), so **the node never received it**. meshctl then reconnected, completed a new handshake and printed: "begin_edit_settings failed inside the configuration transaction ... nothing was committed. The node rebooted and dropped the half-written settings".
3. A had **not** rebooted (uptime continuous) and still held the open transaction: a channel written afterwards was visible in RAM and disappeared at the next reboot. I cleaned it up with a reboot.

So the report was wrong, and a later write on that node would not have been saved (N15, observed). Two weaker facts: a first, earlier run in which the cut came after the commit left A with the new owner `FSTX` and meshctl reported "commit_edit_settings was sent but not confirmed ... check-only" (correct, per spec); I restored `FSTA`. And the harness keeps meshctl's side of the pty open, so meshctl saw a missing `QueueStatus`, not a clean disconnect; a real cable pull is the clean-disconnect case the spec describes (the reboot is then written after the reconnect). The defective case is a link that looks open but is dead, which is also what a stalled BLE link looks like.

Options (spec change, so your decision):
- (a) Require the reboot's own `QueueStatus` (res 0) before counting it as sent; if it is missing, send the discard reboot again after the next handshake, and only call it confirmed when a reboot sent on a live link was acknowledged and the link then went down and came back.
- (b) Always send one more discard reboot after any reconnect that follows a failed transaction (idempotent and cheap: the node reboots once more).
- (c) Report honestly that the reboot is **unconfirmed** whenever its `QueueStatus` was not seen, and tell the user to power cycle (what meshctl already does for the commit).

Recommendation: (a) plus (c).

## Log

- 08:45 A identified on USB (serial `118ED6F073A44FEF`, `/dev/cu.usbmodem101`): crew-only from Phase 0, `reboot_count` 0.
- 08:46 factory reset of A (user approved): region UNSET, default channel, keys empty, PIN default.
- 08:47 to 08:49 items 1 to 4 (above); `tools/configure-node.sh --check-only` agrees with meshctl at every step.
- 08:49 to 08:52 SOS add/remove x3, item 5, items 8 and 9, item 12 local half, item 13.
- 08:50 discard mechanism (Python library), N14.
- 08:53 to 08:59 three runs through the proxy (F1); A cleaned with a reboot at about 09:00; owner restored to `FSTA`.
- 09:01 N13. Final check of A: `configured: true`, one channel (0, `fm24e06ac2`), `FSTA`.

## State of the nodes (end of Block 1)

- **A** (`!f1b1cefe`): configured by `meshctl configure-node` (the app's NodeConfig) at 08:48, exactly the plan of spec 13.3: crew channel `fm24e06ac2` at index 0 (derived PSK, precision 32), nothing else enabled; role CLIENT, rebroadcast ALL, region US, LONG_FAST, hop limit 3, `channel_num` 20; GPS enabled, broadcast 600 s, smart on, minimum distance 25 m, GPS update 120 s; BLE FIXED_PIN with the PIN from `ble-pin.txt`; environment telemetry off, device telemetry on every 1800 s; owner `FSTA`/`FSTA`. Not set by us: `tx_power` (30), `node_info_broadcast_secs` (10800). On USB, plugged in.
- **B** (`!0a655e95`): not touched yet (configured by Phase 0's `configure-node.sh`; check-only in Block 2).
