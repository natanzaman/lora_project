# Hardware bring-up log (Phase 0)

Owner: the hardware chat. Findings are tagged **VERIFIED** (observed on this bench, with the evidence given) or **UNVERIFIED** (assumed, read from docs, or not yet tested). Started 2026-10-06.

Nodes under test: two Seeed SenseCAP Card Tracker T1000-E, 915 MHz, called **A** and **B**, and one LILYGO T-Echo Plus, 915 MHz, called **R** (the relay and debug node; it arrived 2026-10-07, see "T-Echo Plus").

## Results table

| # | Step | Result | Status |
| --- | --- | --- | --- |
| 1 | Connectivity (USB data over the magnetic cable) | Both: data works over the magnetic cable, `/dev/cu.usbmodem101`, shipped fw 2.7.15 | VERIFIED |
| 2 | Firmware flash, factory reset, region US, names | Both on 2.7.26.54e0d8d (stable), factory reset, US, `FSTA`/`FSTB`. Button DFU never worked; `--enter-dfu` works after 1 to 4 tries. Private key is sent to a serial client | VERIFIED |
| 3 | `tools/configure-node.sh` | Both nodes configured by the script, now layout `crew-only` (the only layout the app supports). Idempotent (second run writes nothing), 10-char name accepted. The firmware raised 600 s to 3600 s until channels were written first (fixed) | VERIFIED |
| 4 | Native position channel spike | Positions go on the first channel with non-zero precision, not necessarily the primary. All layouts tested put them on the crew channel only. Public traffic is still relayed, including by a crew-only node with no public channel (13 stranger packets in 10 min). Slot 20 pin works. Adding/removing the SOS channel: 0.2 to 0.3 s, no reboot | VERIFIED |
| 5 | Position request with phone off | Layout `primary`: re-routed to the public channel by the firmware, no position (cause found in source). Replies limited to one per 3 min. Crew-only: answered in 1.66 s on the crew channel, full precision, target with no client | VERIFIED |
| 6 | Payload and delivery checks | PRIVATE_APP, hop_limit 3, crew channel: **broadcast ceiling 231 bytes** (232/233 `TOO_LARGE`), **DM ceiling 219** (PKI, 220 `TOO_LARGE`), above 233 dropped silently. The 180-char text (232 bytes) cannot be sent; **decision (user, 2026-10-07): text cap 160 UTF-8 bytes, envelope 212 bytes**, which fits both ceilings (spec and code change in Phase 2c). Broadcast want_ack = implicit ack from any relay; DM want_ack = ACK from the destination. Sealed envelopes open in ref_python | VERIFIED |
| 7 | Real traffic captures | 3 captures in `Tests/Fixtures/real/` (config download + live traffic; admin write transaction; position request and answer), coordinates, undecrypted payloads, strangers' names and debug text blanked, secrets zeroed; README | VERIFIED |
| 8 | Battery (A only, redo 2026-10-07 afternoon) | A on battery 14:50 to 19:50, final settings, no client, indoors: 94% (4.104 V) at 15:14, 87% (4.024 V) at 19:44, so about 1.5% per hour (1 to 2%/h). Rough estimate 2.5 to 3 days from full with no phone connected. A's 30-minute battery reports were received over the air by B on the crew channel | Measurement VERIFIED; runtime estimate UNVERIFIED |
| 9 | Design D: per-person channels, receiver decrypts (2026-10-21) | A node forwards a friend's packets it cannot decrypt, ciphertext intact; the Mac decrypted all of them offline with the friend's key: 10 of 10 native packets (positions at 32 bits, NodeInfo, telemetry) and 5 of 5 envelope texts. To-phone queue with A's client gone 10 min: 3 of 40 envelope texts kept, the queue full of strangers and positions. A serial client counts as connected for 15 min after its last contact | VERIFIED (queue count: one run) |

## Current layout decision: crew-only

**Layout `crew-only` (user, 2026-10-07 02:28). It is the ONLY layout the app (`NodeConfig`) supports (user, 2026-10-07 02:52).** The crew channel is the PRIMARY channel at index 0 and the only enabled channel: name `fm<keyId>`, PSK = derived channel PSK (spec section 2), `position_precision` 32. Every other channel is removed. No public channel, except the temporary SOS state below. `lora.channel_num` stays pinned to 20 (US LongFast slot) so the node shares the public frequency. The earlier `primary` and `secondary` decisions are SUPERSEDED (step 4, "Layout decision"). Those two layouts stay in `tools/configure-node.sh` only as test tools for reproducing the spike; the app does not support them.

Why not support `primary` or `secondary` as well:
- `primary` (crew at 0, public at 1) has the step-5 bug: direct packets on channel 0 are re-routed to the channel the destination was last heard on, often the public one.
- `secondary` (public at 0, crew at 1) puts NodeInfo (name, public key) and device telemetry on the public channel. Mixing layouts within one crew would also mean crew-only members never receive a secondary-layout member's NodeInfo (name and public key), because that goes out on the public channel, which a crew-only node cannot decode. That is from reading the source; **UNVERIFIED** on air.
- Every extra layout multiplies `NodeConfig` code paths and the real-node tests they need.
- Users cannot meaningfully choose between them.

Why crew-only:
- The user wants nothing of ours readable by strangers except an SOS. The firmware sends NodeInfo (name, public key) and device telemetry on index 0, answers NodeInfo requests on whatever channel they arrive on, and sends positions on the lowest channel with non-zero precision. With only the crew channel, all of it is encrypted with the crew channel PSK.
- With no public default channel, the firmware's default-channel limits (position interval raised to 3600 s, telemetry held to 30 min) do not apply.
- Relaying does not need the public channel: it comes from the shared frequency and `rebroadcast_mode ALL` (step 4 and the crew-only check below).

How the step-5 direct-packet problem is handled:
- The firmware replaces `channel` 0 on a direct packet with the channel it last heard the destination on (`Router.cpp` v2.7.26). With only channel 0 enabled, the node can only decode, and so only "last hear" another node on, channel 0. The override can only ever pick channel 0, which is the crew channel. The problem cannot occur in crew-only.
- **Residual case, during an SOS:** while the app has the public channel at index 1, a crew member heard on the public channel would get direct packets re-routed there. The app must not send direct pings (position requests, direct messages) while the SOS channel is present, and must remove it as soon as the SOS has gone out.
- **3-minute throttle:** a node answers at most one native position request every 3 minutes (`PositionModule::allocReply`). A second "where are you?" within 3 minutes, from anyone in the crew, gets no answer. The app must not treat silence as "out of range" in that window. It should show the last known position, or use its own PRIVATE_APP ping that the phone answers.
- **On-air check of the ping in crew-only: works. VERIFIED** (step 5 again: answer in 1.66 s on channel 0, full precision, target with no client).
- **Relaying in crew-only: works. VERIFIED** (13 stranger packets relayed by a crew-only node in 10 min, step 4 crew-only check).

Clean-up on connect: every time the app connects, it removes any channel above index 0 (highest index first, because deleting shifts later channels up). That clears a leftover SOS channel or anything set with another app.

SOS: the app adds the public LongFast channel at index 1 (name `LongFast`, PSK `AQ==`, `position_precision` 0), sends the SOS on channel 1, then deletes channel 1. Measured over USB: about 0.2 s to add and 0.3 s to remove, no reboot (step 4, "Crew-only and the SOS channel").

## Settings applied by configure-node.sh

`NodeConfig` implements this same plan in Swift. Order matters.

0. **Inputs.** `--crew-file` holds a `festymesh://` invite (values from `meshctl channel-psk --crew-file -` and `meshctl channel-name --crew-file -`) or a 64-hex crew key (Python reference `CrewKey(key).channel_psk` / `.channel_name`). The crew key itself is never sent to the node. Checks: PSK output starts `base64:`, name matches `^fm[0-9a-f]{8}$`. `--ble-pin-file` is **required** and must hold a 6-digit PIN from 100000 to 999999 that is not 123456 (the same rule as `NodeConfig`): the firmware stores the PIN as a number and shows it with `std::to_string`, so `012345` would pair as `12345`, and 123456 is the firmware default. `--layout crew-only|secondary|primary`. The app supports `crew-only` only; `secondary` and `primary` are test tools for reproducing the spike.
1. **Read and compare first (idempotency).** The script reads the node over the API and compares every setting below. It prints one `ok`/`DIFF` line per setting and never prints the PSK or PIN (the PSK is compared as bytes). If everything matches: "already configured, nothing written", exit 0. With `--check-only` it never writes, and exits 1 if anything differs.
2. **Channels, before any config** (reason in step 3 below). The CLI writes `--ch-index N --ch-set ...` in place; the role becomes PRIMARY at index 0 and SECONDARY elsewhere.

   | Layout | Index 0 | Index 1 |
   | --- | --- | --- |
   | `crew-only` (the only layout the app supports) | crew: name `fm<keyId>`, PSK derived, precision 32 | none |
   | `secondary` (test only, not supported by the app) | public: name `""`, PSK `default` (`AQ==`), precision 0 | crew: name `fm<keyId>`, PSK derived, precision 32 |
   | `primary` (test only, not supported by the app) | crew: name `fm<keyId>`, PSK derived, precision 32 | public: name `LongFast`, PSK `default`, precision 0 |

   Then wait for the node (below).
