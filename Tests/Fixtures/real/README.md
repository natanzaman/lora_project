# Real-node captures (Phase 0)

Traffic recorded from real Meshtastic nodes, for tests that should see what a node really sends. Recorded 2026-10-07 by the hardware chat; details and context in `docs/hardware.md`.

| | |
| --- | --- |
| Device | Seeed SenseCAP Card Tracker T1000-E (`TRACKER_T1000_E`), 915 MHz |
| Firmware | `2.7.26.54e0d8d` (stable channel), protobufs pinned to `v2.7.26` |
| Nodes | A = `!f1b1cefe` (FSTA, the node on USB in every capture), B = `!0a655e95` (FSTB, on battery, no client) |
| Layout | `crew-only`: channel 0 PRIMARY `fm24e06ac2` (throwaway test crew key, derived channel PSK, `position_precision` 32), channels 1 to 7 DISABLED; `lora.channel_num` 20, LongFast, US. Settings: `docs/hardware.md`, "Settings applied by configure-node.sh" |
| Transport | USB serial, `/dev/cu.usbmodem101`, 115200 baud |
| Surroundings | Indoors, a city area with about 40 other Meshtastic nodes in range (strangers' packets appear) |

## Captures

Each directory uses the `RecordingTransport` format: `NNNNNN-from.bin` (a `FromRadio`) and `NNNNNN-to.bin` (a `ToRadio`), raw protobuf with no framing, plus `index.jsonl`. `meshctl decode <dir>` prints one line per entry.

- `handshake-and-traffic/`: `meshctl record --port /dev/cu.usbmodem101 --duration 150`. A full config download (`want_config_id`, `my_info`, 41 `node_info`, 8 channels, 10 configs, 16 module configs, `metadata`, `file_info`, `config_complete_id`), then 2.5 minutes of live traffic: device telemetry, and 12 stranger packets the node could not decrypt (`encrypted` variant, `channel` = channel hash 8 for LongFast, or another hash). 309 debug-text entries are kept, with their text removed.
- `admin-write/`: `scripts/record_admin.py`. The Python library's config download, then an admin write sequence of the kind `NodeConfig` will send, all `ADMIN_APP` to the node itself with `want_response`: `get_config_request` (no passkey; the library asks for the session key this way), `begin_edit_settings` (sent before the answer arrived, still no passkey), then the `get_config_response` carrying an 8-byte `session_passkey`, `set_module_config(telemetry)` with the node's current values (nothing changed) and `commit_edit_settings`, both carrying the passkey (the `state` note in this capture's index says `set_config`; the frame is `set_module_config`). Includes `queue_status` for each write, `ROUTING_APP` acks from the node itself, then the reboot.
- `position-request/`: `scripts/record_admin.py --position-request '!0a655e95'`. Config download, one native position request (`POSITION_APP` to B, `want_response`, channel 0), and B's answer 2.1 s later (`request_id` = the request's id). B had no client. There is no echo of A's own position broadcast in this capture (A did not broadcast its position during the recording); an echo was seen in step 4, see `docs/hardware.md`.

## What was changed before committing (`scripts/redact_capture.py`)

The raw captures stay outside the repo (`/Users/natanzamanzadeh/lora_hw_private/cap/`). In the committed copies:

- **Secrets, as `CaptureRedaction` does:** non-default channel PSKs, the BLE fixed PIN and `security.private_key` are zeroed, same length. These are in `config`, `channel` and admin `get/set_config` and `get/set_channel` frames. `handshake-and-traffic` was already redacted by `meshctl record`; the script checks it again.
- **Coordinates are blanked (user decision, 2026-10-07):** `latitude_i`, `longitude_i`, `altitude`, `altitude_hae` and `altitude_geoidal_separation` are set to 0 in every `Position` (packets on `POSITION_APP`), `node_info.position` and `Waypoint`. The fields stay present, so the packet shape is real but there is no location; `meshctl decode` shows "position without a fix". Precision bits, satellite counts, times and every other field are untouched.
- **Undecrypted payloads are zeroed** (same length): public LongFast traffic uses a well-known key, so the bytes would give away strangers' positions. The `channel` hash, ids, hop fields, SNR and RSSI are untouched.
- **Strangers' names** (`node_info.user` and `NODEINFO_APP` packets from nodes other than A and B) are replaced by `redacted` / `RDCT`. Node numbers and public keys stay.
- **Debug text** is replaced by `<debug text removed>` (the firmware logs coordinates in plain text). Entries, sequence numbers and times stay.
- Changed frames get `redacted` in the `index.jsonl` note and their new length in `bytes`; unchanged frames are byte for byte what the node sent.

Checked before committing: `tools/check_secrets.py` capture checks on every frame, no non-zero coordinate in any position, node info or waypoint, no non-zero undecrypted payload, no stranger names, no decimal coordinates in any file, unique sequence numbers, and `meshctl decode` parses every capture. Wi-Fi password empty; MQTT off with the public default password.

## Scripts (`scripts/`, Phase 0 bench tools, meshtastic Python library 2.7.11)

- `listen.py`: log received packets as JSON lines (step 4).
- `request_position.py`: one native position request plus everything received (step 5).
- `payload_test.py`: PRIVATE_APP size and `want_ack` test; seals with `tools/ref_python` (step 6).
- `record_admin.py`: capture a config download plus an admin write (or a position request) in this format.
- `redact_capture.py`: the redaction above.

Their raw logs hold coordinates and must stay outside the repo.
