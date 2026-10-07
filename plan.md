# Meshtastic mesh prototype: plan

Source of truth for the lora_project. Copied from the approved Cursor plan (`meshtastic_mesh_prototype_bd3650c8`); this file is now the live copy. Update the Progress log at the end of every session.

## Status

| Phase | State |
| --- | --- |
| Hardware order | pending (user) |
| Toolchain | done 2026-10-05 |
| Scaffold (p0-scaffold) | done 2026-10-05 |
| Phase 0 hardware bring-up | done 2026-10-07 except battery (hardware chat, `docs/hardware.md`): steps 1 to 7 VERIFIED on two T1000-E at 2.7.26 over USB serial (flash, `configure-node.sh`, position channel spike, position request with no client, payload ceilings 231/219, real captures). Layout `crew-only`, the only layout the app supports. Step 8 battery postponed to 2026-10-08 |
| Phase 1 transport + session | 1a done 2026-10-06 (framer, mock, serial, session, meshctl; software only); 1b done 2026-10-07 (BLE seam, `CoreBluetoothCentral`, `BLETransport`, iOS restore entry point, `meshctl --ble`/`ble-scan`; software only, nothing has opened real Bluetooth) |
| Phase 2 crew protocol + crypto + spec | 2a done (spec, vectors, crypto, QR, replay window; Swift + Python); spec Draft 2 (derived channel PSK, strict decoding, threat model) 2026-10-07; 2b done 2026-10-07: receipts, retry/backoff, persistent queue, `LocationSource` selector (Phase 1a, spec section 11) plus `NodeConfig` (layout crew-only, SOS, connect guard, direct-packet guard; spec section 13 provisional until Phase 0 signs it off; software only); 2c done 2026-10-07: payload limits from Phase 0 (text cap 160 bytes, envelope 212, send limits 231 broadcast / 219 direct, `TOO_LARGE` permanent), required BLE PIN, crew-match gate on connect, discard reboot for a failed transaction, device telemetry 1800 s (spec Draft 4; software only); open: roster store (node number to member, conflict handling) |
| Phase 3 demo app | pending |
| Phase 4 field | pending |

# Meshtastic Mesh Prototype (standalone, festy-ready)

## Key decisions

- **The phone is the only interface; the LoRa node is a radio modem.** Reading and writing messages, the map and crew management all live in the app. The node only has to send and receive reliably (RF, routing, dedupe), and track and broadcast its own GPS position. So screenless nodes are fine: the target crew device is the Seeed SenseCAP Card Tracker T1000-E (screenless, single-band GPS, about 700 mAh). The newer MeshTracker X1 (dual-band GPS, 1100 mAh) is the preferred upgrade once it's in stock, and the code must not depend on either model. The T-Echo is the debug and relay node, and its screen shows link state, GPS fix and nearby nodes.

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

One line each: finding (severity), owner, when to revisit.