3. **Remove every enabled channel past the layout's last index** (crew-only: anything above 0; others: above 1), **highest index first**: `--ch-index i --ch-del`. Deleting shifts later channels down one index, so deleting low to high would skip channels. Wait for the node after each.
4. **One config transaction** (the CLI wraps several `--set` sections in one edit transaction, one reboot), exact keys:
   ```
   device.role CLIENT
   device.rebroadcast_mode ALL
   lora.region US
   lora.use_preset true
   lora.modem_preset LONG_FAST
   lora.hop_limit 3
   lora.channel_num 20
   position.gps_mode ENABLED
   position.gps_update_interval 120
   position.position_broadcast_secs 120   (600 until P3-18, 2026-10-12; the measurements below were made at 600)
   position.position_broadcast_smart_enabled true
   position.broadcast_smart_minimum_distance 25
   telemetry.environment_measurement_enabled false
   telemetry.environment_screen_enabled false
   telemetry.device_telemetry_enabled true
   telemetry.device_update_interval 1800
   bluetooth.enabled true
   bluetooth.mode FIXED_PIN
   bluetooth.fixed_pin <PIN>          (always; from --ble-pin-file)
   ```
   Then wait for the node.
   - **Why channels first:** at boot, `NodeDB.cpp` (v2.7.26) raises `position_broadcast_secs` to at least 3600 and the smart minimum interval to at least 300, and saves them, if the first channel with non-zero position precision is the public default channel. Writing the config while the factory channel (public, precision 13) is still in place made 600 s turn into 3600 s (step 3, VERIFIED).
   - **Why `lora.channel_num 20`:** with `channel_num` 0 the firmware picks the frequency slot from a hash of the primary channel name. `fm24e06ac2` hashes to slot 88; US LongFast is slot 20 (906.875 MHz). Pinning 20 keeps us on the public frequency, so we relay strangers and they relay us.
   - **Role CLIENT, rebroadcast ALL, hop_limit 3:** CLIENT relays (unlike CLIENT_MUTE); ALL relays packets even when we cannot decrypt them; 3 hops is the plan's limit.
   - **Device telemetry on, every 1800 s** (plan decision, 2026-10-07): battery and device metrics go to channel 0, which in crew-only is the crew channel. Both nodes came out of the factory reset with `device_telemetry_enabled` false and `device_update_interval` 2147483647 ("never"; read on both, VERIFIED). Applied with `configure-node.sh` to B at 05:12 and A at 05:18 (2026-10-07); the check after writing passed on both, and the redacted `--info` in `docs/` shows `deviceTelemetryEnabled` true, `deviceUpdateInterval` 1800. **VERIFIED.**
   - **Not touched:** `lora.tx_power` (firmware default, 30 for US), `node_info_broadcast_secs` (default 10800), the smart minimum interval.
5. **Owner names**, if given: `--set-owner <long> --set-owner-short <short>`. Then wait for the node.
6. **Verify again**, the same checks as step 1. Exit 1 if anything differs.

**PIN handling:** the PIN comes only from a file (`--ble-pin-file`, required, mode 600, outside the repo), is checked against the rule in step 0 before the node is touched, is passed as a CLI argument (briefly visible in `ps`), and is never printed. Verification compares it without printing it.

**Waiting for the node:** after each write, wait up to 20 s for the serial port to disappear (a reboot), then poll `--info` (10 s timeout, every 2 s, up to 30 tries). Without the first wait, the probe answered just before the reboot and the next write failed mid-reboot (step 3, VERIFIED).

**Checks done (each must match):** role, rebroadcast mode, region, use_preset, modem preset, hop limit, channel_num, gps mode, broadcast secs, smart enabled, smart minimum distance, GPS update interval, the two environment telemetry flags, device telemetry enabled and its interval, BLE enabled, BLE mode, PIN, each layout channel's role, name, PSK and precision, no enabled channels past the last index, and the owner names (if given).

## Secrets handling (rules for this chat, from the user, 2026-10-07)

- **Throwaway test key only.** The open question in the code chat is whether the crew channel PSK should stay equal to the crew key (a captured node can then read and forge everything). Until that is settled, every experiment uses a throwaway key (`/Users/natanzamanzadeh/lora_hw_private/test-crew.key`, mode 600, outside the repo). Test channel name derived from it by the Python reference: `fm24e06ac2` (10 characters). Nodes only store a PSK, so re-running configuration with the real key later is cheap. `tools/configure-node.sh` is expected to change once the PSK design is decided; it takes the key from a file so only the derivation step changes.
- **The node never receives the crew key (spec Draft 2, commit `1726e66`, user 2026-10-07).** `configure-node.sh` gets the channel values from `meshctl channel-psk --crew-file <invite>` (prints `base64:<std base64>`, HKDF `festy-mesh/v1/channel-psk`) and `meshctl channel-name --crew-file <invite>` (prints `fm<keyId>`), then `meshtastic --ch-index <i> --ch-set psk "$PSK" --ch-set name "$NAME"`. `--crew-file -` reads stdin. For a raw 64-hex key, the Python fallback is `festy_mesh.crew.channel_psk`. The throwaway key is kept as an invite link (`lora_hw_private/test-crew.invite`) so the same path is used.
- **Raw output stays outside the repo.** Raw `--info` output, Python-library captures and battery logs go under `/Users/natanzamanzadeh/lora_hw_private/` (mode 700). Only redacted copies are saved in `docs/` or `Tests/Fixtures/real/`. Channel PSKs (other than the default `AQ==`), the BLE PIN and `security.private_key` are replaced by `<redacted>` (keeping length and whether it was present, which is the interesting fact).
- **Captures** for the Swift tests are recorded with `meshctl record`, which zeroes PSKs, the BLE fixed PIN and the node private key (`CaptureRedaction`). Anything captured another way (Python library) is redacted by our own script before it leaves the private directory, and every commit must pass `tools/check_secrets.py` (part of `tools/check.sh`).
- **`tools/check.sh` runs before every commit** of this chat's files. It also builds the other chat's work in progress, so a failure outside my files is reported, not "fixed" by me.
- **Open question to settle in step 2:** does the firmware send `config.security.private_key` to a connected client at all? The plan says "the private key can't be read by the phone"; the redaction code assumes it may. We observe it with `meshtastic --get security` and by inspecting the `FromRadio.config` frames, and record only present/absent and length. **UNVERIFIED until step 2.**

## Step 1: connectivity

Baseline before any node (2026-10-06): only `/dev/cu.Bluetooth-Incoming-Port` and `/dev/cu.debug-console`.

**Node A** (2026-10-07 01:04), magnetic cable straight into the Mac, no button pressed. LED blinking. **VERIFIED:** the magnetic cable carries USB data.

