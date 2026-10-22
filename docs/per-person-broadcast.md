# Per-person broadcast: research and bench test (draft, 2026-10-20)

Status: RESEARCH, nothing built. Bench test of design D PASSED on air 2026-10-20/21 (section 3, Results; `docs/hardware.md` step 9). Question (Natan, 2026-10-20): instead of a user being in several crews, every person sends their own location and events, and everyone who has them as a friend (or shares a crew) receives them. **Natan, 2026-10-20: no cap on the number of friends.** Sources: this chat's own review, plus an independent Fable review that did not read `festy_app/docs/multi-crew-plan.md`. Firmware claims marked (source) were read in `meshtastic/firmware` tag `v2.7.26.54e0d8d`.

## 1. Firmware facts that decide the design

- **The node forwards to the phone every broadcast it hears, plus every packet addressed to it, whether it can decrypt it or not.** (source: `src/modules/RoutingModule.cpp` 36-38 and 86-93, `isPromiscuous`, `encryptedOk`; `MeshService::handleFromRadio`). Already measured: `docs/hardware.md` step 4(b), "The firmware hands packets it cannot decrypt to the client". It withholds only direct packets between two other nodes and broken frames. No setting limits forwarding to "my channels".
- **A packet the node cannot decrypt reaches the phone with its ciphertext intact,** plus `from`, `id` and the 1-byte channel hash in `channel`. (source: `src/mesh/Router.cpp` 478-505: the node decrypts into a scratch copy, so on failure `p->encrypted` is untouched.)
- **Channel encryption is AES-CTR with the channel PSK, nonce = packet id (8 bytes LE) + from node (4 bytes LE) + 4 zero bytes.** (source: `src/mesh/CryptoEngine.cpp` `initNonce`, `encryptPacket`.) Any client that holds a PSK can therefore decrypt a packet the node could not.
- **Phone-side load is set by everything on the air in range, strangers included,** so it is the same for every design below. The phone's work per unwanted packet is a lookup; airtime (the firmware stops sending above 25% to 40% channel use) caps it at roughly one packet every 3 to 4 s (estimate). Phone battery cost: **UNVERIFIED**, never measured.
- **To-phone queue:** 32 packets on nRF52 (T1000-E), 8 on classic ESP32; when full, new non-text packets are dropped. See N75 in `decisions.md`. (source: `src/mesh/MeshService.cpp` 319-331, `src/mesh/mesh-pb-constants.h` 17-21.)
- **D needs `device.rebroadcast_mode` `ALL`:** with `LOCAL_ONLY` or `KNOWN_ONLY` the node drops encrypted non-PKI packets before forwarding them (source: `RoutingModule.cpp` 14-20; not tested on air). The node plan already writes `ALL` (spec 13.3, operation 4).
- **The 2.8 firmware line no longer passes undecryptable packets to the phone (source read 2026-10-22, not tested on air).** Since upstream #10967 (commit `d6b12ea`), `Router::handleReceived` gives a packet for an unknown channel the verdict `OPAQUE_RELAY_ONLY`, relays it and releases it before any module runs, so `RoutingModule` never forwards it (`src/mesh/Router.cpp` at `v2.8.1.8e6a88d` 1756-1765; `DECODE_OPAQUE` 861, 1170; same on `develop`, 2.8.2). In `v2.8.0`, `v2.8.1` (alpha) and `develop`; not in `v2.7.26` or `master` (2.7.27). So design D works only on 2.7.x unless upstream restores it (N81, `docs/upstream-forwarding-ask.md`).
- **A packet the phone encrypts itself goes on air unchanged (2.7.26 source read, not tested on air).** `MeshService::handleToRadio` sets `from = 0` and keeps the phone's `id` (it makes one only if `id` is 0) (`src/mesh/MeshService.cpp` 189-194); `Router::send` sets `from` to the node's own number (339) and encrypts only a `decoded` payload, so an `encrypted` one is sent as is (348-372); the radio header takes `channel` from the packet as given, never rewritten to a hash (`RadioInterface.cpp` 981). So the phone must set `id` (non-zero), put the friend channel's hash in `channel`, encrypt with its own node's number as `from` in the nonce, and set `hop_limit` itself. A broadcast first passes through the node's own receive path (`sendLocal`, `Router.cpp` 258-260), where decoding fails and the packet stays encrypted; a unicast with `channel` 0 gets the NodeDB channel index (263-267), so a hash of 0 cannot be sent as a unicast. Side effect: `PhoneAPI::handleToRadioPacket` reads `decoded.portnum` from the union, which for an encrypted packet is the length plus 2 ciphertext bytes, and adds an entry to the `lastPortNumToRadio` map per send until the phone reconnects (`PhoneAPI.cpp` 828-867, `PhoneAPI.h` 58): heap growth, not a crash. Pings by pre-encrypted send look possible on 2.7.26; air test still needed.
- 8 channel slots per node; the node's own position goes on the lowest-index channel with non-zero precision; native positions cannot be PKI-encrypted (`docs/hardware.md`, steps 4 and 5; `Router.cpp` 653-655).