- **M3** `meshctl --ble NAME` takes the first advertised match (minor). Owner: next meshctl/BLE chat. Revisit: two nodes with the same name in range.
- **M6** Silent wait of up to 30 s for the Bluetooth permission prompt or power-on (minor). Owner: next meshctl/BLE chat. Revisit: first live BLE session.
- **M7** The 90 s BLE handshake deadline may be short for a first pairing (minor). Owner: live session. Revisit: first real pairing (`--timeout` is the workaround).
- **B1** The CoreBluetooth peripheral cache grows without bound (minor). Owner: Phase 3 app chat. Revisit: long-running app sessions.
- **M9** The pairing hint points to `docs/hardware.md`, which is not committed yet (minor). Owner: live session / Phase 0 chat. Revisit: when Phase 0 commits `docs/hardware.md`.
- **N1** The connect guard (spec 13.5) runs only where `NodeConfigExecutor.startConnectGuard()` is called: `meshctl configure-node` removes extras as part of the plan, but `watch`/`send-text`/`nodes` do not (they never write to the node); the Session's direct-packet guard still blocks direct sends there (minor). Owner: Phase 3 app chat (wire the guard into the app's session). Revisit: Phase 3.
- **N2** An SOS that fails to remove the public channel leaves it enabled until the next connect or `configure-node`; the Session blocks direct packets meanwhile, but positions and NodeInfo still go out on channel 0 only (minor). Owner: Phase 3 app chat (retry and UI warning). Revisit: SOS UI.
- **N3** `set_owner` keeps `is_licensed` as the node has it; a licensed node loses its PSKs and the readback reports `channel[0].psk` but nothing clears the flag (minor). Owner: user decision. Revisit: if a crew node is ever licensed.
- **N4** The SOS text format and the app-level "where are you" ping are unspecified (spec section 14). Owner: Phase 3. Revisit: SOS UI.
- **N5** RESOLVED in Phase 2c (user decision): a BLE PIN is required (100000 to 999999, not 123456); without one, `configure-node` refuses unless the development-only `--dev-keep-node-pin` is passed, which warns. Still open for Phase 3: per-node random PINs and how the app shows the PIN (spec section 14).
- **N6** RESOLVED in Phase 2c (user decision): the connect removal and the guard act only on a node configured for this crew (channel 0 named `fm<keyId>` with the crew's channel PSK); any other node gets `notConfiguredForCrew` and nothing is written. An explicit `configure-node` still overwrites (spec 13.5).
- **N7** RESOLVED in Phase 2c (user decision): a failed write inside the transaction stops the run, never commits, and sends `reboot_seconds` 2 to discard what the node holds in RAM, then reports the failure (spec 13.4).
- **N8** (spec review f, minor) Real dumps with a duplicate channel index or an index outside 0 to 7 are unspecified (Session keeps the last one; the vectors forbid them). Owner: spec owner. Revisit: if Phase 0 ever sees one.
- **N9** (minor) `meshctl` gets its arguments through `CommandLine.arguments`, which replaces invalid UTF-8 with U+FFFD, so an owner name with a lone surrogate is repaired rather than refused (spec 13.2). The library cannot see one (Swift strings are valid Unicode). Owner: next meshctl chat. Revisit: if names come from anywhere but typed arguments.
- **N10** RESOLVED in Phase 2c: the cause was `IntegrationMesh.quiesce` deciding "quiet" after about 3 ms of wall time, so a woken engine loop that had not been scheduled yet ran after the clock jumped. Soak runs now put every task on one serial executor (`IntegrationSerialExecutor`, through the runtime's enqueue hooks, test code only) and `quiesce` waits until nothing is runnable. 68 of 68 sweeps under heavy CPU load gave the same hash (`7cfd807f9f474257`, 7681 of 8000), against 11 of 12 that differed before; the sweep takes about 5 s instead of 44 s. The old "signal 5" was the test runner failing to open a deleted build folder, not MeshKit.
- **N11** (security, user decision) The spec does not say what a client may send while its node is not configured for this crew (13.5 only forbids writes on connect). On a factory node channel 0 is the public channel, so envelope metadata and position requests would go out under the public key. Recommendation: no `FestyEnvelope` and no direct packets until the crew match holds; configuration, check-only and SOS still allowed. Owner: user decision, then spec. Revisit: Phase 3, before the app sends on a freshly paired node.
- **N12** (minor, user decision) The crew match ignores the role, so a DISABLED slot 0 holding the crew name and PSK matches, and the connect removal can leave the node with no enabled channel. Option: also require role PRIMARY. Owner: user decision. Revisit: Phase 3.
- **N13** (minor) Phase 0 did not record the `QueueStatus` for a `TOO_LARGE` packet; the firmware source says `res` = 7 and the spec now treats that as `TOO_LARGE` (UNVERIFIED). Owner: live session (`meshctl watch --json` while sending a 232-byte plain broadcast through the Python CLI). Revisit: first live session.
- **N14** (minor) A link that drops at the commit and simply comes back looks like the reboot that confirms it (spec 13.4: "the link went down and a new handshake completed"), but the node then saved nothing and its dump still shows the unsaved settings, so the readback can say "configured". The discard reboot's confirmation has the same weakness. A fix would require `MyNodeInfo.reboot_count` to change; whether 2.7.26 bumps it on a reboot that saves nothing is UNVERIFIED. Owner: live session (read `reboot_count` before and after a commit and a discard reboot), then spec. Revisit: first live session.
- **N15** (minor) A discard reboot that could not be sent before the reconnect deadline is not kept pending across runs, so a later connect lets the guard's removal write into a transaction that may still be open (its `set_channel` is then held in RAM only, per the firmware source). Owner: Phase 3 app chat (persist "discard pending" per node). Revisit: Phase 3.
- **N16** (security, user decision; live-session spec adversary #7) On a node whose crew match holds, the send gate allows a `PRIVATE_APP` packet on any channel index, so an envelope written with `channel` 1 between SOS steps 2 and 4 would go out on public LongFast (header readable). MeshKit's engine writes envelopes on the crew channel index it looked up (0 in crew-only), so this needs a buggy or future caller. Option: section 1 says `channel = 0` and a new final refusal `notCrewChannel` (vector `crew_node__envelope_broadcast_ch1` would flip). Owner: user decision, then spec. Revisit: Phase 3 (SOS UI).
- **N17** (data-loss, minor in practice; adversary #9) The engine seals a text for the node number of the session it first tries, before the send gate runs; a text first tried on another (non-matching) node is then bound to that node's number and fails with "node changed" on the crew node. Fix: the engine asks the gate before sealing. Owner: Phase 3 app chat. Revisit: before the app can switch nodes.
- **N18** (bug, user decision; adversary #12) An SOS interrupted on a node whose crew match does not hold leaves public LongFast at index 1, which the connect removal never deletes (crew nodes only), and every later SOS then fails its precondition. Option: on a non-matching node, accept exactly the SOS channel at index 1 as step 1's precondition and let step 4 remove it. Owner: user decision. Revisit: SOS UI.
- **N19** (security, low; adversary #5 and #6) A `set_channel` 0 that breaks the match counts only once accepted, and nothing stops the engine from writing in the 2 s after a discard reboot was written. Option: a breaking write counts from the moment it is written; the gate also refuses while a discard reboot is pending or sent. Owner: Phase 3 app chat with N15. Revisit: Phase 3.
- **N20** (minor; adversary #4, #11) No vectors for the order of events (handshake, own channel writes, link loss, `FromRadio.rebooted`, refresh) that make the gate's "current view"; the adversary's `send_gate_sequence` and `needs_decision` proposals are kept in `tools/validation_proposals/` (not adopted; its 17 `send_gate_current_text` cases were adopted, and `tools/vectors/generate.py` reads them from that folder). Owner: spec owner. Revisit: when the spec is finalised.
- **N21** (minor, spec gap, user decision; exit review) A text already handed to the node (`handedToNode`/`heardOnMesh`) whose node then fails the crew match is never attempted again and never ends: the 12 h expiry covers only `queued` texts, and the attempt limit is never reached. Same for a handed text whose link stays down. Option: any unfinished text fails `expired` 12 h after `sent_at_ms` (a later attempt would be `stale` at receivers after 24 h anyway). Owner: user decision, then spec 11. Revisit: Phase 3.
- **N22** (minor; exit review) One crew per `Session`: the last `requireCrew` wins, while spec 13.5 says the crew of a `PRIVATE_APP` packet is the crew that sealed it; and a `Session` with no crew sends `PRIVATE_APP` ungated. No caller has two crews or sends envelopes without the engine. Option: carry the sealing crew per packet, and refuse `PRIVATE_APP` while no crew is set. Owner: Phase 3 app chat. Revisit: multi-crew support or a second envelope sender (roster).
- **N23** (minor; exit review) A dump that lost its slot-0 frame keeps the send gate shut for the whole connection, and `send-text` then says "not configured for this crew". Option: re-read the dump once when a crew is set and slot 0 is missing (as 13.4 does for the plan). Owner: Phase 3 app chat. Revisit: if the live session or the app ever sees it over BLE.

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

- **2026-10-05, scaffold + Phase 2a (crypto/spec), no hardware.** Done: toolchain (protoc 36.2, protoc-gen-swift 1.38.1, venv with `cryptography` 46.0.3 only); package scaffold (`MeshProto` generated from Meshtastic protobufs pinned at `v2.8.1` + `proto/festy_mesh.proto`, `MeshKit`, `meshctl` stub); `spec/PROTOCOL.md` v1 draft and 216 vector cases in `spec/vectors/` (generated by `tools/vectors/generate.py`, independent of both implementations); Swift `Sources/MeshKit/Crew/` (crew key, QR invite, envelope seal/open, replay window) with `swift test` 90 passed / 0 skipped; Python reference `tools/ref_python/` with 80 unit tests; both checkers pass all vectors (a mutation test confirmed both detect corrupted vectors). UNVERIFIED: anything on real radios or phones (nothing here has touched a node), `want_ack` behaviour, whether the node firmware passes a 232-byte `PRIVATE_APP` payload on the crew channel at `hop_limit` 3, the 11-char channel-name rule on real firmware, CryptoKit vs Android AES-GCM interop (only Python `cryptography` checked), the keyId == 0 path (needs a brute-forced key; absent-field handling is only covered by the spec).
- **2026-10-06, Phase 1a transport + session core, no hardware.** Done: shared interfaces (`MeshTransport` moving whole FromRadio/ToRadio, `PacketSender`, `MeshClock`, `NodePosition`); `StreamFramer` (serial 0x94 0xC3 framing, resync, debug text); `MockTransport` + scripted `MockNode` + fixtures; `SerialTransport` (macOS, termios, tested over ptys) and `RecordingTransport` (captures to `NNNNNN-from.bin`/`-to.bin` + `index.jsonl`); `Session` actor (want_config handshake with nonce, NodeDB, packet ids, QueueStatus-aware sending, Routing ack/failure tracking, reconnect with backoff, in-place and cable-drop restart, heartbeat); `DeliveryEngine` (persistent outbound queue, backoff + jitter, receipt batching, delivery state machine, replay window persistence); `LocationSourceSelector` with node/phone sources (switches both ways, 15 s handover delay); `meshctl` (`ports`, `nodes`, `send-text`, `watch`, `record`, `decode`, crew mode for `send-text`/`watch`); policy written down in `spec/PROTOCOL.md` section 11. Integration tests wire two full stacks through a lossy simulated air (11 scenarios plus seeded soak) and found and fixed a real Session queue-slot race. Checks: `swift build` 0 warnings, `swift test` 539 passed / 0 skipped / 0 failed (6 runs in a row), Python vectors 216 OK + 80 unit tests, iOS Simulator build of the library OK, `meshctl --help` runs, festy_app untouched. No real captures existed (`Tests/Fixtures/real/` absent), so every fixture is synthesized from the pinned protobufs. UNVERIFIED: everything on a real node or serial port (no real `/dev/cu.*` was opened); firmware behaviour assumed from memory: handshake message order, one `QueueStatus` per phone packet, Routing ack carrying `request_id`, `want_ack` on a broadcast (implicit ack from a rebroadcast), `FromRadio.rebooted` on a live link, `ToRadio.heartbeat` keeping the API session alive, whether the wake bytes need the ~100 ms pause the Python client uses, DTR/HUPCL/`TIOCEXCL` behaviour on a real CDC port, the 232-byte `PRIVATE_APP` payload on the crew channel. Phase 0 captures should replace or supplement the synthesized fixtures (`meshctl record --out <dir>` produces them; `RecordingTransport.readCapture` loads them).
- **2026-10-06, validation pass over Phase 2a + 1a (review only, no new phase), no hardware.** Reviewed by read-only subagents: `Crew/` security twice (gpt-5.3-codex through the security-review type, which only reviews diffs and so ran on a temporary worktree; claude-opus-5-5-high as a general reviewer), `Session/`/`Delivery/`/`Location/`/`Transport/` bugs (gpt-5.3-codex), and spec conformance from `spec/PROTOCOL.md` alone (claude-opus-5-5-high: adversarial case list plus 181 vector proposals, kept outside the repo, not adopted). Both implementations pass all 216 + 181 cases. The one Swift failure was the test harness: `JSONSerialization` drops a leading U+FEFF from strings, so `VectorTests` now loads with `JSONDecoder`. Fixed, each with a regression test: the replay window is saved with every accepted envelope (it used to be throttled to 5 s, so a crash reopened replays); `sealedFromNode` must be saved before the first send and a failed save when queuing throws `DeliveryError.storageFailed` (nonce reuse under a new node number); `FileDeliveryStore` throws on a read error instead of quarantining, and the engine writes nothing until a load succeeds (a locked or unreadable file was overwritten with an empty queue); meshctl state is per crew and node (`~/.meshctl/<keyId>/<node>/`) under an exclusive `flock` (two processes shared one file and nonce state); `RecordingTransport` redacts channel PSKs (= the crew key), the BLE fixed PIN and the node private key from captures by default (`CaptureRedaction`; live traffic untouched); `CrewKey` reflection is redacted (`dump` printed the key); meshctl refuses a text containing a crew link, never echoes one in errors, and takes `--crew-file`. Swift 6 concurrency warnings in two test files (the old 0-warning claim never compiled the tests) are fixed. New `tools/check.sh` gate (strict build with `-warnings-as-errors` including tests, `swift test` xN, iOS Simulator build, Python vectors + unit tests, `tools/check_secrets.py` scan of tracked files and captures, festy_app clean). Checks: gate passes with 551 tests x6 and 0 failures, 0 warnings, 216 vectors, 80 Python tests, 0 secret findings; festy_app untouched. Open for the user (spec): open-check order of version vs parse (section 3.3 vs 7) and "standard protobuf parsing" vs the pinned decoding rules (stock Kotlin decoders would accept vectors that must fail); which fromNode the sender seals with; varint overflow and field numbers >= 2^29; QR `=` in a value and percent-encoded parameter names; duplicate receipts as list or set; section 11 details (cap before or after jitter, what follows 10 refusals, the 201st text, receipts for authentic but invalid bodies, the "few seconds" flow-control wait); the PSK being the crew key (a captured node can read and forge everything); replay-window eviction and flooding, re-receipt amplification, a forward clock jump emptying the window, and msgId-prefix suppression (all insider or spec level); whether to adopt the 181 proposals (incl. a keyId 0 case). Open minor: a refusal of an older attempt arriving more than 15 s late is ignored; `delivery.json` permissions and iOS data protection class; corrupt files pile up; `Codable` writes the raw key and `envelopeKey` is public; `ReplayWindow` decoding is not validated; display-name spoofing characters (Phase 3). UNVERIFIED: everything on real nodes, BLE and firmware; whether the firmware sends `SecurityConfig.private_key` to the phone (redaction assumes it may, which contradicts the "can't be read" note above); iOS data protection behaviour on a locked device; CryptoKit vs Android interop.
- **2026-10-07, spec decisions + hardening pass (spec Draft 2, no new phase), no hardware.** Applied the user's twelve decisions. (1) **Key separation:** the channel PSK is now `HKDF-SHA256(crew key, salt empty, info "festy-mesh/v1/channel-psk", 32)`; the node gets only that PSK, the QR still carries the crew key, envelope key and keyId unchanged; Swift `CrewKey.channelPSK` (the old `psk` is gone, `envelopeKey`/`rawBytes` are internal), Python `festy_mesh.crew.channel_psk(bytes)`, `meshctl channel-psk --crew-file <path|->` (prints `base64:<std base64>`, the form `meshtastic --ch-set psk` takes) and `meshctl channel-name --crew-file ...`; residual risk (positions protected by the PSK only) in spec sections 1 and 12. **Effect:** `NodeConfig` must write `CrewKey.channelPSK`, never the crew key; `tools/configure-node.sh` (owned by the Phase 0 chat) must get the PSK from `meshctl channel-psk` instead of using the key file directly, and any node already configured with a raw crew key must be reconfigured (channel name `fm<keyId>` is unchanged). (2) version checked first (section 3.3); (3) normative hand-written decoding rules (section 3.2; Swift `WireReader`, Python `protobuf_min`); (4) senders seal with the handshake node number, never 0 (the engine used to seal under 0 on `.ready(0)`: fixed); (5) strict QR (exactly one `=` per item, names never decoded, only `n` decoded); (6) receipts a list on the wire, a set to the receiver; (7) section 11 rewritten from the implementation (cap before jitter, 10 refusals, 201st text rejected, 5 s / 30 s flow control) plus no receipt for authentic invalid bodies; (8) at most one re-receipt per pair per 60 s (`DeliveryConfig.reReceiptIntervalMs`); (9) threat model (section 12); (10) late refusals refunded and counted, `delivery.json` 0600 / directories 0700 / iOS `completeUntilFirstUserAuthentication` / 3 quarantined files kept, stored `ReplayWindow` validated (a bad window alone is replaced by an empty one), `CrewKey`/`CrewInvite` no longer `Codable`; (11) `--crew` warns as development only, `--crew-file` preferred; (12) the 181 validation proposals adopted into `tools/vectors/generate.py` with an oracle written from the spec that cross-checks every expected result, plus Draft 2 cases and a real keyId 0 key: 444 vector cases (Python's checker counts 445: it also counts the replay file header), both implementations pass. Proposals kept in `tools/validation_proposals/`. Work split: spec, generator, plan and git by the orchestrator; three subagents on disjoint files (Swift `Crew/`, Python reference written from the spec only, `Delivery/` + meshctl). Exit review by two read-only subagents given no conclusions: gpt-5.3-codex (spec + Swift) found a crash loop from an out-of-range timestamp in `delivery.json` (fixed: stored values bounded on load, out of range = corrupt file) and a replay sequence counter that could wrap from a crafted file (fixed: `nextSeq` <= 2^63 - 1 on load), no crypto misuse; claude-opus-5-5-high (spec only, as an Android implementer) listed 23 ambiguities: 18 clarified in the spec to match both implementations (two new vectors pin "known fields are per message"), A17 (untestable MUSTs) rejected, four left open for the user (below). Also corrected after a subagent report: section 9 no longer claims save-before-show (MeshKit shows a text, then saves; a crash in between can show it twice); "last arrival" for receipts defined. Checks: `tools/check.sh` passes (0 warnings, 615 tests x3, iOS Simulator build, 444 vectors in both implementations, 151 Python tests, secret scan 0 findings, festy_app untouched). Open for the user: the real payload ceiling (the firmware may cap the encoded `Data` at 239 bytes, leaving about 231 for the payload, so the 232-byte worst-case text may not fit; measure in Phase 0, the text cap may drop); node configuration (crew channel as primary at index 0, `channel_num`, region and preset, MQTT flags) still unspecified; replay window eviction by ordinary traffic over 4096 envelopes a day (documented as accepted; a persisted eviction floor would close it); save-before-show ordering; roster behaviour. UNVERIFIED: everything on real nodes and phones, including the derived PSK on firmware (`--ch-set psk base64:...`), the 232-byte payload, iOS data protection on a locked device, CryptoKit vs Android interop.
- **2026-10-07, Phase 1b BLE transport (macOS first, iOS-compatible), no real Bluetooth.** Re-pinned `proto/meshtastic` to `v2.7.26` (the stable firmware both Phase 0 nodes run; user decision) and regenerated `MeshProto`; the only code effect was `MeshPacket.hasRxTime` disappearing (0 now means absent). Firmware facts read from the 2.7.26 source and the BLE API docs, and built in: service and ToRadio/FromRadio/FromNum UUIDs; ToRadio is write-with-response only, at most 512 bytes; FromNum is notified with 0 during every config dump, and nonzero values are a per-boot counter (the characteristic keeps its last value across connections); the nRF52 code drops a ToRadio identical to the previous write; heartbeat nonce 1 asks the node to broadcast its NodeInfo. **Session fix:** the heartbeat nonce now varies and is never 0 or 1 (a fixed heartbeat would reach an nRF52 node once). New `Sources/MeshKit/Transport/BLE/`: a thin `BLECentral`/`BLEPeripheral` seam, `CoreBluetoothCentral` (private serial queue, error mapping, iOS restore identifier), and `BLETransport: MeshTransport` (connect and setup deadlines, a FIFO of single writes with response capped at `min(512, maxWriteWithResponse)`, coalesced drain until an empty read after connect, every FromNum notification and every write; a lower nonzero FromNum on one connection means "node rebooted" and drops the link; `restored(central:)` for iOS state restoration). `meshctl`: `--ble auto|ID|NAME`, `--ble-timeout`, `ble-scan [--json]`, a 90 s handshake deadline over BLE, and an embedded Info.plist (`NSBluetoothAlwaysUsageDescription`, linked by `-sectcreate` in `Package.swift`, macOS only; library consumers are unaffected). Work split: seam, Package.swift, Session, plan and git by the orchestrator; subagents on disjoint files (transport, CoreBluetooth, fake-peripheral tests, meshctl). Exit review by two read-only subagents with no conclusions given: gpt-5.3-codex on `Transport/BLE/` reported nothing. The orchestrator found that a close the stack never confirms would hang `disconnect()`, `Session.stop()` and every redial; this is fixed (bounded by `operationTimeoutMs`) with a regression test. claude-opus-5-5-high on meshctl + Package.swift reported 9 findings. Fixed with tests: advertised names are printed through `CLIFormat.clean`, which now also strips C1 controls (security: a stranger's name could inject terminal escapes); a warning when the node is already connected to this Mac by another app (the two apps share one FromRadio queue); `MESHCTL_NO_BLUETOOTH`, which every subprocess test sets, so `swift test` can never create a real central; a test that the binary embeds the usage string; the linker flag is limited to macOS. Deferred (minor): name lookup stops at the first advertised match; the silent wait while the Bluetooth permission prompt is up; 90 s can be short for a first pairing (use `--timeout`); the hint points at `docs/hardware.md`, which the Phase 0 chat has not committed yet. Checks: `tools/check.sh` passes (0 warnings, 744 tests x3, of which 99 are transport/CoreBluetooth tests on a fake peripheral and 24 are meshctl BLE tests; iOS Simulator build; 445 vector cases; 151 Python tests; secret scan 0 findings; festy_app untouched); `meshctl --help` lists the BLE options. Seen once in four gate runs: `IntegrationSoakTests` (mock transport, unrelated to BLE) delivered 27 or 29 texts where it requires at least 30. That was 1 failure in 30 isolated runs here and 0 in 30 at `1726e66`; the loss pattern changes per run with random nonces, and the threshold was left alone. Phase 0 (`docs/hardware.md`, steps 1 to 4) confirmed: the private key reaches a serial client (BLE untested); undecryptable packets reach the client with `channel` as a hash (`Session` already drops non-decoded packets); our own position broadcasts come back to the client (for `NodeLocationSource`); `NodeConfig` must write channels before the position config. There were no real captures, so none of the 1a UNVERIFIED assumptions could be checked. UNVERIFIED: everything on real CoreBluetooth and nodes (nothing here opened a Bluetooth connection), including the macOS pairing dialog and TCC prompt, the encrypted characteristics, FromNum behaviour, long reads and write-with-response on ESP32 nodes, `maxWriteWithResponse` values, iOS state restoration and background mode, the 20/60/90 s deadlines with a real pairing, and whether the private key is also sent over BLE.
- **2026-10-07, agent setup (tooling only, no new phase, no code change).** Moved the working rules from `AGENTS.md` into `CLAUDE.md` (Claude Code does not load `AGENTS.md`), added "Orchestrating a session" (the rules kickoff prompts used to repeat, plus a standing exit review), and added three project subagents in `.claude/agents/` (shared with Claude Code, `model: inherit`) and `.cursor/agents/` (Cursor copies that pick models): `meshkit-verifier` (composer-2.5-fast), `meshkit-code-reviewer` (gpt-5.3-codex, readonly) and `meshkit-spec-adversary` (claude-opus-5-5-high), based on the validation pass's briefs. `tools/check.sh` passed. UNVERIFIED: the agent-file model IDs (Cursor's docs list none; these are the IDs the validation pass used through the Task tool), whether `readonly` would have blocked `tools/check.sh`, and how Cursor treats the Claude Code `tools:` field. Review after the next phase.
- **2026-10-07, Phase 2b NodeConfig (software only, no real node).**
  - **Step 0:**
    - The integration soak is now deterministic: seeded jitter and nonces, loss keyed on packet content, and one clock event at a time. The retry policy and the 30-of-40 floors are unchanged.
    - New test `testSoakIsDeterministicForASeed`, plus a 200-seed sweep held to a Bernstein bound (an analytical model gives 0.9599, the bound is 0.860, observed 0.960). The lowest seed delivered 32, so no seed fell below 30.
    - 100 isolated runs: 0 failures, every per-test signature identical. The sweep hash differed in 9 of 100 runs (N10).
    - Private-key claim corrected (no design change). Deferred findings list added. Handoff report template added to `CLAUDE.md`.
  - **Spec:** section 13, provisional ("Pending Phase 0 decision").
    - The crew-only plan, the diff and readback, the admin message profile, the connect removal, the direct-packet rule and SOS.
    - Clarified after the exit review: incomplete dumps, exact writes, guard timing, SOS step order, name and PIN edge cases.
    - `node_config.json`: 20 plan, 29 plan error and 54 diff cases plus SOS, 31 of them from the spec adversary, produced by the generator.
  - **Code:**
    - `NodeConfigPlan`, pure and checked by the vectors.
    - `NodeConfigExecutor`: check, apply, removal, SOS and connect guard, serialised, with reboot and reconnect handling for serial and BLE.
    - `Session`: config state without the security section, `refreshConfig`, the direct-packet guard, which also blocks when a dump lacks a slot, and `isFromMe`.
    - Phase 0 requests 1 and 2: own echoes are marked, packets with a channel hash are dropped.
    - `meshctl configure-node` (`--check-only`, `--ble-pin-file`, `--json`) and `meshctl sos`. `watch` shows `(echo)`.
    - Python reference `festy_mesh/node_config.py`, written independently, agrees on every vector.
  - **Tests:**
    - Firmware model `MockFirmware`: coercion, licensed mode, managed mode, PRIMARY demotion and reboots.
    - 23 executor, 5 real-capture, 3 echo and 6 CLI tests.
    - The real-capture tests replay Phase 0's download from a crew-only node: only the redacted `channel[0].name` and `channel[0].psk` differ from the plan.
  - **Exit review:** see the handoff. Fixed with regression tests: an incomplete dump enabling direct packets, and a missing own user making `set_owner` guess `is_licensed`. Decisions: N5 to N8.
  - **UNVERIFIED:** everything on a real node (live-session checklist above).
- **2026-10-07, agent setup revised after Phase 2b (tooling only, no code change).** Phase 2b confirmed the agent-file model IDs (`gpt-5.3-codex`, `claude-opus-5-5-high`, `composer-2.5-fast`) and showed that Cursor's `readonly: true` blocks every shell command in a subagent. Changes: `meshkit-code-reviewer` is no longer `readonly` (it may run existing tests in `.build-review/` to confirm findings but never edits the repo), reads the Key decisions and Deferred findings so it lists challenges to them separately instead of as bugs, and reports how each finding was confirmed; one severity scale (contract-breaking, security, data-loss, bug, minor) for both reviewers, and briefs no longer redefine it; `meshkit-verifier` reports the HEAD and `git status` it checked (its Phase 2b run predated the last fix); new `meshkit-python-reference` (gpt-5.3-codex in Cursor) for the independent Python side; `CLAUDE.md` now says to stage new files before the final gate (the secret scan reads the index) and to re-run the gate if the tree changed after it. UNVERIFIED: how Cursor treats the Claude Code `tools:` field.
- **2026-10-07, Phase 0 hardware bring-up (hardware chat; commits `4dd4bdb` to `4830881`; logged here by the Phase 2c chat).** Done on two T1000-E at 2.7.26, over USB serial only (details and evidence in `docs/hardware.md`):
  - Steps 1 to 7 VERIFIED. Layout `crew-only` is the only layout the app supports: the crew channel alone at index 0, no public channel except during an SOS (added at index 1 and removed in 0.2 to 0.3 s, no reboot).
  - Relaying comes from the shared frequency (`lora.channel_num` 20, LongFast) and `rebroadcast_mode` ALL, not from a public channel: a crew-only node relayed 13 stranger packets in 10 min.
  - A position request to a node with no client is answered in 1.66 s on the crew channel; replies are limited to one per 3 min.
  - Payload ceilings on `PRIVATE_APP`: 231 bytes broadcast, 219 direct (PKI); `TOO_LARGE` from our own node in between; silent drop above 233. User decision: text cap 160 bytes (envelope 212), applied in Phase 2c.
  - `want_ack`: on a broadcast, any relay's rebroadcast is the ack, and MAX_RETRANSMIT does not mean nobody got it; on a direct packet, the real ACK comes from the destination (an ack from our own node is a relay's implicit ack).
  - Other facts: undecryptable packets reach the client with a channel hash; our own `PRIVATE_APP` sends are never echoed; no direct pings while the SOS channel exists.
  - `configure-node.sh`: requires a PIN (100000 to 999999, not 123456); device telemetry 1800 s applied to both nodes and read back; both nodes match the settings list.
  - Three redacted captures in `Tests/Fixtures/real/` (coordinates zeroed).
  - **UNVERIFIED:** everything over BLE, an SOS sent to strangers, battery (step 8, redo 2026-10-08), multi-hop and outdoor behaviour.
- **2026-10-07, Phase 2c payload limits and node-config decisions (software only, no real node).** **The Phase 2a headroom decision ("a max text envelope is 232 of 233 bytes, 1 byte of headroom") was reversed by hardware evidence:** Phase 0 measured 231 bytes for a broadcast and 219 for a direct packet, so a 180-byte text never left the node.
  - **Spec Draft 4:**
    - Section 6 rewritten: node limits 231/219/233 with their firmware reasons; worst-case envelopes 212 (text 160), 209 (10 receipts) and 154 (roster); seal guard `MAX_ENVELOPE_BYTES` 219; client send limits 6.3, checked before writing.
    - `TOO_LARGE` (`QueueStatus.res` 7, or a routing result from our own node) is permanent; a text fails at once as `failed(tooLarge)` (section 11).
    - Section 13 (still provisional):
      - a required PIN (100000 to 999999, not 123456; development-only "keep node PIN");
      - device telemetry on, every 1800 s;
      - the crew-match gate on connect (`notConfiguredForCrew`);
      - the discard reboot (`reboot_seconds` 2) after a failed write inside the transaction, with special rules for the commit.
    - Vectors: 626 cases (`node_config` gains `connect` and `transaction_abort`), 31 of the new ones from the spec adversary.
  - **Code:**
    - `CrewCipher.maxTextBytes` 160 (the one text-cap constant).
    - `Session.send` limits by destination: 231 broadcast, 233 own node, 219 otherwise.
    - `PacketOutcome.tooLarge` and `DeliveryFailure.tooLarge`, never retried; a refused receipts chunk is dropped.
    - `NodeConfigPlan`/`NodeConfigExecutor`: the PIN rule, telemetry, the gate, the discard reboot, `commitUnconfirmed`, and a guard that skips the executor's own re-reads.
    - `meshctl configure-node`: `--ble-pin-file` required (exactly six ASCII digits), `--dev-keep-node-pin` warns.
    - `meshctl send-text` applies the 231/219/233 limits.
    - Python reference updated independently from the spec.
    - Proto comments fixed and `MeshProto` regenerated.
  - **Found and fixed:** a text whose first save failed could still be sent once the store recovered (regression test in `DeliveryPersistenceTests`). N10: the soak sweep is now deterministic (serial executor in the test harness; 68 of 68 stressed sweeps identical).
  - **Gate:** `tools/check.sh` runs the 200-seed sweep in test run 1 only. A deliberately broken sweep was shown to fail the gate.
  - **Exit review:**
    - The spec adversary found 15 gaps: 8 fixed in the spec; N11 and N12 for the user; PIN persistence left to Phase 3; 3 rejected with reasons.
    - The code reviewer found 1 bug: `send-text` refused 220 to 233 bytes to our own node. Fixed, with a test.
    - N5, N6, N7 and N10 resolved; N11 to N15 added.
  - **UNVERIFIED:** everything on a real node:
    - the 160-byte text over the air;
    - `QueueStatus.res` 7 for `TOO_LARGE`;
    - the discard reboot and whether `reboot_count` changes;
    - the crew-match gate;
    - device telemetry on air.

## Spec decisions made while writing PROTOCOL.md (Phase 2a)

These refine the plan's "App envelope" section; they are in `spec/PROTOCOL.md`.

- **No separate `msgId` field.** `msgId` is the first 8 bytes (BE) of the 12-byte random nonce. This saved 9 bytes so the plan's 180-byte text cap still fit, with a max text envelope of 232 of 233 bytes (1 byte headroom). **Reversed by hardware evidence (Phase 0 step 6, applied in Phase 2c):** the node sends at most 231 bytes in a broadcast and 219 in a direct packet, so the 232-byte envelope never left the node; the text cap is now 160 bytes and the largest envelope 212 (19 bytes under 231, 7 under 219).
- **Key separation.** The crew key is never used directly: the channel PSK, the AES-GCM key and the 4-byte `keyId` all come from HKDF-SHA256 (empty salt, `info` `festy-mesh/v1/channel-psk`, `.../envelope-key` and `.../key-id`). The channel PSK was the crew key itself until Draft 2 (2026-10-07).
- **AAD** = version, type, keyId (BE), and the Meshtastic `from` node number, so a ciphertext cannot be replayed as another node's.
- **Every body starts with `sent_at_ms`** (< 2^42) and the replay window rejects anything older than 24 h or more than 10 min ahead, so recorded RF packets cannot be replayed after the cache forgets them. Dedupe cache is 4096 entries keyed by `(fromNode, msgId)`.
- **Limits:** text 1 to 160 UTF-8 bytes (180 until Phase 2c); receipts 1 to 10 per envelope; uid 1 to 64 bytes; display name 1 to 32 bytes.
- **Crew channel name** for the node = `fm` + keyId as 8 hex digits (10 chars, under the firmware's 12-byte limit including terminator).
- **QR** = `festymesh://join?v=1&id=<keyId hex>&k=<base64url key>&n=<percent-encoded name>`.