- New port: `/dev/cu.usbmodem101`. No USB drive mounted (normal app mode).
- `system_profiler SPUSBDataType`: product `T1000-E-BOOT`, manufacturer `Seeed Studio`, VID `0x239a`, PID `0x8029`, USB serial `118ED6F073A44FEF`, 12 Mb/s. The product string says BOOT, but the firmware API answered, so this is the application running (the string is just Seeed's USB descriptor).
- `meshtastic --port /dev/cu.usbmodem101 --info` answered in about 2 s. As shipped: firmware `2.7.15.567b8ea` (`firmwareEdition` VANILLA, `pioEnv` `tracker-t1000-e`, `hwModel` `TRACKER_T1000_E`), node `!f1b1cefe` (num 4054961918), owner `Meshtastic cefe`/`cefe`, role CLIENT, region `UNSET`, one channel (PRIMARY, default PSK `AQ==`, `positionPrecision` 13), `minAppVersion` 30200, `hasPKC` true.
- Secrets as shipped (values not printed): `security.publicKey` and `security.privateKey` were **empty** (the firmware seems to generate its key pair only once a region is set; re-check after step 2). `bluetooth.mode` `FIXED_PIN` with the documented default PIN (6 digits, matches the Seeed wiki's default). Raw output: `lora_hw_private/A-info-shipped.raw.txt`.

**Node B** (2026-10-07 01:20), same cable, A unplugged. LED blinking fast. **VERIFIED:** data works.

- Port `/dev/cu.usbmodem101` (macOS reuses the name; tell nodes apart by node id). USB product `T1000-E-BOOT`, VID `0x239a`, PID `0x8029`, USB serial `810FB3B9ABA6098D`.
- As shipped: firmware `2.7.15.567b8ea`, node `!0a655e95` (num 174415509), owner `Meshtastic 5e95`/`5e95`, role CLIENT, region `UNSET`, one default PRIMARY channel, key pair empty, BLE fixed PIN = documented default. Raw: `lora_hw_private/B-info-shipped.raw.txt`.

| Node | Label | Node id | Node num | USB serial | Shipped fw |
| --- | --- | --- | --- | --- | --- |
| A | FSTA | `!f1b1cefe` | 4054961918 | `118ED6F073A44FEF` | 2.7.15.567b8ea |
| B | FSTB | `!0a655e95` | 174415509 | `810FB3B9ABA6098D` | 2.7.15.567b8ea |

## Step 2: firmware

Firmware file: `firmware-tracker-t1000-e-2.7.26.54e0d8d.uf2` (963584 bytes, sha256 `a2632ecb6deeb28202b9bb462b2013ae24dafb37c6240c03a2fe0eb3019f7fce`) from the release zip `firmware-nrf52840-2.7.26.54e0d8d.zip`, whose sha256 `69ae5c1f...8de5b2` matched the GitHub release digest. Erase step skipped (user approved): Meshtastic only requires it when an upgraded node crash-loops.

- **Node A, `meshtastic --enter-dfu` on shipped 2.7.15: did not reach the UF2 drive. VERIFIED.** The CLI said "Telling node to enable DFU mode", the port dropped and came back as the same device (PID `0x8029`), no volume mounted, and 10 s later the 2.7.15 API answered `--info` again. The Meshtastic device page says this command works on any bootloader; on this unit it did not. Next: Seeed's manual method (hold button, connect the cable twice quickly).
- **Node A, Seeed manual method (hold button, connect cable twice): failed 3 times. VERIFIED.** Always a normal boot. A 1200-baud touch (pyserial, open at 1200, drop DTR, close) only reset the node into the app. On the third manual try the magnetic cable came loose at the end; a dim, fast green blink with no USB device at all meant "running on battery, cable not seated".
- **Node A, second `meshtastic --enter-dfu` (with a 4 Hz USB watcher): worked. VERIFIED.** 01:14:38 the bootloader enumerated as `T1000-E`/`T1000_E` (VID `0x239a`, PID `0x0057`), port `/dev/cu.usbmodem101`, and at 01:14:42 the volume `T1000-E` mounted (`CURRENT.UF2`, `INDEX.HTM`, `INFO_UF2.TXT`). Why the first try bounced back to the app is unknown (maybe I checked too late and the volume never mounted because of something else); recipe: run `--enter-dfu`, wait up to 10 s for `/Volumes/T1000-E`.
- **Bootloader (`INFO_UF2.TXT`): `UF2 Bootloader 0.9.1-5-g488711a`, Model `Seeed T1000-E for Meshtastic`, Board-ID `nRF52840-T1000-E-v1`, dated Jul 15 2024, SoftDevice S140 7.3.0. VERIFIED.** This is Seeed's bootloader, not Meshtastic OTAFIX 2.5+, which is why the button never reaches bootloader mode (matches the Meshtastic page).
- **Copy:** `cp -X <uf2> /Volumes/T1000-E/` printed `fcopyfile failed: Input/output error` (the bootloader resets as soon as the last block lands; known macOS behaviour), the node re-enumerated as the app (PID `0x8029`) and `--info` reported **`firmwareVersion` `2.7.26.54e0d8d`. VERIFIED.** Node number unchanged (`!f1b1cefe`), region still `UNSET`.
- **Node A base settings (2026-10-07 01:17), all VERIFIED by `--info` afterwards:**
  ```
  meshtastic --port /dev/cu.usbmodem101 --factory-reset-device     # node rebooted ~20 s; region UNSET, keys empty, name "Meshtastic cefe"
  meshtastic --port /dev/cu.usbmodem101 --set lora.region US       # node rebooted
  meshtastic --port /dev/cu.usbmodem101 --set-owner FSTA --set-owner-short FSTA
  ```
  Result: firmware `2.7.26.54e0d8d`, region `US`, `modemPreset` `LONG_FAST`, `channelNum` 0 (slot from the default hash), `hopLimit` 3, `txPower` 30 (firmware default for US, not changed by us), role `CLIENT`, owner `FSTA`/`FSTA`, node `!f1b1cefe`. Node number survived the full factory reset (it comes from the chip ID).
- **The node key pair appears only after the region is set. VERIFIED.** With region `UNSET` (as shipped and after factory reset) `security.publicKey` and `security.privateKey` were empty; after `--set lora.region US` both were present (44 base64 characters = 32 bytes each).
- **The firmware sends the node's private key to a connected client over USB serial. VERIFIED (serial, CLI `--info`, firmware 2.7.26).** `security.privateKey` was present in the config the client downloads. Over BLE: **UNVERIFIED** (expected the same, to be checked with a BLE client). This contradicts the plan; see "Contradicts or refines the plan". User decision (2026-10-07): record it and continue Phase 0; design implications decided separately.
- **Node B flash (2026-10-07 01:21 to 01:25). VERIFIED.** `--enter-dfu` bounced back to the app 3 times (bootloader visible as PID `0x0057` product `T1000-E` for about 3 s, no volume) and stuck on the 4th (product changed to `T1000_E`, port, then volume `T1000-E` 2 s later). Same bootloader as A (`0.9.1-5-g488711a`, Board-ID `nRF52840-T1000-E-v1`, S140 7.3.0). Same `cp -X` I/O error, then `firmwareVersion` `2.7.26.54e0d8d`. Then the same three commands as A with `FSTB`; result identical to A (region US, LONG_FAST, `hopLimit` 3, `txPower` 30, CLIENT, `FSTB`/`FSTB`, key pair present after region set, private key in the serial config download).
- **DFU recipe for these units (VERIFIED on both):** `meshtastic --port <p> --enter-dfu`, wait 15 s for `/Volumes/T1000-E/INFO_UF2.TXT`, repeat up to 5 times (the bootloader sometimes exits after ~3 s: a pass shows the product string change from `T1000-E` to `T1000_E`), then `cp -X <uf2> /Volumes/T1000-E/` and ignore the `fcopyfile` I/O error; verify with `--info`. The button methods never worked (Seeed bootloader 0.9.1).

## Step 3: `tools/configure-node.sh`

Usage (the invite and PIN files live in `lora_hw_private/`, never in the repo):

```
tools/configure-node.sh --port /dev/cu.usbmodem101 --crew-file <invite or 64-hex key file, or -> \
    --layout secondary|primary [--owner FSTB --short FSTB] [--ble-pin-file <6-digit file>] [--check-only]
tools/configure-node.sh redact-info < raw-info.txt > docs/node-info-<name>.txt
```

What it applies (all through the meshtastic CLI 2.7.11; equivalent commands):

```
# layout secondary (crew on index 1)                 # layout primary (crew on index 0)
--ch-index 0 --ch-set name "" --ch-set psk default    --ch-index 0 --ch-set name fm<keyId> --ch-set psk base64:<channelPSK>
             --ch-set module_settings.position_precision 0          --ch-set module_settings.position_precision 32
--ch-index 1 --ch-set name fm<keyId> --ch-set psk base64:<channelPSK>   --ch-index 1 --ch-set name LongFast --ch-set psk default
             --ch-set module_settings.position_precision 32         --ch-set module_settings.position_precision 0
# then one transaction (one reboot):
--set device.role CLIENT --set device.rebroadcast_mode ALL
--set lora.region US --set lora.use_preset true --set lora.modem_preset LONG_FAST --set lora.hop_limit 3 --set lora.channel_num 20
--set position.gps_mode ENABLED --set position.gps_update_interval 120 --set position.position_broadcast_secs 120
--set position.position_broadcast_smart_enabled true --set position.broadcast_smart_minimum_distance 25
--set telemetry.environment_measurement_enabled false --set telemetry.environment_screen_enabled false
--set bluetooth.enabled true --set bluetooth.mode FIXED_PIN --set bluetooth.fixed_pin <from PIN file>
# then --set-owner / --set-owner-short if given
```

`lora.tx_power` is not touched (firmware reports 30 for US). Smart broadcast minimum interval left at default (0 = 30 s). The script reads the node first and writes nothing if it already matches; it verifies everything over the API afterwards and exits non-zero on any difference. The PSK is checked by comparing bytes, never printed.

Results:

- **Node B, layout secondary: configured and verified. VERIFIED.** A second run printed "already configured, nothing written" (idempotent).
- **Both nodes, layout crew-only (2026-10-07 02:30 to 02:36): configured and verified by the script. VERIFIED.** Redacted `--info`: `docs/node-info-FSTB.txt` (crew-only). `docs/node-info-FSTA.txt` is still from layout secondary until A is next on the cable.
- **The firmware accepts the 10-character channel name `fm24e06ac2`. VERIFIED** (read back unchanged over the API).
- **The firmware overwrote `position_broadcast_secs` 600 with 3600. VERIFIED, fixed in the script.** First run wrote the config before the channels. At boot, `NodeDB.cpp` (v2.7.26) checks the first channel with a non-zero position precision; if that channel is the public default (PSK `AQ==` and name = preset name), it raises `position_broadcast_secs` to at least 3600 and `broadcast_smart_minimum_interval_secs` to at least 300, and saves that. With the channels written first (public precision 0, crew precision 32), 600 s sticks. Consequence for the app (`NodeConfig`): write channels before the position config, and a node whose positions go on the public channel can never broadcast faster than hourly.
- **Factory defaults seen on 2.7.26 / T1000-E. VERIFIED:** `position_broadcast_secs` 3600, `broadcast_smart_minimum_distance` 100, `gps_update_interval` 120, `position_broadcast_smart_enabled` true, public channel `position_precision` 13, `node_info_broadcast_secs` 10800, `rebroadcast_mode` ALL, environment telemetry off.
- **US LongFast frequency slot is 20 (906.875 MHz).** Computed with the firmware's formula (`RadioInterface.cpp` v2.7.26: djb2 hash of the primary channel name, or of the preset name "LongFast" when the name is empty, mod 104 slots) and pinned with `lora.channel_num 20` so a renamed primary (layout primary, `fm24e06ac2` would hash to slot 88) stays on the public frequency. On-air confirmation: see step 4.
- From source, not yet observed: the periodic position broadcast goes only on the **lowest-index channel with non-zero position precision** (`PositionModule::sendOurPosition()`), not necessarily the primary. Step 4 tests this.
- Also from source: when any default channel exists, device telemetry is held to at least 30 min (`min_default_telemetry_interval_secs`). The position interval is also scaled up with the number of online nodes (`getConfiguredOrDefaultMsScaled`), so in a crowded mesh 600 s becomes longer. **UNVERIFIED** on air.

## Step 4: native position channel spike

Setup: indoors, both nodes on the bench (about 1 to 2 m apart), B moved to a window with sky view. Only one magnetic cable, so one node is on USB (listener: `Tests/Fixtures/real/scripts/listen.py`, log in `lora_hw_private/`) and the other runs on battery with no client connected. Test channel `fm24e06ac2` (throwaway key), channel hash 30; public LongFast hash 8.

### (b) crew channel SECONDARY at index 1, default LongFast PRIMARY (layout `secondary`), 2026-10-07 01:43 to 01:49

Both nodes configured by `configure-node.sh --layout secondary` (public index 0 precision 0, crew index 1 precision 32). Listener on A for 342 s; B on battery at the window, button double-pressed once.

- **A's own position broadcast went out on channel 1 (crew), precision 32, `hop_start` 3. VERIFIED** (A's firmware hands its own outgoing broadcast to the client; 13 satellites, `LOC_INTERNAL`, so A had a fix indoors).
- **B's native GPS position arrived at A on A's channel 1 (crew), `hop_start` 3 / `hop_limit` 3 (direct), precision 32, lat/lon present, SNR 11.25. VERIFIED** (one packet, about 3 min after the double press; nothing from B on channel 0 in the whole window).
- No position from either of our nodes was seen on channel 0 (public). **VERIFIED for this 342 s window**; the firmware source (`PositionModule::sendOurPosition()`) also sends to exactly one channel, the first with non-zero precision.
- B is relaying public LongFast traffic: 3 stranger packets reached A with `relay_node` 149 (`0x95`, B's last byte). **VERIFIED.** So role CLIENT + `rebroadcast_mode` ALL relays the default channel as the plan wants.
- **The firmware hands packets it cannot decrypt to the client. VERIFIED.** Two stranger packets arrived with no `decoded` part and `channel` = 157 and 165 (the channel *hash*, not an index; neither is ours (30) nor LongFast (8)). They had been relayed by a third node (`relay_node` 96) with the hop limit decremented.
- 8 distinct stranger nodes were heard in 342 s (public positions, telemetry, nodeinfo, store-and-forward).

### (a) crew channel PRIMARY at index 0, LongFast SECONDARY at index 1, `lora.channel_num` 20 (layout `primary`), 2026-10-07 01:46 to 01:49

Both nodes reconfigured by `configure-node.sh --layout primary` (the fixed script ran the whole sequence cleanly on both). Listener on B for 94 s; A on battery at the window, button double-pressed 3 times.

- **A's three button pings arrived at B on B's channel 0 (crew), precision 32, `hop_start` 3 / `hop_limit` 3, SNR 8.0 to 10.5, `want_response` true. VERIFIED.** (Button pings ask for replies.)
- B's own position broadcast (echoed to its client) went out on channel 0 (crew). **VERIFIED.**
- Nothing from our nodes on channel 1 (public). **VERIFIED for this 94 s window.**
- **The pinned frequency slot works: B still decodes public LongFast traffic on its secondary channel 1** (a stranger's position and telemetry, `hop_start` 7), relayed by A (`relay_node` 254 = `0xFE`, A's last byte), so A also still relays public traffic with a renamed primary. **VERIFIED.**

### Result

Native positions go out on exactly one channel: the lowest-index channel whose `position_precision` is non-zero. They do **not** have to be on the primary. Both layouts put positions on the crew channel and both keep public traffic flowing and relayed. **VERIFIED on air (one direction each, 4 packets) and in the firmware source.** The plan's branch "if it only goes out on the primary channel" does not apply.

Remaining difference (source: `NodeInfoModule`, `DeviceTelemetry` default to channel index 0; not yet seen on air): with layout `secondary`, the node's NodeInfo (long/short name, public key, hardware model) and device telemetry (battery, channel utilisation) go out on the **public** channel; with layout `primary` they stay on the crew channel.

### Layout decision

**CURRENT DECISION (user, 2026-10-07 02:28; confirmed 02:52 as the only layout the app supports): layout `crew-only`.** See "Current layout decision: crew-only" near the top for the full statement and reasons. The two entries below are kept for the record.

**SUPERSEDED. Decision (user, 2026-10-07): layout `primary`** (crew channel PRIMARY at index 0, LongFast SECONDARY at index 1, `lora.channel_num` 20), so names and telemetry stay off the public channel. Superseded after step 5: direct packets on channel 0 were re-routed to the public channel.

**SUPERSEDED. Decision revised (user, 2026-10-07, after step 5): layout `secondary`** (public LongFast PRIMARY at index 0 with position precision 0, crew channel SECONDARY at index 1 with precision 32), because with the crew channel at index 0 direct packets cannot be pinned to it (step 5). Accepted cost: NodeInfo and device telemetry go out on the public channel, so node names should not identify people. Superseded minutes later by `crew-only`, because the user wants nothing of ours readable on the public channel except an SOS.

**Decision final (user, 2026-10-07 02:28): layout `crew-only`.** The node holds only the crew channel (index 0, precision 32); nothing the node sends on its own (position, NodeInfo, device telemetry, replies) is readable by strangers. The user does not want any info broadcast publicly except an SOS. For an SOS the app adds the public channel at index 1, sends, and removes it. Reasons: direct packets on channel 0 are re-routed (step 5) unless channel 0 is the only channel; NodeInfo and telemetry always go to index 0; with no public default channel the firmware's default-channel limits do not apply. Relaying depends on the shared frequency (`lora.channel_num` 20, LongFast) and `rebroadcast_mode ALL`, not on holding the public channel (Meshtastic docs; on-air check below).

### Crew-only and the SOS channel (node A on USB, 2026-10-07)

- `configure-node.sh --layout crew-only` on A: wrote channel 0, removed channel 1, verified (600 s interval kept, no channels above 0). Second run: "already configured, nothing written". **VERIFIED.**
- A in crew-only, 90 s: 7 packets reached the client, 4 decoded (crew channel only), 3 undecodable (strangers on LongFast). **VERIFIED:** a crew-only node still hears public traffic on the shared frequency.
- Adding the public channel at index 1 over the API (`writeChannel`, as an app would): returned in 0.21 s, **no reboot** (port stayed, no disconnect), and public packets were decoded on channel 1 right away. **VERIFIED** over USB.
- Removing it (`deleteChannel(1)`): 0.32 s, port stayed, back to crew-only decoding. **VERIFIED.** One `connection.lost` event was logged at that point, most likely from closing the previous session in the test script: **UNVERIFIED.**
- The same over BLE, and an actual SOS text on the public channel: **UNVERIFIED** (no test SOS sent to strangers).
- Script: `lora_hw_private/sos_channel_test.py` (outside the repo).
- **A crew-only node still relays strangers' packets. VERIFIED** (2026-10-07 02:41 to 02:51, both nodes crew-only). B on USB (listener), A on battery near B, no client. In 600 s B received 13 stranger packets from 10 different origins with `relay_node` 254 (`0xFE`, A's last byte), at RSSI -26 to -34 dBm (only A is that close). B could not decode them (channel hashes 8 = LongFast and 165), and A cannot either: it relayed them without the key, as `rebroadcast_mode ALL` promises. A's own position broadcast reached B on channel 0 (crew) only. (The last byte alone could match another node ending in `0xFE`; the signal strength rules that out here.)
- Note: the cable was on B for this run, not on A as planned, so the position request in this run went from B to itself and was answered locally with `NO_RESPONSE` (not a radio result). The crew-only ping is in step 5.

## Step 5: position request with no client on the target

Crew-only ping: **pending** (next run, see below once recorded).

### Layout `primary` (SUPERSEDED layout)

Setup: layout `primary`. B at the window on battery, no USB, no BLE client ever paired. A on USB.

- 01:57:24 `meshtastic --port /dev/cu.usbmodem101 --timeout 60 --request-position --dest '!0a655e95' --ch-index 0`: answered in 2.8 s with `Position received: (unknown) position disabled` (no lat/lon, `precision_bits` 0). **VERIFIED** (CLI output).
- 01:57:57 and 01:59:28, same command: `Timed out waiting for position` after 60 s. **VERIFIED.** Explained by the firmware: a node answers at most one position request every 3 minutes (`PositionModule::allocReply`, v2.7.26: "Skip Position reply since we sent a reply <3min ago", all roles except LOST_AND_FOUND).
- 02:01:52 instrumented request (`Tests/Fixtures/real/scripts/request_position.py`, channel 0, 90 s wait, more than 3 min after the first): **no reply. VERIFIED.** B was alive and in range the whole time (A heard stranger packets relayed by B at SNR 10.5 to 11).
- **Cause: a direct packet "on channel 0" is sent on whatever channel the destination was last heard on.** `Router.cpp` (v2.7.26) `send()`: `if (!p->channel && !p->pki_encrypted && !isBroadcast(p->to)) p->channel = node->channel;` (0 is indistinguishable from "no channel requested"). A's NodeDB had B at **channel 1** (public LongFast) because A had just heard B send a NodeInfo reply to a stranger (`!2b99d25e`) on the public channel. B's public channel has `position_precision` 0, so B sends no position (or one with the coordinates stripped, which matches the first "position disabled" reply; that exact path is **UNVERIFIED**). Position and routing packets are never PKI-encrypted (`Router.cpp` excludes `POSITION_APP`, `ROUTING_APP`, `NODEINFO_APP`, `TRACEROUTE_APP` from PKI), so PKI is not involved.
- **Consequence:** with the crew channel at index 0, a client cannot direct a position request (or any DM) over the crew channel; the firmware picks the channel. With the crew channel at index 1 (layout `secondary`) a client sets `channel` 1 explicitly and the override does not apply (from source; on-air test pending).
- Also seen: **B sends its NodeInfo (name, public key) to strangers on the public channel when they ask, even in layout `primary`. VERIFIED** (`NODEINFO_APP` from B to `!2b99d25e`, channel 1, `want_response` true). So "names stay private" in layout `primary` is only partly true.

### Step 5 again, layout crew-only (2026-10-07 02:52)

Both nodes crew-only. B on USB sent the request; A on battery at the window, no client. Roles are reversed from the first run because the cable was on B; the firmware path is the same.

- `request_position.py --port /dev/cu.usbmodem101 --dest '!f1b1cefe' --channel 0 --wait 90`: **A answered in 1.66 s** on channel 0 (crew) with a full position (`precision_bits` 32, lat/lon present, 13 satellites), `request_id` = our packet id. **VERIFIED.** Log: `lora_hw_private/step5-crewonly.jsonl`.
- So in crew-only, the native "where are you?" request works with no phone on the target. The re-routing seen in layout `primary` cannot happen: channel 0 is the only channel.
- Original direction, 03:07: A on USB asked B (on battery at the window, no client, no BLE ever): **B answered in 2.10 s** on channel 0, `precision_bits` 32, lat/lon present. **VERIFIED.** Log: `lora_hw_private/step5-crewonly-AtoB.jsonl`.
- The 3-minute reply throttle still applies (from source and the first run; not re-measured in crew-only).
- Earlier attempt at 02:41 is void: the cable was on B, so B asked itself and its own firmware answered `NO_RESPONSE` in 0.15 s (`from` = `to` = B, no hop data).

## Step 6: payload size and want_ack (2026-10-07 02:56 to 03:06)

Setup: layout crew-only on both. A on USB sends; B on battery at the window, no client (receiver). Packets: `portnum` 256 (PRIVATE_APP), `channel` 0 (crew), `hop_limit` 3, `want_ack` true, one at a time, waiting for the result before the next. Payloads up to 231 bytes are real text envelopes sealed with `tools/ref_python` (from_node = A); 232 is the 180-character text envelope (the spec's worst case); 233 and up are random bytes, since no valid envelope is that long. Script: `Tests/Fixtures/real/scripts/payload_test.py`; log with the exact bytes: `lora_hw_private/step6.jsonl`. Every sealed envelope sent opens with `open_envelope` in the Python reference (VERIFIED).

| Payload bytes | Broadcast (`to` = all) | Direct message to B (PKI) |
| --- | --- | --- |
| 100 | delivered: implicit ack after 4.4 s | delivered: ACK from B after 2.7 s |
| 200 | 1st try: `MAX_RETRANSMIT` after 29.8 s (no rebroadcast heard in 3 sends); 2nd try: implicit ack after 5.9 s | delivered: ACK from B after 3.3 s |
| 219 | | **delivered: ACK from B after 3.4 s** |
| 220 | | `TOO_LARGE` from A after 0.1 to 0.3 s (2 tries) |
| 221 | | `TOO_LARGE` |
| 231 | **delivered: implicit ack after 21.2 s** | |
| 232 | `TOO_LARGE` from A after 0.1 to 0.3 s (3 tries) | `TOO_LARGE` |
| 233 | `TOO_LARGE` | |
| 236, 239 | **no answer at all** (dropped silently) | |

All results **VERIFIED** (firmware 2.7.26, T1000-E).

**Payload ceiling (contradicts the spec, see "Contradicts or refines the plan"):**
- **Broadcast: 231 bytes**, not 233. The node adds a 2-byte `bitfield` field to every packet it originates (`Router.cpp` `perhapsEncode`, v2.7.26). The encoded `Data` (portnum 256 = 3 bytes, payload tag + 2-byte length + N, bitfield 2) must be at most 255 - 16 = 239 bytes, so N ≤ 231. The spec's 180-character text seals to 232 bytes and **cannot be sent**.
- **Decision (user, 2026-10-07, after step 6): the text cap becomes 160 UTF-8 bytes, so the largest text envelope is 212 bytes**: 19 bytes under the broadcast ceiling and 7 under the DM ceiling. The spec and code change in Phase 2c; this section only records the measured limits.
- **Direct message: 219 bytes.** A DM on a non-excluded port is PKI-encrypted whenever the node has the destination's public key, adding 12 bytes (`MESHTASTIC_PKC_OVERHEAD`). Without the destination's key, the firmware refuses the DM (`PKI_SEND_FAIL_PUBLIC_KEY`; source, not tested).
- **Above 233 bytes the node drops the packet without any answer**: the `payload` field is limited to 233 bytes when the node decodes a `ToRadio` from the client. A client waiting for a result would wait forever, so the client must enforce the limit itself.
- `TOO_LARGE` comes back as a `ROUTING_APP` packet `from` our own node, with `request_id` = our packet id, within 0.3 s.
- **Our own PRIVATE_APP sends are not echoed to the client** (0 of 13), unlike the firmware's own position broadcasts.

**What `want_ack` means (observed, plus `ReliableRouter.cpp` / `NextHopRouter.h` v2.7.26):**
- **Broadcast:** the sending node transmits, then up to 2 retransmissions (`NUM_RELIABLE_RETX` 3 in total). If it hears **any** node rebroadcast the packet over LoRa, it stops and hands the client a `ROUTING_APP` packet with `error_reason` NONE, `request_id` = packet id, **`from` = our own node** (an *implicit ack*). If it hears none, the client gets `MAX_RETRANSMIT` (about 30 s with one neighbour). An implicit ack only means "some node repeated it", possibly a stranger: **not** proof that a crew member received or decrypted it. A `MAX_RETRANSMIT` does not prove non-delivery either: the 200-byte broadcast may well have reached B even though A did not hear B repeat it. Crew delivery must come from our own receipts (spec section 11).
- **Direct message:** the destination sends a real routing ACK: `ROUTING_APP`, NONE, `request_id` = packet id, **`from` = the destination**. Seen within 2.7 to 3.4 s, direct from B. If a relay is heard repeating the DM first, the sender also produces an implicit ack (`from` = our node) and stops retransmitting; the real ACK still follows from the destination (source; not seen here, since B is a direct neighbour). The client tells them apart by `from`. If neither arrives: `MAX_RETRANSMIT`. Text DMs get an ACK that itself wants an ACK; other ports, including PRIVATE_APP, get a plain ACK.
- Errors decided locally (`TOO_LARGE`, PKI errors) arrive at once, `from` our own node.

## Step 7: real captures (2026-10-07 03:07 to 03:19)

A on USB, crew-only; B on battery at the window. Three captures in `Tests/Fixtures/real/`, described in its `README.md`:

- `handshake-and-traffic/`: `meshctl record --duration 150` (serial). Full config download plus live traffic. **VERIFIED:** `meshctl record` works against a real node over serial (102 messages); its redaction zeroed the private key, PIN and crew PSK.
- `admin-write/`: `scripts/record_admin.py` (taps the Python library; `meshctl` has no admin writes). `get_config_request` (session key), `begin_edit_settings`, `set_module_config(telemetry)` with the current values, `commit_edit_settings`; the node rebooted and `configure-node.sh --check-only` afterwards found nothing changed. **VERIFIED.** Observed: the library sent `begin_edit_settings` before the session passkey arrived, without a passkey, and the transaction still committed; the later writes carried the 8-byte `session_passkey` from the `get_config_response`.
- `position-request/`: one native position request from A to B and B's answer (2.1 s, `request_id` matching). A request at 03:16:27, about 3 minutes after B's previous answer, got no reply (consistent with the 3-minute throttle; exact timing UNVERIFIED, raw capture kept privately).
- Privacy (user decision, 2026-10-07): committed copies have every coordinate set to 0 (fields kept), undecrypted payloads zeroed (public LongFast uses a known key), strangers' names replaced, debug text removed (the firmware logs coordinates in plain text, e.g. in `[GPS]` lines). Raw captures stay in `lora_hw_private/cap/`. Checked with `check_secrets.scan_capture` on every frame plus a coordinate and name scan: clean.
- Also seen: when a serial client asks for config, the firmware logs "Disable NRF52 bluetooth" (T1000-E, 2.7.26), so **BLE is off while a USB serial client is connected**. Relevant for the live BLE smoke test: unplug USB first. UNVERIFIED beyond the log line.

## Step 8: battery on A (2026-10-07)

Only one cable, and a node on USB is charging, so drain is measured with A unplugged between two readings. In the redo (the result), B also listened on USB to A's 30-minute battery reports (user decision). The first attempt (night, below) was abandoned.

- First attempt. **Start, 03:21:54 PDT, A on USB:** `batteryLevel` 101 (the firmware's "external power" value, not a percentage), voltage 4.193 to 4.195 V (a full cell). **VERIFIED.**
- **A unplugged at 04:53:22 PDT** (port disappeared; `lora_hw_private/battery-A.log`). The device then on the cable was B, identified by USB serial `810FB3B9ABA6098D` without opening the port. B was only powered over USB, with no client connected and no settings changed. A runs on battery, crew-only, GPS on, no client, positions every 600 s or 25 m. Device telemetry broadcasts were off on A during this run (factory setting, confirmed when A was re-read at 05:17).
- **Redo, 2026-10-07 afternoon (final settings, including device telemetry every 1800 s).** A crew-only, GPS on, no client, indoors near a window, about 40 public nodes in range (A relays them). B on USB as a listener only (no settings changed, no BLE), logging A's broadcasts with `Tests/Fixtures/real/scripts/listen.py` (raw log with coordinates: `lora_hw_private/battery-A-listen-B.jsonl`; times in `lora_hw_private/battery-A.log`).
  - Start, 14:48:42 on USB: `batteryLevel` 101 (external power), 4.145 V, settings check "already configured". Unplugged 14:49:59.
  - A's own battery reports, received over the air by B on channel 0, exactly 1800 s apart: 15:14 94% 4.104 V; 15:44 93% 4.094 V; 16:14 93% 4.087 V; 16:44 92% 4.081 V; 17:14 92% 4.072 V. The listener stopped at about 17:35 (process gone; most likely the Mac slept).
  - End: plugged in 19:50; A's own NodeDB `deviceMetrics` read at once: 87%, 4.024 V, `uptimeSeconds` 28874, i.e. measured at about 19:44, 4 h 55 min on battery. A second read 4 s later returned an older stored value (93%, uptime 14470 = the 15:44 report) and is ignored.
  - **Result: 94% to 87% in 4.5 h (15:14 to 19:44), about 1.5% per hour (1%/h early, 2%/h later; the firmware's percentage comes from a non-linear voltage curve). VERIFIED.** Extrapolated, roughly 2.5 to 3 days from full with no phone connected: **UNVERIFIED** (single run, indoors, never run to empty; a BLE phone connection, more GPS movement or a busier mesh will drain faster).
  - **Device telemetry on air: VERIFIED.** A's battery reports went out on the crew channel every 1800 s and B decoded them; B's own reports also went out on channel 0.
- Earlier attempt (superseded): postponed by the user at 05:15 on 2026-10-07. A was plugged back in at about 05:17 to apply the device telemetry settings, so that run measured nothing; replaced by the redo above.

## T-Echo Plus (R), 2026-10-07 20:21 to 20:55

LILYGO T-Echo Plus, the plan's relay and debug node. Flashed and configured the same as A and B, then checked on air.

- **Identity. VERIFIED:** USB serial `48A770E367B538F1`, node `!5c276bfd` (num 1546103805), owner `FSTR`/`FSTR`, `hwModel` `T_ECHO_PLUS`, firmware `2.7.26.54e0d8d`. Redacted `--info`: `docs/node-info-FSTR.txt` (raw: `lora_hw_private/R-info-final.raw.txt`).
- **It arrived in bootloader mode**, so the factory firmware was never read. The Mac saw it as a Nordic device, product "T-Echo v1" / "T_Echo v1", and macOS reported the disk as unreadable until it mounted as `/Volumes/TECHOBOOT`.
- **Bootloader: UF2 0.6.1-2-g1224915, dated Oct 13 2021, Board-ID `nRF52840-TEcho-v1`, SoftDevice S140 6.1.1. VERIFIED** (`INFO_UF2.TXT`). Older than the T1000-Es' 0.9.1; the next flash should not assume the same DFU behaviour.
- **Flash. VERIFIED:** `firmware-t-echo-plus-2.7.26.54e0d8d.uf2`, taken from the official `firmware-nrf52840-2.7.26.54e0d8d.zip` (sha256 `69ae5c1f...078de5b2`, matching GitHub's release digest), copied onto the bootloader drive. `cp` printed `fcopyfile failed: Input/output error` and the volume vanished, the same as the T1000-Es, and the node came back running 2.7.26 as product "TTGO_eink". File kept in `lora_hw_private/fw/`.
- **Region and config. VERIFIED:** region set to US (key pair appeared), then `configure-node.sh --layout crew-only --owner FSTR --short FSTR`. It came up at factory defaults (region unset, one public channel, precision 13, broadcast 3600 s, smart distance 100 m, `channel_num` 0, BLE `RANDOM_PIN`, device telemetry off) and the script's check after writing passed with no differences. Environment telemetry was already off.
- **On air. VERIFIED:** listening on R for 75 s (`lora_hw_private/techo-listen.jsonl`, coordinates, kept private), R decoded B's position (`!0a655e95`, channel 0) and A's (node num 4054961918, channel 0), sent its own position and device telemetry on channel 0, and received 3 undecryptable stranger packets (channel hashes 8 and 10), so it is on the shared frequency and relays.
- **Not done:** battery drain (the plan wants it compared with the T1000-E), anything over BLE, the screen contents, and the multi-hop test (Phase 4: A and B out of range with R between them).
- **Same USB caveat as the T1000-E (assumed, not re-tested here):** a USB serial session makes the node refuse BLE pairing until it reboots with the cable unplugged.

## Bluetooth messaging (all three nodes, 2026-10-07 21:05)

All three nodes rebooted with the cable unplugged first (the USB-session pairing lock, live-session finding F5). No USB client was connected during this.

- **Scan. VERIFIED:** `meshctl ble-scan` found `FSTR_6bfd` (-43 dBm), `FSTB_5e95` (-51) and `FSTA_cefe` (-53).
- **Crew text over BLE, end to end. VERIFIED**, timed from the logs:
  - B's `meshctl watch --ble` reached `ready` at 21:08:41, about 7 s after connecting.
  - A queued `0x660df1e82ce51b0d` ("phase0 ble crew ping 2") at 21:09:07.391, handed it to the node at 21:09:07.685 (0.3 s), and the node reported `heardOnMesh` at 21:09:12.606 (4.9 s after hand-off).
  - B decrypted it at 21:09:10.829, **3.1 s after A handed it off**, 0 hops, SNR 11.0, and sent a receipt.
  - A reported `delivered to !0a655e95` at 21:09:15.757, **8.1 s after hand-off** (the receipt took about 5 s to come back).
  - Pairing dialogs were accepted with the PIN file's PIN. Both connects were Bluetooth only.
- **A bare node cannot deliver. VERIFIED:** the same send with nothing connected to B reached `heardOnMesh` three times and ended `not delivered within 120s`. "Delivered" needs the recipient's app (here `meshctl watch`) to decrypt and send the receipt. The phone app is that peer.
- **Not done over BLE:** a direct (PKI) message, a message relayed through R, and a reconnect after the client drops. R was only confirmed advertising.

## Step 9: design D bench test (2026-10-21 02:34 to 03:45 UTC)

Plan: `docs/per-person-broadcast.md` section 3 (design D: each person has their own channel; the receiving phone decrypts the channel layer itself). FSTA `/dev/cu.usbmodem1301`, FSTB `/dev/cu.usbmodem1401`, Mac only, no phone connected. Raw captures, outputs and the PIN files: `lora_hw_private/designd-2026-10-20/` (kept private; the throwaway keys `keyA`, `keyB` were deleted after the test, so the captures can no longer be decrypted).

- **Starting state.** Both nodes were on channel `fmf8d437aa` with default owner names ("Meshtastic cefe", "Meshtastic 5e95") and BLE PINs matching no PIN file, presumably set by the festy app. No crew file on the Mac produces that channel. The current PINs were saved unprinted (`pin-A.txt`, `pin-B.txt`) and kept through the test. Restore target (Natan, 2026-10-21, "go" on the recommendation): `test-crew.invite`, names FSTA/FSTB.
- **Tooling.** `meshctl` rebuilt from this branch (the old binary dated from 2026-10-14). `decrypt_foreign.py --self-test`: `self-test PASS`. `meshctl send-text --crew-file` takes a `festymesh://` invite, not a raw 64-hex key, so `keyA`/`keyB` were made as invites with the Python reference (`CrewKey.generate`, `encode_invite`).
- **Step 1. VERIFIED:** `configure-node.sh --layout crew-only` with `keyA` on FSTA (channel `fm45f5818a`) and `keyB` on FSTB (`fm76f4c155`). `--check-only` on both: `configure-node: already configured, nothing written`.
- **Steps 2 and 3. VERIFIED:** FSTA recorded 900 s (02:34 to 02:50 UTC) while FSTB ran on battery about 3 to 10 m away with no client. FSTA logged every FSTB packet as `not decoded by the node` and forwarded it to the client anyway. Offline decrypt with `keyB`:
  `summary: decoded by the node 23, decrypted NODEINFO_APP 1, decrypted POSITION_APP 8, decrypted TELEMETRY_APP 1, undecoded, no key 34`
  That is all 10 FSTB packets (positions with `precision_bits=32`, about one per 120 s). The 34 stranger packets (25 senders) stayed undecoded. The AES-CTR nonce (`id u64 LE, from u32 LE, 0u32`) is confirmed on real radio traffic.
- **Step 4. VERIFIED:** FSTA recorded 300 s while FSTB (USB) sent `meshctl send-text "bench d" --crew-file keyB --count 5 --every 20 --wait 5`:
  `summary: decoded by the node 7, decrypted POSITION_APP 3, decrypted PRIVATE_APP 11`
  5 of 5 texts opened (11 envelopes: meshctl resends a text that gets no receipt, and nothing on A's side sends receipts), 0 envelope failures. Every FSTB packet in the capture decrypted.
- **Step 5, run 1 (invalid). VERIFIED cause:** burst 03:00:30 to 03:10:22 UTC, started 40 s after step 4's recording ended: 2 of 40 texts arrived (`q 18/40`, `q 38/40`), and the reconnect delivered only about 5 queued packets. Cause, from source (`SerialConsole.cpp`: `SERIAL_CONNECTION_TIMEOUT (15 * 60) * 1000UL`; `StreamAPI::writeStream` sends every packet while `canWrite`): **after a serial client closes the port, the node treats it as connected for 15 min and keeps draining the to-phone queue into the closed port.** A serial bench test of the queue must leave the node with no serial contact for more than 15 min first (BLE disconnects are seen at once; not tested here).
- **Step 5, run 2. VERIFIED (one run):** no serial contact with FSTA from 03:13:27 UTC; burst `meshctl send-text "q" --crew-file keyB --count 40 --every 15 --wait 5` from 03:29:32 to 03:39:24 UTC; then `record` on FSTA for 90 s. Result: **3 of 40 texts arrived: 17, 18 and 38.** At reconnect the node delivered about 34 packets within 0.2 s (23 strangers, 5 FSTB positions, about 6 the node decoded itself), then the 3 texts at 1 s intervals:
  `summary: decoded by the node 7, decrypted POSITION_APP 6, decrypted PRIVATE_APP 3, undecoded, no key 23`
  So the queue was full (about 32, as N75 says), mostly with strangers' packets and positions, and the envelope texts lost out. Sender side, from meshctl: 36 of 40 texts reached the node (`handedToNode`, up to 5 attempts each, 134 hand-offs in all), 4 never left meshctl (`queued`), and only 1 was heard relayed. **UNVERIFIED:** how many of the 36 FSTB actually put on air (its `airUtilTx` read 10.8% for the hour after run 1, so most were sent, but per-packet airtime throttling was not checked); why 17, 18 and 38 survived rather than the oldest; whether the 3 texts at 1 s intervals came from the queue or a late relay.
- **Step 6. UNVERIFIED:** no position request to a friend's node (no request tool; FSTB's node cannot decrypt A's channel anyway).
- **Step 7. VERIFIED:** both nodes back on `test-crew.invite` (`fm24e06ac2`), owner FSTA/FSTB, PINs unchanged from the starting state; `--check-only`: `already configured, nothing written` on both. `keyA`, `keyB` deleted. Not restored: the app crew `fmf8d437aa` (its key is not on the Mac) and the default owner names; re-join from the festy app.
- **Pass criterion** (steps 3 and 4 decrypt everything FSTB sent while A's capture ran): **met.**

## Sources checked (2026-10-06)

- Meshtastic device page: https://meshtastic.org/docs/hardware/devices/seeed-studio/sensecap/card-tracker/ (read).
- Seeed wiki: https://wiki.seeedstudio.com/sensecap_t1000_e/ (read).
- Firmware channels: `https://api.meshtastic.org/github/firmware/list` (what the official web flasher offers) and `https://api.github.com/repos/meshtastic/firmware/releases`.

### Device facts from the docs (all UNVERIFIED until observed here)

- Meshtastic page: one button, no reset button. Bootloader mode needs the OTAFIX bootloader 2.5 or later: hold the button while powering on for 3 s and a USB drive appears; copy the `firmware-tracker-t1000-e-X.X.X.xxxxxxx.uf2` file onto it. On the bootloader Seeed ships, the button does not reach bootloader mode; use Seeed's procedure or `meshtastic --enter-dfu` over USB.
- Seeed wiki: put the device in DFU mode by holding the button and connecting the charging cable twice quickly (green LED solid, a drive named `T1000-E` appears). Before flashing a new firmware, flash the "erase" UF2 first. Do not use nRF-OTA. Do not flash firmware for any other board (a list of bricking targets is on the wiki).
- Seeed wiki: default BLE pairing code is `123456`. Button: single press powers on. "Reboot" = hold button, connect cable.
- Four pogo pins on the device carry USB, DFU, serial logging and charging, so the magnetic cable should carry USB data. **UNVERIFIED** until step 1.
- Button gestures (Meshtastic page): double press sends an ad-hoc position ping, triple press toggles GPS, quadruple press mutes.

## Firmware: what "stable" is today (2026-10-06)

| Channel | Newest | Notes |
| --- | --- | --- |
| stable (web flasher) | `v2.7.26.54e0d8d` | GitHub names it "Beta", `prerelease=false`, published 2026-06-24 |
| alpha | `v2.8.1.8e6a88d` | GitHub `prerelease=true`, published 2026-10-01 |
| revoked | `v2.8.0.7239fe8`, `v2.8.0.47db0e3` | |

The repo's protobufs are pinned to `v2.8.1` (`proto/meshtastic`, tag exists). No 2.8.x firmware is on the stable channel; 2.8.0 was revoked and 2.8.1 is alpha. **This differs from the plan's assumption** ("stable firmware that matches our pinned v2.8.x protobufs"). See "Contradicts or refines the plan".

## Contradicts or refines the plan

1. **No stable v2.8.x firmware exists.** Stable is `v2.7.26.54e0d8d`; our protobufs are `v2.8.1`. The protobuf diff `v2.7.26..v2.8.1` is large (30 files, +3114 / -556 lines, `module_config.proto` and `mesh.proto` most changed). Mostly additive, but not verified to be wire compatible for the fields we use. **Decision (user, 2026-10-06): flash stable `v2.7.26.54e0d8d`.** Any protobuf mismatch with the pinned `v2.8.1` that shows up in captures goes in this section. **Resolved by the code chat: protobufs re-pinned to `v2.7.26` on 2026-10-07**, matching the firmware.

2. **The node's private key can be read by the client (serial verified, BLE not yet).** The plan ("Corrections to the brief") says "The node's private key can't be read by the phone, so app-layer E2E uses app identity keys kept in the Keychain." On 2.7.26, after the region is set, `config.security.private_key` (32 bytes) comes down in the normal config download. Consequences: `CaptureRedaction` and `check_secrets.py` are right to treat it as a secret; anything that logs or stores the downloaded config (diagnostics, NodeDB persistence) must strip it. Whether this changes the E2E design is the user's call. Paused for the user (2026-10-07).

3. **The layout decision (`primary`) conflicts with the "where are you" ping (step 5).** Direct packets on channel 0 go out on the channel the destination was last heard on, so with the crew channel at index 0 the ping goes on the public channel whenever the friend's node last talked to a stranger, and the friend's node answers with no position. Native position replies are also limited to one per 3 minutes per node. Paused for the user (2026-10-07). **User decided: layout `crew-only`, the only layout the app supports** (no public channel; the app adds it only for an SOS). This also refines plan.md's "keep the public channel relaying": relaying comes from the shared frequency (`lora.channel_num` 20, LongFast), not from holding the public channel (VERIFIED: a crew-only node relayed 13 stranger packets in 10 minutes). plan.md edits are listed for the code chat in the final report.

4. **The envelope ceiling is 231 bytes, not 233 (step 6, VERIFIED).** The spec (section 6) and the code assume `Data.payload` up to 233 bytes, with the 180-byte text sealing to 232 (1 byte of headroom). On firmware 2.7.26 the node adds a 2-byte `bitfield` to every packet it originates, so a broadcast PRIVATE_APP payload of 232 or 233 bytes is refused with `TOO_LARGE`; 231 goes out. **The worst-case text envelope (232 bytes) cannot be sent.** The spec's own open question in section 6 predicted this. DMs, if ever used for envelopes, are limited to 219 (PKI adds 12). **Resolved by the user (2026-10-07): text cap 160 UTF-8 bytes, envelope 212 bytes, fits both ceilings; spec and code change in Phase 2c.** I have not edited `spec/` or the vectors.

## Requests for the code chat

1. **Undecryptable packets reach the client.** `FromRadio.packet` can carry a `MeshPacket` with the `encrypted` payload variant (no `decoded`), and then `MeshPacket.channel` is the 8-bit **channel hash**, not a channel index (observed values 157 and 165 on firmware 2.7.26). `Session` / `NodeLocationSource` / `DeliveryEngine` must not treat `channel` as an index for such packets and should ignore them (or count them for diagnostics). Real examples will be in `Tests/Fixtures/real/`.
2. **Our own outgoing broadcasts come back to the client.** A's own `POSITION_APP` broadcast (from = my node, `hop_start` 3, no `rx_snr`) was delivered to the connected client. `NodeLocationSource` can use this as "my position" and must not count it as a received packet. Our own `PRIVATE_APP` sends do **not** echo (0 of 13, step 6), so don't wait for an echo to confirm a send.
3. **`NodeConfig` must write channels before the position config** (see step 3: otherwise the firmware raises `position_broadcast_secs` to 3600 at the next boot and saves it).
4. **`NodeConfig` supports `crew-only` only** (crew channel PRIMARY at index 0, every other channel removed; `lora.channel_num` 20). The full write plan is "Settings applied by configure-node.sh" (crew-only rows).
   - SOS mode adds the public channel at index 1 with `writeChannel` and removes it with `deleteChannel`. That took about 0.2 to 0.3 s over USB with no reboot; over BLE it is UNVERIFIED.
   - No direct pings while the public channel exists.
   - On every connect, detect and remove any channel beyond index 0, deleting from the highest index first, because deletion shifts later channels up.
   - Reasons for one layout: see "Current layout decision: crew-only".
5. **SOS channel:** add the public channel at index 1 (`name` `LongFast`, PSK `AQ==`, `position_precision` 0) with a channel write (`AdminMessage.set_channel`, what `writeChannel` sends), send the SOS on channel 1, then remove it (`deleteChannel(1)`). Over USB both took 0.2 to 0.3 s with no reboot (VERIFIED); over BLE UNVERIFIED.
6. **Deleting a channel shifts every later channel down one index** (the Python CLI rewrites them; the firmware has no gaps in practice). Delete from the highest index down, and re-read channel indexes after any delete.
7. **No direct pings while the SOS channel is present.** Direct packets on channel 0 can be re-routed to the channel the destination was last heard on (step 5), which can be the public channel while it exists. Also: native position replies are throttled to one per 3 minutes per node, so a missing answer is not proof of "out of range".
8. **Device telemetry: `device_telemetry_enabled` true, `device_update_interval` 1800** (plan decision, 2026-10-07; `ModuleConfig.TelemetryConfig` fields 14 and 1). The factory reset leaves them at false / 2147483647 ("never"), so `NodeConfig` must write both. In crew-only they go out on the crew channel (index 0). The firmware also sends device metrics to the connected client every minute regardless. `configure-node.sh` now does the same, and both Phase 0 nodes have it (applied 05:12 / 05:18). So the live session's NodeConfig check should find B already matching the plan.
14. **BLE PIN rule** matches `NodeConfig`: `configure-node.sh` now requires `--ble-pin-file` with 6 digits from 100000 to 999999, not 123456 (a leading zero would pair as 5 digits, since the firmware stores the PIN as a number). Suggestion for the code chat (not a Phase 0 finding): generate a random PIN per node and keep it in the phone's Keychain rather than any fixed app-wide PIN, which anyone could extract from the app.
9. **Payload limits (step 6):** refuse to send a broadcast PRIVATE_APP payload above **231 bytes**, or a DM above **219**, before writing to the node. Above 233 the node drops the `ToRadio` without any answer, so the `DeliveryEngine` would wait forever. `TOO_LARGE` arrives as `ROUTING_APP` `from` our own node with `request_id` = packet id, within 0.3 s; treat it as permanent (no retry).
10. **Ack semantics:** for a broadcast with `want_ack`, `ROUTING_APP` NONE `from` our own node is an implicit ack (some node repeated it, maybe a stranger), and `MAX_RETRANSMIT` (about 30 s) means no repeat was heard, not that nobody received it. Neither is crew delivery; only our receipts are. For a DM, `from` = destination is the real ACK; `from` = us is an implicit ack from a relay.
11. **Admin writes need the session passkey** from a `get_config_response` (8 bytes in `session_passkey`; the Python library gets it with a `get_config_request` first). `Tests/Fixtures/real/admin-write/` has the full real sequence: `begin_edit_settings`, `set_module_config`, `commit_edit_settings`, each `ADMIN_APP` to our own node with `want_response`, each answered by `queue_status` and a `ROUTING_APP` NONE from our own node, then a reboot (the port drops). `begin_edit_settings` without a passkey was accepted.
12. **The T1000-E turns BLE off while a USB serial client is connected** (firmware log "Disable NRF52 bluetooth" on `want_config_id`). For the live BLE test, nothing may be connected over USB. Seen once, in the log only.
13. **Real captures are in `Tests/Fixtures/real/`** (README there). Coordinates read 0 because they are blanked, and `meshctl decode` shows "position without a fix": tests must not treat lat/lon 0 in these fixtures as real data. The undecrypted packets keep their length and channel hash but have zeroed bytes.

## UNVERIFIED list

- Everything in "Device facts from the docs" above.
- Whether the firmware sends `security.private_key` to a client over **BLE** (over serial it does: VERIFIED). The BLE fixed PIN is also in the serial config download (VERIFIED, value is the documented default).
- Meshtastic Python library 2.7.11 (CLI in `/Users/natanzamanzadeh/.venvs/meshtastic`) against firmware 2.7.26 and, if used later, 2.8.x.
- Everything over **BLE**: SOS channel add/remove, config writes, the private key and PIN in the config download, pairing. All Phase 0 work was USB serial; B is reserved for the live BLE test.
- An actual SOS message on the public channel (none was sent to strangers).
- Real battery life to empty, and drain with a BLE phone connected (step 8 measured about 1.5%/h over 5 h indoors with no client; the 2.5 to 3 day figure is an extrapolation).
- The 3-minute position-reply throttle in crew-only (seen once, consistent; not timed precisely).
- The position interval being scaled up in a crowded mesh (about 40 nodes heard here); the 600 s interval was set and kept, but the actual spacing on air was not measured.
- The DM implicit-ack path through a relay (B was always a direct neighbour).
- That a PKI DM to a node whose public key is unknown is refused with `PKI_SEND_FAIL_PUBLIC_KEY` (source only).
- Firmware-sent NodeInfo replies to strangers in crew-only (the node cannot decode their requests, so it should never answer; not observed either way).
- "Disable NRF52 bluetooth" while a serial client is connected (one log line).
- Outdoor range, and anything with more than one hop between our nodes.
- Design D (step 9): how many of the 40 queue texts FSTB actually put on air; BLE disconnect versus serial for the to-phone queue; a position request to a friend's node.
- T-Echo Plus (R): battery drain, anything over BLE, the screen contents, and the multi-hop relay test (Phase 4). Its bootloader (UF2 0.6.1, 2021) differs from the T1000-Es'.
