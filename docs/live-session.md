# Live session: BLE, NodeConfig and payload limits on real nodes

Owner: the live-session chat (2026-10-07). First run of MeshKit's BLE transport, `NodeConfig` (spec section 13) and the Phase 2c payload limits against real nodes. Every item is **VERIFIED** (observed here, evidence given) or **UNVERIFIED** (with the reason). Raw logs stay in `lora_hw_private/` (outside the repo); only redacted captures are committed (`Tests/Fixtures/real/ble-*`).

Nodes: two Seeed T1000-E, firmware 2.7.26.54e0d8d, A = `!f1b1cefe` (FSTA), B = `!0a655e95` (FSTB); see `docs/hardware.md` step 1. Throwaway crew `fm24e06ac2` (`lora_hw_private/test-crew.invite`), PIN file `lora_hw_private/ble-pin.txt` (mode 600). Tools: `meshctl` at this session's commit, meshtastic Python CLI 2.7.11 (`~/.venvs/meshtastic`).

Rules for this session (user): ask before every connection and every write to a node; never touch any node but A and B; nothing on USB data during BLE items (the T1000-E switches BLE off for a serial client); **no SOS text is ever transmitted** (adding and removing the SOS channel is tested without sending a text).

## Plan (order chosen to minimise cable swaps)

| Block | Cable | Items |
| --- | --- | --- |
| 1 | A on USB data, B off or on power only | identify A; factory reset A; checklist 1, 2 (with N14 `reboot_count`), 3, 4, 5, 15 (A); leftover channel 1 → 9 and 8 (recovery part); 12 (refusals); 13; discard reboot (14 and N14) |
| 2 | A on USB data, B on power only over BLE | 11 (160-byte texts A → B delivered, broadcast and direct; 161 refused; 232 refused locally); N13 (232-byte broadcast through the Python CLI, QueueStatus recorded); 10 (A's own position echo) |
| 3 | A on power only, B on power only, both over BLE | BLE scan, pairing and the macOS dialog, handshake; send-text `--wait-ack`; 10-minute watch; node power-cycle and reconnect; out of range and back; `record` to `Tests/Fixtures/real/ble-*`; 7 (configure-node over BLE on A: commit drops the link, reconnect time, private key present/absent); SOS channel add/remove over BLE without a text (only if the user agrees); 15 (B); final configuration of A and B |

## Results

| # | Item | Result | Status |
| --- | --- | --- | --- |
| 1 | check-only on a factory node | | pending |
| 2 | configure-node over USB, readback, one reboot | | pending |
| 3 | second run writes nothing | | pending |
| 4 | `position_broadcast_secs` 600 | | pending |
| 5 | extra channel at index 2 removed | | pending |
| 6 | SOS over USB | no SOS text may be sent (user rule) | pending |
| 7 | configure-node and SOS channel over BLE | | pending |
| 8 | interrupted SOS recovered | | pending |
| 9 | direct send refused with an extra channel | | pending |
| 10 | own position echo | | pending |
| 11 | 160-byte texts, 161 and 232 refusals | | pending |
| 12 | PIN rules, pairing with the file PIN | | pending |
| 13 | check-only with another crew; N11 send gate | | pending |
| 14 | discard reboot | | pending |
| 15 | device telemetry matches on both nodes | | pending |
| N13 | QueueStatus for `TOO_LARGE` | | pending |
| N14 | `reboot_count` across commit and discard reboot | | pending |
| N15 | discard reboot pending across runs | | pending |
| BLE | scan, pairing, handshake, deadlines (M7), write limits, watch, power cycle, range | | pending |

## Decisions (user, 2026-10-07, before any hardware step)

- Node A starts the configuration from the factory state with region UNSET (the app's real first-run path); if that fails, stop, report, then set US first.
- The SOS channel (index 1, `LongFast`, PSK `AQ==`, precision 0) may be added and removed with the meshtastic Python CLI over USB and BLE, **with no text sent on it**, and timed. `meshctl sos` itself is not run (it always transmits). Leftover-channel tests (items 8 and 9) use a private test channel, so the node never holds the public channel for more than about a second.
- Discard reboot (item 14, N14): firmware check with the Python library (begin an edit, change one setting, reboot without a commit, check the setting and `reboot_count`), plus one try at pulling the cable during a `meshctl configure-node` run.
- Node B: on battery, nearby, not on a cable.
- Orchestrator model switched to Opus 5.5 by the user mid-session.

## Log

(entries added as the session runs)
