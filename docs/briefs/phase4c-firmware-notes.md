# Phase 4c firmware notes (Meshtastic QueueStatus, ack, queue, timing)

Read at tag `v2.7.26.54e0d8d` of meshtastic/firmware (tag resolved, no fallback needed). Base URL for every
reference: `https://raw.githubusercontent.com/meshtastic/firmware/v2.7.26.54e0d8d/src/` + path. Enum values from
`meshtastic/protobufs` tag `v2.7.26`, `meshtastic/mesh.proto`. Line numbers are those of the files at the tag.
Numbers marked INFERRED are my arithmetic or reasoning, not read verbatim. Read-only research; nothing was run on hardware.

## Q1 When is QueueStatus generated?
Four occasions, and one of them is unprompted: (a) after every phone-written MeshPacket (b) in `MeshService::loop()`
whenever the last QueueStatus sent had `free == 0` and the live free count now differs (c) as the reply to a phone
heartbeat (d) on several phone-write rejections. So reading (i) "firmware pushes QueueStatus when the queue frees"
holds, but only while the node's own `lastQueueStatus.free` is 0.
- `mesh/MeshService.cpp:119-125` (`loop`): if `lastQueueStatus.free == 0`, fetch `router->getQueueStatus()`; if
  `qs.free` differs, call `sendQueueStatusToPhone(qs, 0, 0)`, i.e. res 0, mesh_packet_id 0. This is the unprompted
  push. It runs from the main Arduino `loop()` (`main.cpp:1183`), so within a main-loop tick of the queue freeing.
- `MeshService.cpp:74`: constructor seeds `lastQueueStatus` with free = 0, so the first loop after boot also pushes one
  (free = 16 on a idle node). Not connected to any phone write.
- `MeshService.cpp:250-262` (`sendToMesh`): after `router->sendLocal(p)` always sends QueueStatus with
  `res` = sendLocal result and `mesh_packet_id` = the packet id. This is the per-write answer. `free` is read after the
  enqueue, so it already counts the packet just queued.
- `mesh/PhoneAPI.cpp:216-235` and `265-275`: heartbeat (nonce != 1) sets a flag; `getFromRadio` answers with a
  queueStatus built from live `router->getQueueStatus()` (not from the stored queue).
- `PhoneAPI.cpp:832-856`: rate-limit rejections (traceroute, position/waypoint/alert/telemetry within 10 s, text within
  2 s) send QueueStatus with res 0 and the rejected id; the text one also sends a Routing RATE_LIMIT_EXCEEDED (38).
- Gotcha: `PhoneAPI.cpp:823` drops a phone packet whose id was seen recently with NO QueueStatus at all.
- Gotcha: the stored queue is tiny. `MAX_RX_QUEUESTATUS_TOPHONE` = 2 (`mesh/mesh-pb-constants.h:~26`);
  `MeshService.cpp:225-246` discards the oldest when full. QueueStatus is only handed to the phone in
  `STATE_SEND_PACKETS` (`PhoneAPI.cpp:574-581`, `744-746`), so during the config handshake pushes pile up and only the
  newest 2 survive. A stale value is delivered after a delay, which can explain a late free=15 (INFERRED).
- Gotcha: `lastQueueStatus` is updated whenever a QueueStatus is enqueued, even with no phone connected, so a free=0 ->
  >0 transition while disconnected is consumed (pushed into the 2-slot queue and dropped on `close`). After reconnect
  the node believes the phone knows the latest value; the phone does not. Probe with a heartbeat after connect.

## Q2 What does res = 32 mean?
`res` is the `ErrorCode` returned by `Router::sendLocal`; 32 is `ERRNO_UNKNOWN`, the code for "TX queue full and no
lower-priority packet could be evicted, packet dropped". It numerically collides with Routing `BAD_REQUEST` (32).
- `mesh/MeshTypes.h:15-19`: OK 0, UNKNOWN 32, NO_INTERFACES 33, DISABLED 34, SHOULD_RELEASE 35.
- `mesh/RadioLibInterface.cpp:189-198`: `txQueue.enqueue(...) ? ERRNO_OK : ERRNO_UNKNOWN`, then the packet is released.
- Non-zero res producers: 32 queue full (above); 32 also from `Router.cpp:300` (empty/undecodable payload),
  `Router.cpp:350` and `360` (BAD_REQUEST; malformed position); 33 `ERRNO_NO_INTERFACES` (`Router.cpp:254`); 34 radio
  disabled / region unset (`RadioLibInterface.cpp:159-173`; also numerically = PKI_FAILED, `Router.cpp:670,679,695`);
  35 `ERRNO_SHOULD_RELEASE` (no-LoRa dest, `RadioLibInterface.cpp:180`; MeshService treats as success); 9
  `DUTY_CYCLE_LIMIT` (`Router.cpp:~315-325`, also a ClientNotification and Routing NAK to the phone); 7 TOO_LARGE, 6
  NO_CHANNEL, 39 PKI_SEND_FAIL_PUBLIC_KEY from `perhapsEncode` (`Router.cpp:373-379`, with a Routing NAK).