## 2. Designs

| | A. Friends' channels on my node | B. One shared festy channel + per-person envelope keys | C. Meshtastic PKI DMs per friend | **D. Own channel per person, receiver's phone decrypts** |
| --- | --- | --- | --- | --- |
| Friends | 6 to 7 (slots) | unlimited | 3 to 5 (airtime) | **unlimited** |
| Airtime per update | 1 broadcast | 1 broadcast | N packets | **1 broadcast** |
| Native node position | yes | must be off (readable by every app user) | not possible | **yes, on my own channel** |
| My phone dead | friends still get my position, pings work | no position | no position | **friends still get my position** (their phones decrypt); pings to my node do not work |
| Strangers / other app users read | nothing | headers, names, telemetry of every app user | nothing | **nothing** |
| Unfriending | rewrite a slot on every friend's node | push a new key (no node write) | regenerate node key, reboot | **rotate my key: one write to my own node + push to remaining friends** |
| Extra risk | slot management | NodeInfo exchange grows with the square of app users; 80-node NodeDB fills | not a broadcast design | relies on undocumented forwarding of undecryptable packets (works on air, step 9) |

Rejected: A (cap, Natan 2026-10-20), C (airtime). B works but gives up the node's own position.

### D in more detail (the candidate)
- **Node.** Exactly today's `crew-only` layout, with a personal key in place of the crew key: slot 0 = my channel (`channelPSK` derived from my key, precision 32). Spec section 2's derivation is reused unchanged.
- **Sending.** My node beacons my position natively; my phone sends events and texts as envelopes on my channel, sealed with my `envelopeKey`. One transmission reaches every friend.
- **Receiving.** My node cannot decrypt my friends' packets and forwards them encrypted. My phone looks up the sender's key by `from` node number (exact; the 1-byte hash is only a hint), decrypts the Meshtastic layer itself (AES-CTR above), then opens any envelope as today. Strangers' packets fail the lookup: no crypto, dropped.
- **Crews.** A crew becomes a set of people who hold each other's keys. Crew-only chat can be an envelope sealed with a crew key, carried on the sender's own channel (the reader needs both keys).
- **Costs.**
  - A friend's update reaches me only while my phone is connected. The node does not store packets it cannot decode in its NodeDB, so after a disconnect only the to-phone queue covers the gap (N75).
  - No "where are you" request to a friend's node, since their node cannot decrypt mine.
  - A wire-level dependency on Meshtastic's channel cipher: spec text and vectors, and Android must implement it too.
  - The forwarding behaviour carries a `FIXME` in the firmware (`RoutingModule.cpp`: "move this to a non promiscuous PhoneAPI module?"), so it could change in a future firmware. Pin the firmware and re-check at every bump.
- **Unchanged.** Envelope format, key derivation, node configuration plan, SOS.

## 3. Bench test (Natan approved, 2026-10-20)

Goal: prove design D on real radios before any spec work, and measure N75. The original two-slot test for A was dropped, because A is out (friend cap). Needs Natan, FSTA and FSTB, the Mac. Standing rules: `docs/hardware.md` (never print or screenshot a key, PSK, invite or PIN; keys live in files only). No phone may be connected to FSTA or FSTB during the test (a client drains the to-phone queue). The nodes lose their current crew setup: note which crew file each had and re-run `configure-node.sh` with it afterwards (step 7).

