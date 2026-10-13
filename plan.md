# Meshtastic mesh prototype: plan

Source of truth for the lora_project. Copied from the approved Cursor plan (`meshtastic_mesh_prototype_bd3650c8`); this file is now the live copy. Update the Progress log at the end of every session.

## Status

| Phase | State |
| --- | --- |
| Hardware order | pending (user) |
| Toolchain | done 2026-10-05 |
| Scaffold (p0-scaffold) | done 2026-10-05 |
| Phase 0 hardware bring-up | done 2026-10-07 except battery (hardware chat, `docs/hardware.md`): steps 1 to 7 VERIFIED on two T1000-E at 2.7.26 over USB serial (flash, `configure-node.sh`, position channel spike, position request with no client, payload ceilings 231/219, real captures). Layout `crew-only`, the only layout the app supports. Step 8 battery postponed to 2026-10-08 |
| Phase 1 transport + session | 1a done 2026-10-06 (framer, mock, serial, session, meshctl; software only); 1b done 2026-10-07 (BLE seam, `CoreBluetoothCentral`, `BLETransport`, iOS restore entry point, `meshctl --ble`/`ble-scan`; software only, nothing has opened real Bluetooth); BLE transport verified live on two T1000-E 2026-10-07 (`docs/live-session.md`) |
| Phase 2 crew protocol + crypto + spec | 2a done (spec, vectors, crypto, QR, replay window; Swift + Python); spec Draft 2 (derived channel PSK, strict decoding, threat model) 2026-10-07; 2b done 2026-10-07: receipts, retry/backoff, persistent queue, `LocationSource` selector (Phase 1a, spec section 11) plus `NodeConfig` (layout crew-only, SOS, connect guard, direct-packet guard; spec section 13 provisional until Phase 0 signs it off; software only); 2c done 2026-10-07: payload limits from Phase 0 (text cap 160 bytes, envelope 212, send limits 231 broadcast / 219 direct, `TOO_LARGE` permanent), required BLE PIN, crew-match gate on connect, discard reboot for a failed transaction, device telemetry 1800 s (spec Draft 4; software only); open: roster store (node number to member, conflict handling); live session 2026-10-07 (NodeConfig, payload limits, send gate, discard reboot on real nodes; results and findings F1 to F5 in `docs/live-session.md`, N16 to N30 in `decisions.md`); spec Draft 6 (2026-10-07): crew-channel rule, SOS precondition and cancel rules, text expiry for every unfinished text; N24/N25 decided, not yet implemented; spec section 13 still provisional |
| Phase 3 demo app | logs batch (P3-14: typed redacted event log, error snapshots, Logs section on the Status tab) built 2026-10-12, exit-reviewed and fixed 2026-10-12 (os.Logger mirror removed, user), Simulator Logs UI check passed and two bugs from it fixed 2026-10-13 (`3fbbe06`), phone acceptance pending; GPS status batch (P3-18: node GPS line, Fix GPS, broadcast 120 s) built and exit-reviewed 2026-10-12, phone and node acceptance pending; chat UI batch (P3-17) built 2026-10-09, exit-reviewed with interop option (a), read-receipt toggle and failure cards 2026-10-12, phone acceptance pending; chat 1 and 2 done 2026-10-08, supervised hardware run done 2026-10-08 (phone and two nodes, in the house only; 12 findings, minor ones fixed, rest in decisions P3-10 to P3-13; long range/outdoor/multi-hop deferred to Phase 4): App/ (SwiftUI, XcodeGen) with pairing, crew create/join by QR or pasted link, node setup through `NodeConfigExecutor` (check-only, then apply, ids only), map, texts with delivery states, status panel, airtime policy (retry and ping limits; the node's broadcast interval is NOT raised, decision P3-1), persistence (Keychain + files, P3-2), SOS UI (fixed plain text, hold-to-confirm), debug Simulated node mode. Hardware results: docs/phase3-hardware-session.md; what was not run stays UNVERIFIED |
| Phase 4 field | pending |

# Meshtastic Mesh Prototype (standalone, festy-ready)

## Key decisions

Moved to `decisions.md`.

## First hardware set (about $150, 915 MHz US versions)

| Qty | Device | Role |
|---|---|---|
| 2 | SenseCAP Card Tracker T1000-E for Meshtastic (about $40 each) | Crew trackers; the two ends of the multi-hop line |
| 1 | LILYGO T-Echo Plus, 915 MHz (about $69; BME280 version is fine, leave environment telemetry off) | Debug screen, middle relay, later the basecamp relay. 2400 mAh battery, 1/4-inch tripod mount |

- Also needed: two iPhones (or one phone plus a Mac with USB running `meshctl` for the second end), a USB-C cable for each node, and a power bank each.
- **Why T1000-E:** the MeshTracker X1 was not available to buy when the first set was ordered. The T1000-E is proven in the field. Its limits are single-band GPS (expect worse accuracy in crowds), a 700 mAh battery, a small internal antenna, and a proprietary magnetic charging cable (buy spares).
- **Swap in the X1 later:** when available, add one or two X1s ($50, dual-band L1+L5 GPS, 1100 mAh, USB-C, IP66) and run the same Phase 4 tests. Its claims (accuracy CEP50 of 3 m or less, CEP95 of 10 m or less, up to 5 days of battery, 8 km line-of-sight) are Seeed's and unverified. It is new (July 2026) with a new LR2021 LoRa chip, so check Meshtastic release notes first.
- **Why T-Echo Plus over the regular T-Echo or a Heltec V4:** about 3 times the battery for the same price, enclosed with GPS built in, and the same nRF52840 family as the trackers. It is thicker and heavier than the regular T-Echo (no official weight published), which doesn't matter for a relay and debug node. A Heltec V4 draws roughly 10 times the current and is only worth it as a plugged-in repeater.
- **Not yet bought:** repeater or basecamp hardware (Heltec V4 or T114, RAK, Station G2). Add later if needed.
- **Location comes from the node's GPS whenever a node is paired; the phone's GPS is used only when there is no node.** This keeps the phone's GPS off all day. See "Location source" below.
- **Stack: native Swift package + spec, not React Native, Flutter, KMP or Rust.** `festy_app` is SwiftUI + Firebase (iOS 17+). The BLE and backend layer differs per OS no matter what, so the only shared contract is the over-the-air envelope format and crypto. That lives in `spec/PROTOCOL.md` + `spec/vectors/*.json`, checked by a Python reference implementation, so a future Kotlin client can match it byte for byte.
- **UI-agnostic core.** `MeshKit` has no SwiftUI. It exposes `AsyncStream`s and plain `Sendable`/`Codable` value types (matching the FestyCore conventions: `Int64` ms timestamps, `lat`/`lng` doubles). The demo app can be thrown away.
- **Dependencies:** `SwiftProtobuf` (same as the official Meshtastic iOS app) and Apple `CryptoKit`. festy_app requires approval before adding any SPM package, so `SwiftProtobuf` gets flagged at integration time.
- **Corrections to the brief:**
  - BLE service `6ba1b218-15a8-461f-9fa8-5dcae273eafd`; ToRadio (write) `f75c76d2-129e-4dad-a1dd-7866124401e7`; FromRadio (read) `2c55e69e-4993-11ed-b878-0242ac120002`; FromNum (notify) `ed9da18c-a800-4f66-a670-aa7547e34453`.
  - The flow is: request MTU 512, send `want_config_id`, drain FromRadio until it returns empty, then subscribe to FromNum.
  - Hop limit: keep it at 3 (the default), not 7. Seven hops floods a crowded festival channel.
  - **Corrected 2026-10-07 (Phase 2b):** the node's private key *can* be read by a connected client. Phase 0 VERIFIED that the firmware sends `config.security.private_key` to a serial client in the config dump, and the firmware source sends the same dump to every client API (`PhoneAPI.cpp` line 399), so BLE very likely gets it too (UNVERIFIED on air). Decision: no design change. App-layer E2E still uses app identity keys kept in the Keychain, never the node key; MeshKit never stores the security section (`Session` drops it), recordings and logs keep redacting it (`CaptureRedaction`), and nothing persists it. Meshtastic 2.5+ already encrypts DMs with per-node keys (PKI), so DMs use that first. App-layer DM ECDH is optional, later work.
  - Payload budget (measured in Phase 0 on 2.7.26, `docs/hardware.md` step 6): at most 231 bytes for a broadcast and 219 for a direct (PKI) packet; above 233 the node drops the packet silently. The old "about 233" figure ignored the 2-byte bitfield the firmware adds and the 12 bytes of PKI overhead.
  - Docs: [Client API](https://meshtastic.org/docs/development/device/client-api/), [protobufs](https://github.com/meshtastic/protobufs), [JS SDK](https://github.com/meshtastic/web) (reference only).

## Architecture

```mermaid
flowchart LR
  subgraph phone [Phone app]
    UI["Demo UI (SwiftUI, disposable)"]
    Core["MeshKit: Session, Policy, Crypto, Codec"]
    Transport["MeshTransport protocol"]
    BLE["BLETransport (CoreBluetooth)"]
    Serial["SerialTransport (macOS USB, for desktop tests)"]
    Mock["MockTransport (tests)"]
  end
  Node["Node as radio modem: RF, routing, dedupe, fallback GPS"]
  Mesh["915 MHz mesh, hop limit 3"]
  UI --> Core --> Transport
  Transport --> BLE --> Node
  Transport --> Serial --> Node
  Transport --> Mock
  Node --> Mesh
```

## Location source

```mermaid
flowchart TD
  start{"Node paired and connected?"}
  start -->|yes| nodeGps["Node GPS: node broadcasts its own position natively on the crew channel. Phone GPS stays off."]
  start -->|no| phoneGps["Phone GPS (CoreLocation). In festy: the existing Firebase live path. No mesh without a node."]
```

- **The node does the broadcasting itself, with no phone in the loop.** Its Meshtastic position module sends `POSITION_APP` on the crew channel on a timer plus "smart" movement triggers: `position_broadcast_secs` 600, smart broadcast on, minimum distance about 25 m. The phone doesn't need to wake up, and positions keep flowing even if the app is killed or the phone dies. This also makes the throttling policy a node setting instead of app logic.
- **Encryption for positions is the crew channel's PSK, not the app envelope.** Native position packets can't carry our envelope. The crew channel PSK is derived from the brief's crew key (a random 256-bit key, shared by QR, used only by that crew) with HKDF-SHA256 (`info` `festy-mesh/v1/channel-psk`), so a captured node holds only the PSK, never the crew key (decided 2026-10-07; it used to be the crew key itself). The PSK still protects native positions on its own: anyone holding it can read and forge positions (accepted, spec section 12). The public mesh key is never used for crew data. Text messages still get the app-layer envelope on top.
- **"Where are you" ping:** the app sends a native position request (`POSITION_APP` with `want_response`) to a friend's node, and the node answers from its own GPS without waking that friend's phone.
- **My own dot on the map** comes from my node's position, which arrives over BLE in NodeInfo and position updates. The phone's GPS is only switched on when there's no node, or for a short foreground-only precise view if one is added later.
- **Mapping node to person:** when a member joins or pairs a node, their app sends a `RosterAnnounce` envelope (uid, display name, node number). Receivers then attribute that node's native positions to that member.
- **Battery moves to the node.** The T1000-E's roughly 700 mAh battery then has to cover GPS and LoRa, so the GPS fix rate matters a lot. The GPS update interval is tuned together with the broadcast interval, and measured in Phase 4.

## App envelope

App payloads go out on `PortNum.PRIVATE_APP` (256) as an encrypted `FestyEnvelope` (protobuf, `proto/festy_mesh.proto`): version, type, keyId (4 bytes), msgId, nonce (12 bytes), then ciphertext + tag (AES-256-GCM, available natively on both iOS and Android). The plaintext carries one of:

- **Text message:** at most 160 UTF-8 bytes (was 180 until Phase 2c; a 180-byte text makes a 232-byte envelope, which the node refuses).
- **Receipts:** the `msgId`s this member has received, batched.
- **RosterAnnounce:** uid, display name, node number.

## Delivery and reliability

Because the node is only a modem, reliability lives in `MeshKit`:

- **Locations: native node broadcasts, newest wins.** No retries, since a stale position is worthless. Receivers keep the newest position time per node.
- **Text messages: tracked delivery.** Each message has a `msgId` and goes through the states queued, handed to node, heard on mesh, delivered.
  - "Heard on mesh" comes from Meshtastic `want_ack`. On a channel broadcast, that only means a neighbour rebroadcast the packet, not that the recipient got it.
  - "Delivered" comes from app-level receipts. Positions are now native packets, so receipts can't ride along on them. Instead, recipients send one batched `Receipts` envelope a few seconds after a burst of messages, which keeps the extra airtime small.
  - The sender retries a limited number of times with backoff if there's no receipt.
- **Phone disconnected from its node:** the phone keeps an outbound queue on disk and sends it on reconnect. The node buffers inbound data packets (the FromRadio queue keeps every data packet, but only the latest position per node), and the app drains them on reconnect.
- **Size limits enforced at send time:** text is capped at 160 bytes (envelope at most 212), with no chunking. Before anything is written to the node, a broadcast over 231 bytes or a direct packet over 219 is refused, and nothing over 233 is ever sent; a `TOO_LARGE` answer from our own node fails the message at once, without retries (spec 6.3 and 11).

## Repo layout (`/Users/natanzamanzadeh/lora_project`)

- `[Package.swift](Package.swift)`: `MeshProto` (generated), `MeshKit`, `meshctl` (macOS CLI); platforms iOS 17 and macOS 14; Swift 5 mode.
- `[proto/meshtastic](proto/meshtastic)` (git submodule pinned to the firmware release on the nodes) and `[proto/festy_mesh.proto](proto/festy_mesh.proto)`.
- `[Sources/MeshKit/](Sources/MeshKit/)`: `Transport/`, `Session.swift` (handshake, NodeDB, send queue, acks), `Crew/` (key, QR payload, envelope crypto, replay window, roster), `Location/` (`LocationSource` protocol with `NodeLocationSource` and `PhoneLocationSource`, plus the selector between them), `NodeConfig/` (`NodeConfigPlan`: pure plan and diff for the crew-only layout; `NodeConfigExecutor`: writes only what differs through `Session`, reads back, SOS, connect guard), `Diagnostics.swift`.
- `[App/](App/)` + `project.yml` (XcodeGen, same as festy): demo app.
- `[spec/](spec/)`, `[tools/ref_python/](tools/ref_python/)` (vector checker + desktop peer using the `meshtastic` Python library), `[tools/configure-node.sh](tools/configure-node.sh)`.
- `[plan.md](plan.md)` with a Progress log, plus `CLAUDE.md`/`AGENTS.md` (same conventions as festy).

## Build order (devices take days to arrive)

Work that needs no hardware starts now; hardware phases follow when the nodes land.

1. **Now, no hardware:** toolchain, scaffold, `MeshProto` generated from the protobufs, Phase 2 crypto and spec (Swift and Python vectors), Phase 1 session logic against `MockTransport` and recorded fixtures (the Python `meshtastic` library or Meshtastic's published captures can supply fixtures).
2. **Devices arrive:** Phase 0 bring-up and the critical position-channel spike. Record real FromRadio captures and add them as fixtures.
3. **Then:** Phase 1 BLE transport, first on macOS (CoreBluetooth works on a Mac, so `meshctl` can test BLE without an iPhone), then on a real iPhone. The iOS Simulator has no Bluetooth, so BLE can't be tested there.
4. **Then:** Phase 3 demo app, then Phase 4 field tests.

## Working rules (same as festy)

- One phase per session, ending with a Progress log line in `plan.md` and a commit.
- A phase is done only when `swift test` passes, the app builds, and its checks pass. Anything needing a real phone, a real node or an outdoor test is logged as UNVERIFIED rather than claimed.
- Never hand-edit the Xcode project; run `xcodegen generate`. No dependencies beyond `SwiftProtobuf` without asking.
- Don't add anything to `festy_app` during this plan.

## Toolchain (checked on this Mac)

- Present: Xcode 16.4, Swift 6.1.2 (use Swift 5 language mode), `xcodegen` 2.46, Python 3.13, `iPhone 16 Pro` simulators.
- Installed 2026-10-05: `protoc` 36.2 and `protoc-gen-swift` 1.38.1 (`brew install protobuf swift-protobuf`); Python venv `tools/ref_python/.venv` with `cryptography` only (the `meshtastic` pip package is deferred to the hardware phase).
- Regenerate MeshProto with `tools/gen-proto.sh` (generated files are committed).

## Prototype is done when

- Two phones, each paired to its own node, show each other's positions on a map and exchange text with tracked delivery, with the app killed or the phone locked on one side.
- Multi-hop works across the T-Echo Plus relay.
- Node battery and position accuracy are measured for both models.
- `spec/PROTOCOL.md` and the test vectors let someone write an Android client without reading the Swift code.

## Phases

**Phase 0: Hardware bring-up (no code).**

- Flash all three nodes to the current stable firmware, region US.
- Write a repeatable `configure-node.sh` (meshtastic CLI) that sets:
  - the crew channel;
  - relaying for strangers: done by the shared frequency (`lora.channel_num` 20, the US LongFast slot, with the LongFast preset) and `rebroadcast_mode` ALL, not by holding the public channel. Phase 0 settled on layout `crew-only` (crew channel alone at index 0, no public channel except during an SOS), and a crew-only node still relays strangers' packets (VERIFIED, `docs/hardware.md` step 4);
  - native position broadcasts only on the crew channel (privacy);
  - BLE PIN pairing (a PIN is required: 100000 to 999999, not the firmware default 123456);
  - device role `CLIENT`, so the node still relays for others (not `CLIENT_MUTE`);
  - node GPS on, with smart position broadcast (600 s timer, about 25 m minimum distance) at full precision on the crew channel.
- **Critical spike, because the location design depends on it:** confirm which channel the node's native position broadcast goes out on.
  - If it only goes out on the primary channel, make the crew channel the primary, keep the LongFast modem preset, and pin the frequency slot to the US default so public nodes still relay us. (Resolved: positions go on the lowest channel with non-zero precision; the final layout is `crew-only`.)
  - Also confirm that strangers' default-preset nodes relay crew packets they can't decrypt (`rebroadcast_mode` ALL).
  - Confirm that a native position request gets an answer from a node whose phone is off.
- Set environment telemetry off explicitly (the BME280 version of the T-Echo Plus must behave like a node without the sensor).
- Measure node battery drain with GPS on at the chosen intervals (on both the T1000-E and the T-Echo Plus).
- Write the results to `docs/hardware.md`.

**Phase 1: Transport + session.**

- `MeshTransport` protocol with BLE, Serial and Mock implementations.
- Handshake and drain loop; write queue; reconnect with backoff; CoreBluetooth state restoration and the `bluetooth-central` background mode.
- `meshctl` can list nodes, send text, and watch packets, over USB serial or over BLE on macOS.
- Tests run on recorded FromRadio fixtures.

**Phase 2: Crew protocol + crypto + spec.**

- Crew key: 256-bit random key; QR payload holds the key, keyId and crew name. The crew channel PSK is derived from it (`CrewKey.channelPSK`), and `NodeConfig` writes that PSK, never the crew key, to the node when you join.
- Envelope encrypt/decrypt; replay and dedupe window keyed by (sender, msgId); size-budget tests.
- `RosterAnnounce` maps node numbers to members; `Receipts` are batched.
- Location sources: `NodeLocationSource` parses native positions (mine over BLE, friends' over the mesh). `PhoneLocationSource` (CoreLocation) is started only when no node is connected. Tests cover the selector switching both ways.
- `spec/PROTOCOL.md` and JSON test vectors, checked by both `swift test` and the Python reference implementation.

**Phase 3: Demo app.**

- Pair with a node; create or join a crew by QR (this configures the node's crew channel); MapKit view of crew members, with my dot taken from my node; "where are you" ping as a native position request; text messages.
- Status panel: link state, location source (node or phone), node battery and GPS fix state, `channelUtilization`/`airUtilTx`, hops away, last heard.
- Airtime policy: if channel utilization goes above 25%, the app raises the node's broadcast interval and limits pings and retries.

**Phase 4: Field reliability.**

- Diagnostics log (JSONL) on each phone.
- Test matrix with pass criteria written in `docs/field-tests.md`:
  - range in open ground and in a crowd;
  - phone locked for 60 min while still receiving;
  - phone battery over 4 hours with a node paired, compared with phone-GPS mode;
  - node battery over a full day at the chosen intervals, and position accuracy compared with the phone's GPS;
  - phone off or app killed: friends still see the node's position, and pings are still answered;
  - reconnect after the node goes out of range;
  - delivery rate and latency at fixed distances.
- Text delivery: share of messages reaching "delivered", and time to delivery, including messages sent while the recipient's phone was disconnected from its node.
- Multi-hop: place the two T1000-Es out of range of each other with the T-Echo between them as the relay, ideally mounted high on its tripod thread (only the two ends need phones). Check hop counts and delivery across it.
- T1000-E vs T-Echo Plus (and vs X1 once available): compare position accuracy against the phone's GPS (open sky, crowd; worn on a lanyard and in a pocket), range, and battery drain at the chosen intervals.
- Heltec V3/V4 works as a repeater later, but it is ESP32-based and draws more power, so only use it plugged in.

**Later (not in this plan): festy integration.**

- Move `MeshKit` in as a sibling SPM target, or vendor it into FestyCore. Needs approval for `SwiftProtobuf`.
- Feed mesh positions into the existing "newer `fixTs` wins" merge between `live` and `relayed`. When a node is paired, festy's `LocationManager` stops continuous phone GPS, and any phone with signal can upload the node positions it hears to `relayed/` (that upload is network only, no GPS). With no node, festy keeps its current phone-GPS behaviour.
- Derive the mesh crew key from the festy crew: hand it out through Firebase while online, with QR as the offline fallback.
- This replaces the Multipeer relay planned for festy phase 4. Android follows the spec + vectors.

## Firmware facts for NodeConfig (v2.7.26 source, read 2026-10-07)

Read from the Meshtastic firmware at tag `v2.7.26.54e0d8d`. Source reading only: **UNVERIFIED on a real node** unless `docs/hardware.md` says otherwise. Spec section 13 relies on these.

- **No session passkey for a local client.** `MeshService::handleToRadio` stamps `p.from = 0` on every client packet (`src/mesh/MeshService.cpp:188`), and `AdminModule::handleReceivedProtobuf` checks the passkey only `if (mp.from != 0 && ...)` (`src/modules/AdminModule.cpp:133`). The passkey (8 bytes, valid 300 s) is for remote admin only. A node with `security.is_managed` ignores local admin (`AdminModule.cpp:87`). This refines `docs/hardware.md` request 11 ("admin writes need the session passkey"): the Python library always fetches and attaches one, but Phase 0 saw `begin_edit_settings` without it accepted, which matches the source. MeshKit sends none; live checklist item 2 verifies it.
- **Saves inside a transaction are deferred.** `saveChanges` neither saves nor reboots while `hasOpenEditTransaction` (`AdminModule.cpp:1364`), so config, module config and owner writes between begin and commit cost one reboot in total.
- **Writes replace whole messages.** `handleSetConfig` assigns the whole section (`AdminModule.cpp:633` on); `Channels::setChannel` replaces the slot, and a PRIMARY write demotes any other PRIMARY. So every write is read-modify-write from the last config dump.
- **Saves and reboots.** `set_channel` saves at once without a reboot (`saveChanges(SEGMENT_CHANNELS, false)`). `begin_edit_settings` opens a transaction (`AdminModule.cpp:330`); `commit_edit_settings` calls `disableBluetooth()` at once and then `saveChanges(...)` with the default `shouldReboot = true` (`AdminModule.cpp:335-340`, `AdminModule.h:44`), which reboots after `DEFAULT_REBOOT_SECONDS` = 7 (`configuration.h:372`). Outside a transaction most `set_config`, every `set_module_config` and `set_owner` (`AdminModule.cpp:595-631`) reboot on their own. Setting the region for the first time generates the PKI keys.
- **`set_owner` copies `is_licensed` from the message** (`AdminModule.cpp:613`), and licensed (ham) mode clears every channel PSK (`Channels::ensureLicensedOperation`, `src/mesh/Channels.cpp:98`, also at boot). So the owner write starts from the node's current `User`, and the readback reports a stripped PSK as `channel[0].psk`.
- **Boot coercion** (`src/mesh/NodeDB.cpp:336-370`): when the first channel with a non-zero `position_precision` is the default channel (PSK `01`, preset name), `position_broadcast_secs` is raised to at least 3600 and the smart minimum interval to at least 300, and saved. Hence channels before config.
- **Channels never move.** `Channels::fixupChannel` does not compact; the Python `deleteChannel` shifts later channels client-side. Writing `{index, DISABLED}` highest index first gives the same result.
- **Direct packets follow the destination's last channel.** `Router::sendLocal`: `if (!p->channel && !p->pki_encrypted && !isBroadcast(p->to)) p->channel = node->channel;` (`src/mesh/Router.cpp:266`). `Router::send` encrypts before queuing, so the SOS channel can be removed once the text is queued.
- **QueueStatus for every client packet**, local admin included (`MeshService::sendToMesh`).
- **PhoneAPI.** Re-sending `want_config_id` restarts the dump on a live link (`PhoneAPI::handleStartConfig`, `src/mesh/PhoneAPI.cpp:61`). The dump includes `config.security` with the private key (`PhoneAPI.cpp:399`). Client rate limits (`PhoneAPI.cpp:828-852`): TRACEROUTE one per 30 s; POSITION, WAYPOINT, ALERT and TELEMETRY one per 10 s, dropped silently while `QueueStatus.res` is 0; TEXT one per 2 s, with a `RATE_LIMIT_EXCEEDED` routing error.
- **Position replies** are throttled to one per 3 min (`PositionModule::allocReply`, `src/modules/PositionModule.cpp:278`); the own broadcast goes out on the lowest channel with a non-zero precision.
- **BLE PIN** is formatted with `std::to_string(fixed_pin)` (`src/platform/nrf52/NRF52Bluetooth.cpp:277`), so a leading zero is lost. MeshKit and `tools/configure-node.sh` both take 100000 to 999999 and refuse 123456 (`defaultBLEPin` in `NodeDB.cpp`), and both require a PIN (Phase 2c and Phase 0, 2026-10-07).
- **Device telemetry broadcast** needs `telemetry.device_telemetry_enabled` (field 14). Decision (user, 2026-10-07): enabled, `device_update_interval` 1800 s; in crew-only it goes out on channel 0, the crew channel. Factory values are false and 2147483647 ("never"). Applied by `configure-node.sh` to both nodes (VERIFIED by readback) and part of the spec 13.3 plan (Phase 2c).
- **Discarding an open edit transaction.** `AdminMessage.reboot_seconds` (field 97) sets the reboot time, and the reboot path resets the chip without saving (`Power::reboot`), so the settings held by an open `begin_edit_settings` are lost. Spec 13.4 uses `reboot_seconds` 2 after a failed write inside the transaction.

## Deferred findings

Moved to `decisions.md`.

## Live-session checklist (Phase 2b NodeConfig, needs the user and real nodes)

Everything below is **UNVERIFIED** until run. Ask before each connection. Use a throwaway crew link and a PIN file outside the repo (6 digits, 100000 to 999999, not 123456; every `configure-node` needs `--ble-pin-file`, `--check-only` included); keep `meshctl record` captures redacted (default).

Preconditions (Phase 0 handoff, 2026-10-07): node B is reserved for the BLE session and already fully configured (crew-only, telemetry 1800 s, PIN set). **Unplug USB from B before any BLE item**: the T1000-E appears to switch BLE off while a USB serial client is connected. Node A is configured too, so item 1 needs a factory reset of A (or expects only the differences A really has).

1. Serial, node A on factory settings + region US: `meshctl configure-node --port <A> --crew-file <crew> --ble-pin-file <pin> --check-only` lists the expected differences and writes nothing (compare with `tools/configure-node.sh --check-only`).
2. Same without `--check-only`, with `--ble-pin-file <pin> --owner FSTA --short FSTA`: exit 0, `readback: configured` (this also proves that local admin writes without a session passkey are accepted); the node rebooted once (about 7 s after the commit) and the serial link came back. Nothing may be connected over USB during the BLE items (the T1000-E turns BLE off for a serial client). Then `tools/configure-node.sh --check-only --layout crew-only` agrees.
3. Run step 2 again: `everything matches`, nothing written, no reboot.
4. `meshtastic --info` (redacted): `position_broadcast_secs` 600, not 3600 (channels-before-config order).
5. Add a channel at index 2 with the Python CLI, then `configure-node`: it disables index 2 and reads back clean.
6. `meshctl sos "test" --port <A>` with node B (crew-only, plus a public LongFast listener if available): A's text is heard on LongFast; channel 1 is gone afterwards (`nodes --json` channels). Time the add/remove (Phase 0 saw 0.2 to 0.3 s over USB).
7. Repeat 2, 3 and 6 over BLE (`--ble <A>`): the link drops at the commit (not 7 s later), the reconnect and pairing work within 90 s (or note the time), and whether the private key arrives over BLE (capture with `meshctl record`, check the redacted security section is present).
8. Kill `meshctl sos` between the add and the remove (Ctrl-C right after "add"), then run `configure-node --check-only`: it must report `channel[1].role`; `configure-node` removes it.
9. While channel 1 exists (step 8 before cleanup): `meshctl send-text --to !<B> x` must refuse with `extraChannelEnabled`.
10. A's own position broadcast shows in `meshctl watch` as `(echo)` (`"fromMe": true` with `--json`) and becomes A's own position.
11. Payload limits (Phase 2c): a 160-byte crew text (`send-text --crew-file <crew>`, try one with multi-byte characters too) reaches B and turns `delivered`, as a broadcast and with `--to !<B>` (direct); a 161-byte text is refused by meshctl before anything is sent; a plain 232-byte broadcast is refused locally (not by the node). If the node ever answers `TOO_LARGE`, the message must fail at once with `tooLarge` and no retry.
12. PIN rule: `configure-node` without `--ble-pin-file` refuses; with `--dev-keep-node-pin` it warns and runs; a PIN file with 123456 is refused. The PIN never appears in the output. Pair over BLE with the PIN from the file.
13. Crew-match gate: `configure-node --check-only` with a second throwaway crew on a node configured for the first reports the differences and writes nothing. The gate on connect itself is only reachable from the app (N1), so its live check moves to Phase 3.
14. Discard reboot: if a write inside the transaction ever fails (or pull the USB cable between `begin_edit_settings` and the commit, on A only), the run must report the failed step, send the reboot, and a later `--check-only` must show the settings from before the transaction.
15. Telemetry: `configure-node --check-only` on both nodes reports the device telemetry fields as matching (1800 s, applied by Phase 0).

## Progress log

Newest last. One line per session: date, phase, what is done, what is UNVERIFIED.

Entries before the newest three are in `docs/plan-archive.md` (verbatim); one index line each:
- 2026-10-05 — scaffold + Phase 2a (crypto/spec), no hardware
- 2026-10-06 — Phase 1a transport + session core, no hardware
- 2026-10-06 — validation pass over Phase 2a + 1a (review only, no new phase), no hardware
- 2026-10-07 — spec decisions + hardening pass (spec Draft 2, no new phase), no hardware
- 2026-10-07 — Phase 1b BLE transport (macOS first, iOS-compatible), no real Bluetooth
- 2026-10-07 — agent setup (tooling only, no new phase, no code change)
- 2026-10-07 — Phase 2b NodeConfig (software only, no real node)
- 2026-10-07 — agent setup revised after Phase 2b (tooling only, no code change)
- 2026-10-07 — Phase 0 hardware bring-up (hardware chat; commits `4dd4bdb` to `4830881`; logged here by the Phase 2c chat)
- 2026-10-07 — Phase 2c payload limits and node-config decisions (software only, no real node)
- 2026-10-07 — agent cost pass (tooling only, no code change)
- 2026-10-07 — live session on two T1000-E (A `!f1b1cefe`, B `!0a655e95`, firmware 2.7.26)
- 2026-10-07 — spec Draft 6
- 2026-10-08 — spec Draft 7
- **2026-10-07, agent context pass (tooling only, no code change).** From the Claude Code session logs: the implementer ($13, 305 turns) and code reviewer ($8, 141 turns) were the agent bill, almost all cache re-reads of a ~140k working set, not the reports. Compact the orchestrator after implementation and before the exit review; do not resume a finished phase. Reviewers and the implementer read each named file once and do not survey the package. A fix re-check is the diff and the finding only. Claude Code never launches `meshkit-cross-reviewer`; Cursor runs it in a new chat on a different model family, and skips it while `.cursor/MODEL_RESTORE.md` is in effect. UNVERIFIED: that the next session actually takes fewer tool turns. The spec, the vectors, the test gate and the "do not read the other implementation" rules are unchanged.
- **2026-10-08, agent cost pass 2 (tooling only, no code change; commit `94a18aa` holds the earlier chat's edits).** Archives: Progress entries before the newest three moved verbatim to `docs/plan-archive.md` (index line each), RESOLVED/WITHDRAWN findings (N5, N6, N7, N10, N16, N18, N21, N24, N25, N30, N33, F2) to `docs/decisions-archive.md`, both by script with a line-by-line fidelity check. `CLAUDE.md` and both agent copies: two chats for a large batch instead of compacting, grep-then-read sections, `git diff --stat` and no `spec/vectors/` or `Sources/MeshProto/` in diffs, briefs in `docs/briefs/`, no resume past about 100k tokens, effort `medium` for fix-only implementer runs and fix re-checks (with the `Crew/` security exception), Haiku for ad-hoc agents, reviewers run tests only for ordering, races, retries and timing, implementer pipes its one full run and uses `withLock` and `ManualClock`. New: `docs/testing-map.md`, `tools/check.sh --quick [TestFilter…]` (default path untouched: one `if` block that exits). **Usage baseline (before any of this):** Cursor CSV `.usage-logs/usage-events-2026-10-07.csv`, 2026-10-01 to 2026-10-07, 895 events, 585M tokens (mostly cache reads): claude-opus-5-5-high 173 events 319M, claude-sonnet-5-5-high 150 events 170M, grok-bot-default 471 events 53M, grok-4.7-high 31 events 19M, gpt-5.3-codex 7 events 10M. It is per model, not per agent: map a batch to its agents through the handoff's Subagents line. **Claude Code baseline (the one to compare against; found with `--logs ~/.claude/projects/-Users-natanzamanzadeh-Documents-claude --match lora_project --total`, 6 sessions 2026-10-07 to 2026-10-08):** weighted 148.1M; orchestrator 43% (Sonnet 37%, Opus 6%; average context 268.5k tokens per call), `meshkit-implementer` 36% (10 runs), `meshkit-code-reviewer` 14% (6 runs), `meshkit-spec-adversary` 4%, `meshkit-python-reference` 2%, `meshkit-cross-reviewer` 1%. The orchestrator, not the implementer or reviewer, is the largest line: watch it first. Gate before and after the change: build 0 warnings, 1020/1019/1019 tests 0 failures. **UNVERIFIED:** that any of the savings are real. Compare weighted tokens per agent, gate-fail loops (must not rise) and confirmed review findings (must not drop) after the next 1 to 2 batches. The accuracy canary (effort `medium` on one small known-bug diff such as the parent of `178fe73`) was not run to save cost; run it if reviews return clearly fewer findings or a bug passes that whole-file reading would have caught.
- **2026-10-08, Phase 3 demo app, chat 1 of 2 (implementation; software and iOS Simulator only, no hardware, no Bluetooth).** Gate green: 1157 Swift tests x3 (1158 with the soak sweep; was 1020), 0 warnings, app builds for the Simulator with 0 warnings in Sources/ and App/, xcodegen output reproducible (new check.sh step), vectors 1027 and Python 262 unchanged (no spec or wire change). MeshKit additions: native position request (`OutgoingPacket.positionRequest`), `NodeMarkStore` (persisted "may hold an open transaction", N15/N28), `NodeConfigStatus`/`statusChanges()` (N38), `PeripheralCache` (B1), `AirtimePolicy`/`AirtimeGovernor`/`PingGate` and `DeliveryEngine.setRetryLimits`, `AppState`/`AppSecrets` stores, `ConversationTimeline`, `DeliveryPresentation`, `FailureExplainer`, `StatusSummary`, `SimulatedNode`/`SimulatedLink`. App: `App/Model` (`AppModel`, `MeshRuntime`), `App/Views`, `App/Platform`, `App/Debug` (`-SimulatedNode` launch arguments, see CLAUDE.md). Resolved: B1, N1, N2, N15, N17 (already done), N28, N38; open decisions P3-1 to P3-7 in `decisions.md`. Simulator checks (screenshots read back): scan list, F2 pairing failure card, crew create, PIN generate (never shown), check-only with 10 setting ids, apply with confirmation to Done, map with three friends and my dot, ping with wait, texts with Heard on mesh and Delivered to 3, status panel, airtime banner at 40%, persistence across relaunch, not-configured gate with Reconnect/Set up. Not exercised: the SOS sheet (never confirmed, by rule), QR camera scan, F4 banner, simulated drop/restart buttons, the transient apply/restart screens after the last fix (end states only). UNVERIFIED: everything on a real node and phone (BLE pairing dialog, state restoration, background, real Keychain/CoreLocation, QR camera), `SimulatedNode` against real firmware. Cost (this chat, `agent_usage.py --session`): orchestrator Sonnet 136 calls, average context 282k, weighted 15.6M (51%); implementer Sonnet 10 runs (7 planned, 3 fixes found in the Simulator, 1 rate-limit restart), 316 calls, weighted 14.7M (49%); gate-fail loops 0 on the final tree; code-review findings 0 (exit review is chat 2). Savings of the cost pass stay UNVERIFIED.
- **2026-10-08, Phase 3 demo app, chat 2 of 2 (exit review).** `meshkit-code-reviewer` (Opus 5.5, xhigh) on `git diff 099bac6 a44d624`: 2 major, 5 minor + small items, all read-only findings, none a spec issue. Fixed (briefs E1/E2, Sonnet medium): a node with a persisted mark could never be set up again (new "Restart the node and set it up" action runs `apply`); a corrupt/newer `node-marks.json` now fails closed; in-flight mark save race; old-crew data on switch; late results on a replaced node; duplicate airtime samples; new engine without retry limits; SimulatedNode position trap; invite no longer selectable; storage wording (Keychain items are in encrypted backups). P3-8 (SimulatedNode memory growth) fixed afterwards: histories capped at 500. User decisions 2026-10-08: P3-1 (a) leave, P3-2 confirmed (offline-first, no network dependence), P3-3 (a) plain text. Gate green (1176 Swift tests, 0 warnings, app build 0 warnings); Simulator tap-through of the restart flow ran to "Done" with the mark file cleared. UNVERIFIED on real hardware. The unconfirmed-change card now points to the Restart button. Cross reviewer (Cursor) not run by Claude Code.
- **2026-10-08, Phase 3 supervised hardware run (iPhone 16 Pro, iOS 26.7.1, nodes A `!f1b1cefe` and B `!0a655e95`, fw 2.7.26; details in `docs/phase3-hardware-session.md`).** Both nodes factory-reset over USB, a signed Debug build installed, A paired and set up by the app (9 differences, apply, restart about 60 s, no iOS PIN re-prompt), B set up by `meshctl configure-node` from the Mac on the same throwaway crew (the app has no copy/share for the invite, so the phone joined the Mac-held crew by QR scan). VERIFIED on real hardware: texts both ways with all delivery states (B to phone: heard 4.0 s, delivered 6.5 s; phone to B 5 to 10 s), position request and reply, 30 s ping gate, locked-phone receipts, force-quit then reopen delivers held texts, automatic reconnect after a node power cycle, a phone Bluetooth toggle and a foil-broken link, location allow/deny/allow, force-quit recovery of a marked node (persistent card, Check node, Restart-and-set-up to Done, `node-marks.json` cleared), leave crew and re-create (old delivery file removed), no secrets in the phone's saved files. Findings (12, see the doc): 5 minor ones fixed in a follow-up (blank text, red-card wording, stale status row, keyboard dismiss best-effort, meshctl commit wording; brief `docs/briefs/phase3-hw-fixes.md`, Sonnet medium, 1 run, 38.6k tokens); open or deferred to decisions P3-10 to P3-13 (invite copy/share and message timestamps, saved-PIN loss on leave, Bluetooth-off and denied-location wording, slow read after a kill, a text that surfaced late). N14/N19/N22/N23 stay open, N26 holds for the T1000-E over BLE, P3-2 confirmed for the saved files. UNVERIFIED: fresh pairing with the generated PIN, the abandoned new-PIN prompt, Reconnect after stop/start, camera deny path, SOS (never), firmware 3 min throttle, extra wall/floor, outdoor GPS, long range/outdoor/multi-hop (Phase 4). Gate on the final tree: see the handoff report. Cross reviewer (Cursor) not run by Claude Code; the exit review was done in chat 2 and no fix touched NodeConfig, marks, Session or a data-loss path, so no new reviewer run.
- **2026-10-09, Phase 3 chat UI batch (P3-17: WhatsApp-style Texts tab; software and iOS Simulator only; phone acceptance H1 to H8 pending).** Wire (spec Draft 8, backward compatible on the wire, version stays 1): `TextBody.reply_to = 3`, `ReceiptsBody.reads = 3`, reply text capped at 144 bytes, at most 10 entries across `receipts` + `reads`; 51 vector cases added (3 old `open_ok` cases edited because TextBody field 3 is now known). Spec adversary (Opus): 10 findings, wording and vectors fixed; ONE needs the user (P3-17 open point: a read that replaces a pending receipt is invisible to a Draft 7 sender; option (a) send the pair in both lists, recommended, or (b) accept). MeshKit: reply/read codec, `RecipientStatus` and stage times (Sent, Heard), `markRead` (upgrade, 30 min rule, in-flight guard, once per text), per-member times, `Quote`/`Tick`/`MessageInfo`, `bubbleTime`/`dayLabel`/`infoTime`, simulated reads and scripted reply, meshctl `--reply-to` and `watch --read-after`. App: bubble times, day separators, ticks, swipe right = reply, swipe left = Message info (custom slide container), quote jump, read marking. Simulator checks 1 to 8 run (see the handoff for PASS and PARTIAL); the orchestrator fixed three UI bugs found there (container width measured 0, chevron under the back-edge strip, drag coordinate space). Gate on the final tree: see the handoff report. UNVERIFIED: everything on real radios and the phone (replies and reads between two real phones over nodes, mixed Draft 7/8 interop, airtime of reads, read marking on a locked or backgrounded phone, multi-member groups beyond two nodes), the coloured tick and the quote-jump flash (not captured in the Simulator). The exit review (`meshkit-code-reviewer`) runs in a new chat.
- **2026-10-12, Phase 3 GPS status batch (P3-18; software and iOS Simulator only; phone and node acceptance pending).** Parts 1 and 2 (commit `e36d5d2`): MeshKit `NodeGpsState` (unknown, no GPS, off, on no fix, on fix with satellites and age; an old fix of 1 h or more reads "last fix N ago"), `FixGpsGate`, `Session.nodeGpsModeRaw()` (raw `gps_mode` only, nil unless ready and the dump carried a position section), simulator GPS controls; app GPS line and sharing note on the node card, Status "GPS" row, Map row that opens the node card, Fix GPS through the existing Check node and Apply dialog (no new write), `-SimGps off|nofix|fix`. Simulator off / nofix / fix PASS (including Apply in the off run, which returns "on, no fix yet"). Part 3 (one-field GPS write) dropped by the user: Apply already writes only the position section when only `gps_mode` differs, and the node restarts either way (decisions P3-18). Part 4: `position_broadcast_secs` 600 to 120 in spec 13.3 row 6 (provisional section, no version bump), `node_config.json` (only that value changed in old cases, one new diff case), Python reference, Swift plan, `AirtimePolicy`, simulated firmware, `configure-node.sh`, `docs/hardware.md`; airtime arithmetic in decisions P3-1. Spec adversary not run (no wire or check-order change). Every node set up before needs one Apply (a restart). UNVERIFIED: the GPS line on a real node, a triple press showing only after a reconnect or Check node, time to first fix outdoors, 120 s on air, the airtime estimate. Exit review (`meshkit-code-reviewer`, Opus, xhigh) runs in a new chat. Hardware acceptance skipped by the user for now (2026-10-12; handoff `docs/handoff-2026-10-12.md`). Cost (`agent_usage.py --since 2026-10-12`, weighted tokens): orchestrator (Opus, at the user's request) 18.4M (90%, 128 calls, average context 223k), meshkit-implementer x3 (Sonnet) 1.9M, meshkit-python-reference (Sonnet) 0.09M; 0 gate-fail loops, no review yet. **Exit review (2026-10-12):** meshkit-code-reviewer (Opus, high): 0 contract-breaking or security; 5 bugs and 1 minor confirmed and fixed by meshkit-implementer (Sonnet, medium; brief `docs/briefs/phase3-gps-review-fixes.md`): the sharing note now uses the node's own `position_broadcast_secs` with a Check node hint, the fix age uses `Position.timestamp` or says "position sent" and never `receivedAtMs`, Fix GPS is gated on the crew match and opens Apply only when `position.gps_mode` differs, the GPS line is unknown while the node is marked or restarting, the Fix GPS request is tied to its check run (`FixGpsRequest`), and a stronger apply test; `docs/hardware.md` 600 -> 120. Deferred N41 (NOT_PRESENT, spec) and N42 (cosmetic); 2 minors rejected (see decisions.md P3-18). Gate: ALL CHECKS PASSED, Swift tests 1358/1357/1357. Subagents: reviewer 148k tokens, implementer 81k; 0 gate-fail loops. The implementer did not run each test red before its fix. Follow-up (same chat): the Map no-position line says the node's GPS is off (user; brief `docs/briefs/phase3-gps-map-nofix.md`); P3-17 decisions recorded and its next chat written (`docs/next-chat-prompt-p3-17.md`). **Cost of the exit-review chat** (agent_usage.py, session f8d08659): orchestrator Opus 5.0M weighted (60 calls, average context 116k), meshkit-code-reviewer Opus 2.1M, meshkit-implementer Sonnet x2 0.78M; total 7.9M; 0 gate-fail loops, 6 confirmed findings.
- **2026-10-12, Phase 3 P3-17 follow-up (exit review of 62809b5, interop option (a), read-receipt toggle, failure cards; software and iOS Simulator only).** Exit review (meshkit-code-reviewer, Opus, xhigh; brief `docs/briefs/phase3-chat-ui-exit-review.md`): nothing contract-breaking; 1 security (low: a downgrade could re-seal a queued reply without `reply_to` under the same nonce; fixed by writing the delivery file as version 2, fix re-check Opus medium: closed), 2 bugs (known crew members = NodeDB rows with a position; a read lost after 30 min or while the engine is stopped), 5 minor; all confirmed by the user and fixed. Spec 11 and 5 (no wire or vector change, spec adversary skipped, Python reference does not model section 11): a read meeting a pending receipt and a re-receipt of a read text go out in BOTH `receipts` and `reads` (never split across envelopes), a read dropped by age still counts as read, the once-per-pair MUST allows a crash between write and save, a client MAY turn reads off. MeshKit (meshkit-implementer Sonnet high; brief `-followup-meshkit.md`): `DeliverySnapshot` version 2, `markRead -> Bool`, `PendingReceipt.withReceipt`, `setSendsReads`, `DeliveryUpdate.memberHeard`, `AppState.sendReadReceipts`/`memberLastHeard`, `ConversationTimeline.knownMembers` (authenticated crew envelope within 12 h, per crew; user decision), meshctl `watch --json --read-after` JSON line. App (Sonnet medium; brief `-followup-app.md`): Read receipts toggle in the Crew section with the privacy line, AppState marked read only when the engine took the read, known members for the tick and Message info, day separators by sort key, visible-row pruning, scan-unavailable / Crew failure / Crew key lost as P3-16 red cards (also in the Debug panel). Simulator (iPhone 16): reply quote and reply bar (144 bytes), Message info (read by Ari, delivered to Bo and Cy), grey ticks while Bo and Cy have not read (correct under the new rule), toggle off persisted across relaunch and texts still read locally, cards expand; a plain tap on the toggle did not register through the Simulator tool (drag did). UNVERIFIED: everything on real radios and the phone (toggle tap, reads in both lists to a Draft 7 or 8 phone, known-member timing), reads not sent while off (engine tests only, the Debug panel cannot show outgoing receipts). Residual: delivery files written as version 1 by builds 62809b5..this commit stay readable by builds older than 62809b5 until this build saves them once (dev builds only). Cost (`agent_usage.py`, session 2b9094ed): orchestrator Opus 9.4M weighted (91 calls, average context 154k), meshkit-code-reviewer Opus x2 4.7M, meshkit-implementer Sonnet x2 3.0M; total 17.0M; 0 gate-fail loops, 8 confirmed findings.
- **2026-10-12, Phase 3 P3-14 phone logs, chat 1 of 2 (build; software and iOS Simulator only; exit review in the next chat).** Plan `docs/briefs/phase3-logs.md`, decisions `decisions.md` P3-14 (user answers 2026-10-12: snapshot 5 min before / 1 min after, at most 2000 events, newest 10 kept; "Save snapshot now"; logs in their own folder, kept when leaving a crew, "Delete logs"; same redacted lines to `os.Logger`). No spec or wire change. MeshKit (brief A, meshkit-implementer Sonnet high, restarted once after a usage-limit stop; brief A2 caps, Sonnet medium): `Sources/MeshKit/Diagnostics/` (closed typed `DiagnosticKind`, `NodeTag` last 4 hex, `DiagnosticCode` from literals or known errors, stateless `DiagnosticMapper` plus `DiagnosticOutboundTracker`, `DiagnosticLog` actor: non-blocking `record`, 2 s / 200-event batches, hourly JSONL segments, 48 h and hard 4 MB caps, snapshot windows that keep the error and what follows, export with a header line; `FileDiagnosticStore`, `InMemoryDiagnosticStore`), `SessionEvent.note(SessionNote)` beside every `.log` (free-text logs and firmware log text never stored). 81 Diagnostics tests incl. a leak test over a full `SimRig` run (no marker text, key, invite, PIN, full node id, coordinates or long name in any stored or exported byte). App (brief B, Sonnet medium): logs folder (`0700`, until first unlock, no backup), recorder per run, `os.Logger` mirror, hooks in `MeshRuntime` (session, delivery, sender, executor, guard, pairing, Bluetooth, location permission, storage failures, check/apply/Fix GPS), scene phase and background flush, Status tab Logs section (save, list, viewer, 48 h, share via `ActivitySheet` moved to `Common.swift`, delete), Debug panel "Record a test error". Gate: first run failed only because the gate reads "with 0 failures" and the skipped benchmark made XCTest print "with 1 test skipped and 0 failures"; the benchmark now returns early instead of `XCTSkip`; second run ALL CHECKS PASSED (1469 / 1468 / 1468, 0 warnings). Benchmark (debug, Mac): `record()` 1.2 µs on the caller, 176 bytes per event, the 4 MB cap holds (4,194,353 bytes incl. snapshots). Simulator (iPhone 16, simulated node): events on disk with tags only, Logs section and footnote shown, "Record a test error" made `incident-…-debug.test_error.jsonl` (complete, 3 events, launch event 131 s earlier included), list count "Error snapshots (1)". Not seen in the Simulator (taps and scrolls did not register reliably through the tools): snapshot viewer, Share sheet, Delete logs. Deferred: N44 (no SOS or leave-crew events, `checkNode` early returns, stand-in warning kind). UNVERIFIED: everything on the phone (write cost, protection while locked, background flush, real link-down snapshots). Cost (`agent_usage.py`, session d8b4d18e): orchestrator Opus 8.9M weighted (71 calls, average context 159k), meshkit-implementer Sonnet x4 5.4M, verifier Haiku 60k; total 14.4M; 1 gate-fail loop (gate regex), 0 review findings yet.

## Spec decisions made while writing PROTOCOL.md (Phase 2a)

Moved to `decisions.md`.

- **2026-10-12, Phase 3 P3-14 phone logs, chat 2 of 2 (exit review and fixes; software only).** Review `docs/briefs/phase3-logs-exit-review.md` (meshkit-code-reviewer, Opus 5.5, high): nothing contract-breaking, no privacy leak; confirmed 4 bugs (planned node restart logged as a link-down error and snapshot; wall clock set back deleting new snapshots and stalling the rolling log; Delete logs leaving tmp exports and hidden files; `flush()` returning before in-flight writes), a weak leak test, public `DiagnosticVersion.init(String)`, 6 minors; rejected 1 (decoder). Fixes plus N44 (SOS / leave-crew / setup-skipped kinds, `.rollingLogPaused`) in `docs/briefs/phase3-logs-review-fixes.md` (meshkit-implementer, Sonnet, medium, plus a small follow-up for the SOS Cancel hook). User: `os.Logger` mirror removed; `tools/check.sh` accepts skipped tests ("(with|and) 0 failures"); commit after gate. Gate: ALL CHECKS PASSED, swift test x3 1484 / 1483 / 1483, 1 skipped (opt-in benchmark), 0 failures. Cost (agent_usage, session 07c640c5, partial): orchestrator Opus 3.7M weighted (average context 111k), reviewer Opus 3.3M, implementers Sonnet 2.1M, total 9.1M; 0 gate-fail loops, 10 confirmed findings plus minors. UNVERIFIED: Simulator check of the snapshot viewer, Share and Delete logs (computer use on Simulator.app declined this chat); on the phone: write cost, file protection while locked, background flush, real link-down and expected-restart snapshots, whether 4 MB holds 48 h on a busy crew.
- **2026-10-13, Phase 3 Simulator pass and its fixes (software and iOS Simulator only; commit `3fbbe06`).** Simulator pass (no code change, HEAD ec9e594, iPhone 16 iOS 18.6, `-SimulatedNode -SimReset -SimQuickJoin 1 -SimAutoScript 1`): expected restart during Apply, unplanned restart snapshot, snapshot list/viewer/Share/export cleanup, leak check over all log files, Save snapshot now, Delete logs, SOS swipe-down `sosCancelled`, reply bar and quote flash PASS. Two bugs found and fixed (brief `docs/briefs/phase3-sim-bugfix.md`): (1) a planned restart still opened a `connect_failed` snapshot: inside an `ExpectedRestartWindow` the error session notes other than link-down now map to the warning kind `sessionNoteDuringRestart(stage:code:node:error:)` (orchestrator choice; reverse: drop the kind, the old test asserted error); "Error snapshots" renamed "Snapshots" (a manual snapshot is listed there). (2) one-off main-thread hang, 100% CPU, in the hidden Texts tab's LazyVStack: meshkit-code-reviewer (Opus, high) read the `sample` (`.build-orch/hang-2026-10-13-texts-lazyvstack.txt`, gitignored): the only app code in the loop was row `onAppear` writing `@State visibleIds` during layout; likely seed (inference) an animated `scrollTo` while hidden. Fix: visible rows in an unobserved object, `AutoScrollGate` (MeshKit, tested) defers the scroll until the list shows, stable `TimelineView` start, marking read one turn after the tab or scene shows (reviewer finding: hidden-tab rows could be marked read and receipted), DEBUG "row callback storm" print. Not changed: every row re-renders each 2 s tick; auto-scroll pulls a user reading older texts to the bottom (UX, user's call). Gate: ALL CHECKS PASSED, swift test x3 1490 / 1489 / 1489, 1 skipped (opt-in benchmark), 0 failures, 0 warnings. Simulator after the fix: fresh Apply logged `expected_node_restart` and two `connect_failed` at warning, no error event, no snapshot file (PASS); 5 texts arrived while on Status, app CPU 0-13% over 90 s, returning to Texts showed the newest text at the bottom (PASS). The hang itself was not reproduced before or after (UNVERIFIED that it is gone); the console capture stayed empty, so whether the storm print reaches `simctl launch --console-pty` is unknown. Cost (`agent_usage.py`, session ef6302ac, before this entry): orchestrator Opus 4.1M weighted (43 calls, average context 130k), meshkit-code-reviewer Opus 0.93M, meshkit-implementer Sonnet 0.31M; total 5.3M; 0 gate-fail loops, 2 bugs + 1 reviewer bug confirmed.