- Not an error: the queue-full path also fires if the packet is replaced: `dropped=true` but res is OK (Q4).

## Q3 Phone broadcast with want_ack
The firmware retransmits 3 times, stops early on an overheard rebroadcast (implicit ack), and tells the phone via a
Routing packet; the over-the-air copies have `want_ack` cleared.
- `mesh/ReliableRouter.cpp:19-36`: `want_ack` at this point creates a pending record with `NUM_RELIABLE_RETX = 3`
  (`mesh/NextHopRouter.h:93`), then sends via `FloodingRouter::send` for broadcasts.
- `mesh/Router.cpp:333-335`: right before the radio, `want_ack` is forced false for any broadcast. Neighbours never
  send an ACK for it; only the implicit ack exists.
- `NextHopRouter.cpp` `doRetransmissions` (`~250-300`): each due retry re-sends the copy (broadcast: via
  `FloodingRouter::send`), decrements; at 0 retries left it calls `sendAckNak(MAX_RETRANSMIT=5)` to the phone. So up to
  3 retransmissions plus a failure NAK after the 4th interval.
- Spacing: `RadioInterface.cpp:560-573` `getRetransmissionMsec` = 2 x airtime + (2^CW + 2 x CWmax + 2^((CWmax+CWmin)/2))
  x slot + 4500 ms, CW 3..8 by channel utilisation (CWmin 3, CWmax 8, `RadioInterface.h:102-103`). Slot time
  `RadioInterface.cpp:892-904`. INFERRED LongFast (SF11/BW250: symbol 8.2 ms, slot about 28 ms): about 6-8 s at low
  utilisation, up to about 14 s at 100 %. Receiving any packet adds that packet's airtime to every pending timer
  (`ReliableRouter.cpp:~64-72`), so on a busy channel it stretches. Total time to the failure NAK: roughly 25-55 s (INFERRED).
- Implicit ack: `ReliableRouter.cpp:39-62` (`shouldFilterReceived`): if a received packet has `from == us` and a pending
  record exists, it calls `sendAckNak(NONE, ...)` (a Routing ACK, request_id = our id, delivered to the phone via
  `sendLocal` -> local -> toPhone) and `stopRetransmission`. ANY node rebroadcasting it counts, not only the intended
  receiver. Also an ack-type packet with request_id stops it (`ReliableRouter.cpp:~142-155`).
- On the first retransmission the original may already have been dequeued; `stopRetransmission` only cancels from the
  TX queue if retries remain (`NextHopRouter.cpp:~222-228`).
- So the phone sees: (1) QueueStatus per write, (2) a Routing ACK (error NONE) from a neighbour's rebroadcast, typically
  seconds after send; or (3) a Routing NAK MAX_RETRANSMIT after about 25-55 s if nothing is heard.

## Q4 Queue full, priorities, size
Full queue: a new packet evicts only the LAST (lowest-ordered) packet and only if that packet's priority is STRICTLY lower.
Equal priority never evicts. Size is 16 on nRF52 and ESP32.
- `mesh/MeshPacketQueue.cpp:~76-95` (`enqueue`), `~157-206` (`replaceLowerPriorityPacket`): checks the back packet
  (`priority < p->priority`); if back is a late (`tx_after`) packet it looks further forward for a non-late lower-priority
  packet, or replaces a late packet whose `tx_after` already passed. Otherwise returns false (-> ERRNO_UNKNOWN 32).
- Ordering (`:~12-27`): non-late before late; higher priority first; equal priority prefers packets NOT from us
  (relayed first, ours behind).
- Priority values (mesh.proto:1539-1588): UNSET 0, MIN 1, BACKGROUND 10, DEFAULT 64, RELIABLE 70, RESPONSE 80, HIGH 100,
  ALERT 110, ACK 120, MAX 127.