1. **Two personal keys.** Make two throwaway 64-hex keys in files `keyA`, `keyB` (a fresh crew key each, so each node gets its own channel). Configure with `tools/configure-node.sh --layout crew-only --crew-file keyA --ble-pin-file <pin>` on FSTA, and the same with `keyB` on FSTB. Re-run both with `--check-only`: expect no differences.
2. **Capture with B's phone off.** FSTA on USB: `meshctl record --port <FSTA port> --out <dir> --duration 900`. FSTB on battery, no client connected, 3 to 10 m away, outdoors or by a window. FSTB beacons natively every 120 s.
3. **Decrypt offline.** `tools/ref_python/.venv/bin/python tools/bench/decrypt_foreign.py <dir> --key-file keyB` (AES-256-CTR under B's PSK, nonce `id u64 LE ‖ from u32 LE ‖ 0u32`, then `meshtastic.Data`; prints no key or coordinates; `--self-test` checks the plumbing only, since it encrypts with the same function, so this step is the real check of the cipher). Expect `POSITION_APP` with `precision_bits=32`, `NODEINFO_APP` and `TELEMETRY_APP` from FSTB; strangers' packets stay "undecoded, no key".
4. **Envelopes.** With FSTA still recording (a new `record` run if step 2 ended), FSTB on a second USB port: `meshctl send-text "bench d" --crew-file keyB --count 5 --every 20`. The script decrypts the channel layer, then opens each envelope with `keyB` through the Python reference. Expect 5 of 5 texts.
5. **Queue (N75).** Disconnect the client from FSTA. Send `meshctl send-text "q" --crew-file keyB --count 40 --every 15` from FSTB (about 10 minutes, below the 25% channel-use limit). Reconnect FSTA with `record`; count how many of the 40 arrive, and which ones (expect at most 32 packets of any kind, the oldest kept).
6. **Ping (expected to fail).** `meshctl send-text` cannot request positions; skip unless a request tool exists. Record it as UNVERIFIED.
7. **Restore.** Re-run `tools/configure-node.sh --layout crew-only --crew-file <original crew file> --ble-pin-file <pin>` on both nodes, then `--check-only`. Delete `keyA`, `keyB`.

Pass: steps 3 and 4 decrypt everything FSTB sent while A's capture ran. Record results in `docs/hardware.md` as a new step, and the queue numbers in N75.

### Results (bench session, commit `c48acd5`; full write-up `docs/hardware.md` step 9, handoff `docs/handoff-2026-10-21-design-d-bench.md`)
- **Step 3: PASS.** `summary: decoded by the node 23, decrypted NODEINFO_APP 1, decrypted POSITION_APP 8, decrypted TELEMETRY_APP 1, undecoded, no key 34`. All 10 FSTB packets decrypted on the "phone" side, positions at 32 bits, with FSTB's own client off. This confirms on air the forwarding, intact ciphertext and cipher of section 1, and that `decrypt_foreign.py` matches the firmware.
- **Step 4: PASS.** `summary: decoded by the node 7, decrypted POSITION_APP 3, decrypted PRIVATE_APP 11`: 5 of 5 texts opened, 0 envelope failures.
- **Step 5 (N75): confirmed.** 3 of 40 texts arrived (17, 18, 38). The queue filled with strangers' packets and positions. Run 1 (2 of 40) was invalid: after the port closes, the firmware treats a serial client as connected for 15 min and keeps draining the queue into it. Not verified: how many of the 40 FSTB actually sent (4 never left meshctl), why those three survived, and whether a Bluetooth disconnect behaves the same.
- **Step 6:** UNVERIFIED (no request tool). **Step 7:** both nodes are on `test-crew.invite` (`fm24e06ac2`), not on the app crew `fmf8d437aa`.
- **What it means for D.** The mechanism works with stock firmware. The receiving phone must stay connected, which is the normal case with the app in the background. While it is not, almost everything that arrives is lost. Positions recover with the next beacon (every 120 s). Texts and events mostly do NOT recover over LoRa: spec 11 retries a text 5 times over about 10 min and an event 3 times over 140 s, and the first receipt from any friend ends the retries (correction from the Fable decision review, 2026-10-21; the 12 h and 2 h expiries only bound sends that never left). Firebase relay is the repair path, and it needs service.

## 3b. Fable decision review (2026-10-21; report in this chat, summary here)
All three decisions: agree with changes.
- D: a friend can fake messages as me to all my other friends, and one leaked phone exposes the location key of everyone it holds keys for. Pick the friend's key by the 1-byte channel hash and trial-decrypt, with `from` only as a cache, because node numbers change. Delivery over LoRa is best effort; Firebase repairs gaps. Two people on one node are not supported. Pings could come back via a phone-pre-encrypted send (UNVERIFIED).
- Crews: a personal key is a mutual "who may see my node" grant, revoked only by rotating it, which every friend must pick up. Joining a crew should not hand out personal keys automatically. One send reaches one audience: all friends, or one crew.
- Upstream: ask for the encrypted `FromRadio.packet` (channel = hash) to be documented as a client contract, or gated behind a PhoneAPI setting. Pin v2.7.26, and keep design B as the fallback.
- Before spec work: N75 over BLE; receipt load with 3 nodes; the pre-encrypted send; phone battery.

## 3c. Direction (Natan, 2026-10-21)
- Build design D on stock firmware ("option 1") on the branch `claude/individual-node-messaging-nvksk6`. Do not merge into main before the festival (end of the week of 2026-10-26); decide after it, with field data.
- Option 2 (a small firmware patch) is dropped: "if we were to do option 2, we might as well do option 3". Option 3 (our own firmware, friend keys on the node) is the alternative if the field data is bad.
- Next: phase D1 spec draft (`docs/briefs/design-d-spec.md`), and festival measurements (`docs/festival-measurement-checklist.md`).

## 4. Decisions (status 2026-10-22; Natan: "go with the fable decisions")
1. ~~Design D or B~~: D on stock firmware (section 3c).
2. ~~Crews~~: crews keep their own key for crew-only chat; joining a crew does not hand out personal keys (spec Draft 10).
3. Upstream ask: Natan 2026-10-22 ("go with recommendation"): post the revised draft soon, before 2.8 goes stable, after an issue search (`docs/upstream-forwarding-ask.md` "Update 2026-10-22"). Natan posts from his account.
4. ~~D3 timing~~: after the festival.
5. ~~Remaining bench items~~: receipt load and the pre-encrypted send air test after the festival; the source read is done (section 1).
6. ~~Festival setup~~: crew on the release (Task 3 build by the cutoff, else festy main), design D on R plus A or B (Natan 2026-10-22), thresholds T1-T3 in `docs/festival-measurement-checklist.md` (draft, Natan to approve).