- `MeshPacketQueue.cpp:~34-60` `fixPriority` runs in `Router::send` (`Router.cpp:353`) and ONLY touches UNSET: unset +
  want_ack -> RELIABLE (70); unset text or admin -> HIGH (100); routing app -> ACK (120); unset response -> RESPONSE.
  A phone packet with explicit DEFAULT (64) keeps 64 (a relayed stranger packet is usually DEFAULT 64 too, with ack-type
  relayed copies higher), so equal priority never evicts: MeshKit's DEFAULT writes are the first to fail when full.
  A text left UNSET would become HIGH (100) and could evict stranger traffic (INFERRED: the app's polite choice is DEFAULT).
- `RadioInterface.h:18` `MAX_TX_QUEUE 16`; `RadioLibInterface.h:63` `txQueue(MAX_TX_QUEUE)`. No per-arch override found at this
  tag (so `maxlen` = 16, matching the bench free=15 after one queued packet).
- Free count: `RadioLibInterface.cpp:211-219` free = maxLen - size.

## Q5 Heartbeat and local admin as probes
A heartbeat with nonce 0 produces exactly one QueueStatus built from the live queue, uses no airtime and no TX queue
slot. A local admin get also yields a QueueStatus but does a lot more work. Heartbeat is the cheapest probe.
- `PhoneAPI.cpp:216-235`: nonce == 1 triggers a NodeInfo broadcast (airtime!), any other nonce only sets the flag.
  `PhoneAPI.cpp:265-275`: the next `getFromRadio` returns QueueStatus (res 0, mesh_packet_id 0, live free/maxlen)
  even before other state, and does not touch `lastQueueStatus` or the 2-slot queue. Needs the phone to read FromRadio
  (BLE: after the fromNum notify or by reading the FROMRADIO characteristic; INFERRED, as BLE glue is in the
  `bluetooth/` files that I did not read).
- Heartbeat is honoured in any state and is not rate-limited; I read no limit on it. The handshake state check
  (`PhoneAPI.cpp:~203`) applies to the MQTT proxy case, not heartbeat.
- Local admin get (to = own node): `MeshService::handleToRadio` -> `sendToMesh` -> `sendLocal`; `Router.cpp:246-250`
  `isToUs` hands it to `enqueueReceivedMessage` and returns OK. It never enters the TX queue or uses airtime. A
  QueueStatus (res 0, id) follows because `sendToMesh` always sends one (`MeshService.cpp:257-258`). But it also costs the
  admin module run, an admin response to the phone, and counts in `wasSeenRecently`/dupe filtering (ids must be fresh).
- Cheapest zero-airtime probe: ToRadio heartbeat, nonce 0 (nonce 1 transmits). Fallback if the heartbeat reply is absent:
  local admin get_device_metadata_request / get_owner_request to own node (`AdminModule.cpp:145`, `292`), fresh id.

## Q6 To-phone queue
`toPhoneQueue` holds 32 packets (8 on ESP32 non-C3/S3). With no phone connected it keeps filling anyway; when full,
text and range-test packets evict the oldest, all other portnums are dropped. Nothing flushes it on disconnect, but
the per-connection state is thrown away.
- `mesh-pb-constants.h:17-22`: `MAX_RX_TOPHONE` 8 on ESP32 (not C3/S3), else 32. nRF52 = 32.
- `MeshService.cpp:304-339` `sendToPhone`: no connection check (`api_state` is not read here). Full: for TEXT_MESSAGE_APP
  and RANGE_TEST_APP discard the oldest and enqueue; for others, release the new packet and `fromNum++` (silent drop).
  (ESP32 with Store-and-Forward server also bypasses the queue for texts, `:308-317`.)
- Disconnect: `PhoneAPI.cpp:112-155` `close`: resets `state` to SEND_NOTHING, releases the in-flight
  `packetForPhone`, queueStatus packet, notification and mqtt-proxy packet (so ONE already-popped packet is lost), clears
  nodeinfo caches, `config_nonce`, `config_state`, `heartbeatReceived`. It does not drain `toPhoneQueue` or the 2-slot
  QueueStatus queue; they stay and persist across the reconnect.
- Reconnect: `handleStartConfig` (`PhoneAPI.cpp:61-110`) restarts the state machine at SEND_MY_INFO. Queued packets are
  served only in `STATE_SEND_PACKETS` (`PhoneAPI.cpp:574-581`, `744-773`), i.e. AFTER `config_complete_id`. Order inside
  that state: queueStatus, mqtt proxy, xmodem, client notification, then `packetForPhone` from the toPhone queue (FIFO).
- Durability: nothing here persists across a node reboot (RAM only; the FIXME at `mesh-pb-constants.h:~15` mentions DeviceState
  but the live queue is a StaticPointerQueue, `MeshService.h:48`).

## Q7 Rebroadcast timing
A relayed packet leaves the node after a delay in the range 16 x slot + random(0..2^CW) x slot, about 0.45 s to about 7.6 s
for a normal client on LongFast, then plus its own airtime; routers jump the queue (0 to about 0.45 s).
- `RadioInterface.cpp:619-637` `getTxDelayMsecWeighted`: CW from SNR (`:589-596`, -20..10 dB -> 3..8; HIGH snr = LARGE CW).
  Non-router: `2 x CWmax x slot` (16 slots) + `random(0, 2^CW) x slot`; ROUTER role: `random(0, 2 x CW) x slot`.
  Locally-originated: `getTxDelayMsec` (`:576-585`) random(0, 2^CW) x slot, CW by channel utilisation (3..8).
- `RadioLibInterface.cpp:414-470` `setTransmitDelay` / `startTransmitTimerRebroadcast`; `:355-405` `onNotify` also does
  CAD (`isChannelActive`) and re-randomises if the channel is busy; transmission only after the delay. The "late"
  rebroadcast window caps at `2 x getTxDelayMsecWeightedWorst` (`:428`, `:469`).
- INFERRED LongFast numbers: slot about 28 ms (`RadioInterface.cpp:892-904`, SF11 BW250). Low-SNR neighbour: 448 ms +
  0..224 ms; high-SNR neighbour: 448 ms + 0..7.2 s. Typical 1st-hop copy 0.5-2 s after the original ends, with a tail to
  about 8 s; each further hop adds its airtime (about 0.3-0.5 s for a short text/receipt) plus a fresh draw of the same
  range, so the 3rd hop copy lands about 1.5-6 s later typical, tail about 25 s. Duplicate overheard in the queue cancels a
  queued relay (`perhapsCancelDupe`), so many strangers do not each transmit.

## Implications for MeshKit
- B1 probe choice: use ToRadio `heartbeat` with nonce 0 (never nonce 1: it broadcasts NodeInfo). It is answered
  from live state with one QueueStatus (res 0, id 0), zero airtime, no queue slot. Keep the local admin get as a fallback only.
- Reading (i) holds partially: firmware pushes a QueueStatus (res 0, id 0) when `free` changes after a write answered
  free = 0 (`MeshService.cpp:121-124`). Caveats: the push is lost if no phone is reading (2-slot queue, stale on
  reconnect, consumed while disconnected), and it fires only when the node's own `lastQueueStatus` was 0. So also probe
  with a heartbeat on a timer while free = 0, on connect, and after wake; treat a QueueStatus with id 0 and res 0 as a
  pure "free changed" signal.
- A free=0 write answer with res = 32 means the packet was dropped (not queued). The caller must retry; the message
  is not in the node. A QueueStatus with res 0 but unchanged free may be a rate-limit rejection (texts closer than 2 s, positions/telemetry closer than 10 s):
  space our own texts by 2 s or more and treat a missing Routing ACK as the signal.
- Priority: set explicit priority deliberately. DEFAULT (64) never evicts anything and loses to stranger traffic of
  equal priority on a full queue; leaving it UNSET with want_ack/text gives 70/100 and may evict others. Decide by policy
  (receipts BACKGROUND/DEFAULT, texts RELIABLE) and record it in the spec.
- Text broadcast with `want_ack`: expect an implicit-ack Routing ACK as soon as any stranger rebroadcasts (seconds),
  up to 3 firmware retransmissions about 6-14 s apart, a MAX_RETRANSMIT NAK after about 25-55 s. The app should not
  add its own retries inside this window, or it doubles airtime on a 50-node channel.
- Receipt jitter: stranger relays alone spread over 0.5 to 8 s per hop; receipts (want_ack = false, broadcast) should
  add a random delay of 1-8 s, scaled up with observed channel load, to avoid colliding with the relay wave. INFERRED, to be tuned.
- B10 to-phone queue loss: the node keeps 32 packets (8 on some ESP32) and delivers them after the handshake in FIFO;
  texts replace the oldest, other packets (including our app portnum receipts/events) are silently dropped when it is full,
  and one in-flight packet is lost on `close`. So MeshKit must not assume a gap-free stream on reconnect: acknowledge
  and re-sync at the app layer (receipts or roster summaries), and size any "while disconnected" assumptions at 32 or less
  texts. Nothing survives a node reboot.
