# MeshKit for festy: API digest (0.2.0, spec Draft 9; Draft 10 section below)

The kickoff reference for festy chats. Exact signatures; the reference wiring is the demo app (`App/Model/MeshRuntime.swift` `startContext`/`attachCrew`, `App/Model/MeshRuntime+Events.swift`). Everything here is software-verified only; see UNVERIFIED at the end.

## Construct (one context per paired node)

```swift
let clock = SystemClock()   // one clock for everything below
let session = Session(transport: transport, clock: clock, config: SessionConfig(autoReconnect: true))
let executor = NodeConfigExecutor(session: session, clock: clock, markStore: FileNodeMarkStore(url: marksURL))
// Only with a crew (CrewInvite(parsing:) -> invite.crewKey):
let engine = DeliveryEngine(
    cipher: CrewCipher(crewKey: crewKey), sender: session,
    store: FileDeliveryStore(url: deliveryURL), clock: clock)   // config: DeliveryConfig() defaults
```

Transport: `BLETransport(central: CoreBluetoothCentral(restoreIdentifier: "<festy id>"), peripheralID:, config:)`; first pairing with `BLETransportConfig()` (20 s connect timeout), reconnects with `BLETransportConfig(connectTimeoutMs: nil)`; after a relaunch `await BLETransport.restored(central:matching:)` (it waits for the central state itself). No hardware: `SimulatedNode(scenario:clock:).makeTransport()` (DEBUG). A simulated node without a crew cannot seal anything: `receiveText`, `receiveEvent` and `receiveRosterAnnounce` return nil there, so log the nil in your own simulated world instead of waiting for a packet that was never sent.

## Subscribe, then start (order matters: the first state and the handshake must not be missed)

1. `await session.sessionEvents()`, `await session.events()`, `await executor.statusChanges()`: subscribe first.
2. With a crew: `await engine.setRetryLimits(_:)`, `await engine.setSendsReads(_:)`, `await session.requireCrew(crewKey)` (the send gate; `engine.start()` also calls it, but a host that sends no crew messages, for example one that only configures or pairs a node, can call `requireCrew` alone to get the spec 13.5 gating without creating an engine), `await session.receivedPackets()` piped into `await engine.handleInbound(packet)`, `await engine.updates()`, `await executor.startConnectGuard(crewKey:)`.
3. `await session.start()`, then `await engine.start()`, then seed UI from `await engine.outbound()` (texts) and `await engine.outboundEvents()` (events).
4. Leaving the crew or the node: `await engine.stop()` (persists; a stopped engine throws `DeliveryError.stopped`), `await executor.stopConnectGuard()`, `await session.stop()`.

Every stream is independent per call; `sessionEvents()` and `events()` start with the current state.

## `DeliveryUpdate` (from `engine.updates()`)

| Case | Meaning |
|---|---|
| `.outbound(OutboundMessage)` | a text record changed |
| `.outboundEvent(OutboundMessage)` | an event record changed (`record.event != nil`) |
| `.incomingText(IncomingText)` | new text, once per msgId; receipt already queued |
| `.incomingEvent(IncomingEvent)` | new event `{fromNode, msgId, event: EventMessage, sentAtMs, receivedAtMs, hopsAway}`, once per msgId; receipt already queued. `IncomingEvent` is `Sendable, Equatable`, not `Codable`: festy keeps its own model if it persists received events |
| `.roster(fromNode:, RosterAnnounce)` | new authentic announce; `node_num == fromNode` is enforced by Open |
| `.memberHeard(node:, atMs:)` | an authentic, replay-`accept`ed envelope of any type from another node; emitted before that envelope's own update. Only envelopes count: a plain `POSITION_APP` packet is not an envelope and never fires it, so a friend who only shares a position is never "heard" this way (use `session.positions()` or `lastHeardMs` from `nodes()`) |
| `.dropped(fromNode:, reason:)` | diagnostics only |
| `.receiptsSent` / `.receiptsReceived` | counts only (0.2.0); ids and packet id from 0.3.0, below |

0.4.0 replaces the four record cases (`.outbound`, `.outboundEvent`, `.incomingText`, `.incomingEvent`) by one `.record(DeliveryRecord)`; see "0.4.0 breaking changes".

`DeliveryState`: `queued → handedToNode → heardOnMesh → delivered`, or `failed(DeliveryFailure)`; a later receipt turns any `failed` into `delivered`. Failures: `noReceipt, expired, rejectedByNode, nodeChanged, storageFailed, tooLarge, notCrewChannel, superseded` (events only).

## Texts

- `send(text: String, replyTo: Receipt? = nil) async throws -> OutboundMessage`; throws `DeliveryError.invalidText(EnvelopeError)`, `.queueFull` (200 unfinished texts), `.nonceCollision`, `.storageFailed`, `.stopped`.
- `markRead(fromNode:msgId:receivedAtMs:now:) async -> Bool` / `markReadOutcome(...)`: texts only, never an event's pair (the engine answers `.notSent` for the last 64 accepted events, in memory only; do not rely on it after a relaunch).
- 5 attempts (0, 20, 60, 140, 300 s; `noReceipt` at 600 s), 12 h expiry.

## Events (spec 5 type 4, spec 11 Events)

```swift
func send(event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil,
          sentAtMs: Int64? = nil) async throws -> OutboundMessage
func outboundEvents() -> [OutboundMessage]

// The body (`record.event`, `IncomingEvent.event`); `Sendable, Codable, Equatable`:
struct EventMessage { init(sentAtMs: Int64 = 0, kind: EventKind = .going, ref: String? = nil,
                           code: UInt32? = nil, etaMin: UInt32? = nil) }
enum EventKind: UInt32, Sendable, Codable, CaseIterable {   // wire values 1...8, in this order
    case going = 1, maybe, here, checkedIn, cleared, message, sharingPaused, sharingResumed }
```

- `EventKind` presence rules (else `DeliveryError.invalidEvent(.invalidBody)`): GOING ref required, eta optional; MAYBE/HERE/CHECKED_IN/CLEARED ref only; MESSAGE code required (1...65535), ref optional; SHARING_* nothing. `ref` 1 to 96 UTF-8 bytes, no C0/DEL; `etaMin` 1...1440.
- `sentAtMs` is the phone's wall clock at queue time: the same value festy writes as `at`, never a server timestamp (a value more than 10 min ahead of a receiver's clock is `future` there and dropped, spec 9). Default is the engine clock. Never an earlier action time (spec 5). Expiry runs from it.
- Superseding: a status event (every kind but MESSAGE) fails every unfinished earlier status event with the same `ref` bytes as `.superseded` (a `.outboundEvent` is emitted for each; a send still waiting for a node slot is cancelled). SHARING_PAUSED/RESUMED supersede each other. MESSAGE never supersedes and is never superseded. `ref` is compared as bytes: NFC and NFD spellings are different refs.
- Limits: 3 attempts (0, 20, 60 s; `noReceipt` at 140 s), 2 h expiry, 50 unfinished events (`queueFull`), counted apart from texts; superseding runs before the count.
- Incoming: receipted like texts (one re-receipt per 20 s for duplicates, spec 11). App ordering (spec 5): per `(fromNode, ref)` newest `sentAtMs` wins; on a tie `CHECKED_IN > HERE > GOING > MAYBE > CLEARED`; CLEARED means no status.
- A Draft 8 receiver drops events (`unknownType`), so the sender sees `failed(noReceipt)` while texts work.

## Roster announce

```swift
func announce(uid: String, displayName: String) async -> AnnounceResult
enum AnnounceResult { case sent(packetId: UInt32), notReady, gated(PacketSendError), invalid(EnvelopeError) }
```

Sealed now with the session's own node number as `fromNode` and `node_num`, `want_ack` false; not tracked, retried, persisted or receipted. `uid` 1 to 64 bytes (compared byte for byte), `displayName` 1 to 32 bytes. `.gated` covers the send gate, node restarting and any write failure: the announce is dropped.

When to call it: `RosterAnnouncePolicy` (pure struct in `AppSupport/`; the caller owns timers and passes `nowMs` on every call).

```swift
var policy = RosterAnnouncePolicy(knownNodes: [], random: { Int64.random(in: $0) })
// constants: periodMs = 30 min, jitterFraction = 0.2 (periodRangeMs 24...36 min),
//            strangerDelayRangeMs = 2_000...10_000, strangerCooldownMs = 5 min
policy.onReady(nowMs:) -> Bool              // handshake done AND session.crewMatchHolds() == true: announce now (always true, re-arms the timer)
policy.onReadyIfNeeded(nowMs:) -> Bool      // same, but true once per connection: repeats while connected return false and leave the timer alone; true again after onDisconnect()
policy.onTick(nowMs:) -> Bool               // poll (e.g. every minute); true: announce now
policy.onStranger(node:nowMs:) -> Int64?    // on .memberHeard(node:), BEFORE applying that envelope's .roster
policy.strangerAnnounceWritten(nowMs:)      // the scheduled announce returned .sent: 5 min limit starts
policy.strangerAnnounceDropped()            // it was not .sent: nothing pending, limit untouched
policy.recordKnown(node:)                   // a node entered the local roster (mesh .roster or festy's cloud roster)
policy.onDisconnect()                       // link down: clears periodic timer and pending stranger, keeps knownNodes
```

What drives it, from `session.sessionEvents()`: `onReady(nowMs:)` on `.handshakeComplete` (or `.state(.ready)`) when `await session.crewMatchHolds() == true`; `onDisconnect()` on any `.state` other than `.ready`. `onStranger` returns nil while the policy is not between an `onReady` and an `onDisconnect`. A scheduled stranger announce whose `announce` returns anything but `.sent` must call `strangerAnnounceDropped()` (`.sent` calls `strangerAnnounceWritten(nowMs:)`).

The stranger rule must see the roster as it was before the envelope was applied: the engine emits `.memberHeard` before `.roster`, so call `onStranger` on `.memberHeard` and `recordKnown` on `.roster`. Receiver table (spec 11): one entry per node, newest `sentAtMs` wins, an equal `sentAtMs` keeps the first accepted.

## Send gate and crew match

- `session.crewMatchHolds() -> Bool?`: nil without a crew; false unless `.ready` and channel 0 is this crew's PRIMARY channel.
- While it is false, PRIVATE_APP and direct packets are refused with `PacketSendError.notConfiguredForCrew` (never left the phone; texts and events wait and retry every 5 s, no attempt counted). `.nodeRestarting` the same during a node config commit. `executor.startConnectGuard` reports `.notConfiguredForCrew` and removes a leftover SOS channel on this crew's node.
- Configure a node: `executor.check(crewKey:options:)`, then `apply(crewKey:options: NodeConfigOptions(blePin:ownerLongName:ownerShortName:))`; errors through `FailureExplainer`: `FailureExplainer.explain(error, appExplanation: { err in ... }, crewSetupAdvice: "...")` tries your closure first (return nil to fall back to MeshKit's wording), so an app can word its own errors and its own "join the crew" advice without a fork; the defaults are MeshKit's wording.

## Location

```swift
let node = NodeLocationSource(positions: { await session.positions() }, myNodeNum: { await session.myNode()?.nodeNum })
let selector = LocationSourceSelector(
    node: node, phone: PhoneLocationSource(provider: provider),
    nodeAvailability: await LocationSourceSelector.availability(from: session), clock: clock)
await selector.start(); for await fix in await selector.myLocation() { ... }   // LocationFix {lat, lng, accuracyM?, fixTimeMs, source, nodeNum?}
```

Since 0.5.0 the phone's GPS is the source at launch and the radio's only when the shared `LocationPolicy` allows it (see 0.5.0 changes; the 15 s handover is gone); never both. Single use: make a new selector instead of restarting. Friends: seed from `session.nodes()` (each `MeshNode.position` is the node's last known fix), then follow `session.positions()` (`NodePosition {nodeNum, lat, lng, fixTimeMs, receivedAtMs, ...}`). `positions()` is a live stream by default: it does not replay the NodeDB dump, which is in `nodes()` (0.4.0: `positions(replayCurrent: true)` replays each node's current position first, see "0.4.0 breaking changes"; a replayed packet position loses its receive-time trust, `trustedFixTimeMs` is nil, so use `nodes()` for its age). For a position that came in the handshake dump, `receivedAtMs` is the time the app received the dump (the handshake), not when the friend was last heard or fixed: judge staleness by `gpsTimestampMs` when present, else by `fixTimeMs` (which may be only the node's send time, so word it "sent N ago"); when both are 0 or nil the age is unknown. Never use `receivedAtMs` for staleness.

## Storage

- One delivery file per crew key, e.g. `delivery-<keyId as %08x>.json`, plus `node-marks.json`, in a 0700 folder with `completeUntilFirstUserAuthentication`, excluded from backup (demo: `App/Platform/AppStorage.swift`). Files are written 0600, atomically; `AtomicJSONFile(url:)` (`read`, `write`, `quarantine`) is the same helper `FileAppStateStore` and `FileNodeMarkStore` use, for an app file such as a roster (version policy stays yours; a file you cannot parse is moved aside as `<name>.corrupt-<ms>`, 0600, newest three kept).
- `DeliverySnapshot.currentVersion` is 4 (0.4.0: tagged `payload`; text records stay readable). An older build moves a newer file aside as `<name>.corrupt-<ms>` and starts empty; versions 1 to 3 still load (festy's 0.3.0 files are version 3 and load unchanged; fixtures in `Tests/Fixtures/delivery/`). A file that cannot be read (locked device) is retried, never overwritten.
- Secrets: `AppSecrets(store: SecretStore)` (`saveInvite`, `loadInvite`); the Keychain `SecretStore` is `SystemKeychainSecretStore(service:)` in MeshKit (same queries as the demo's old copy, so stored invites stay readable; readability on a device UNVERIFIED). Never log an invite, key or PIN.

## BLE background

`UIBackgroundModes: bluetooth-central` and `NSBluetoothAlwaysUsageDescription`; a `restoreIdentifier` on `CoreBluetoothCentral` for state restoration; the session keeps running in the background with no foreground timers. MeshKit never opens Bluetooth on its own.

## 0.3.0 changes (Phase 4c; not in 0.2.0)

- **`DeliveryUpdate` shape change** (decision P4-14): `.receiptsSent(fromNode:packetId:receipts:reads:isRepeat:)` and `.receiptsReceived(fromNode:packetId:receipts:reads:)` carry the pairs (`[Receipt]`) and the envelope's `MeshPacket.id` instead of counts; new `.receiptsRequeued(packetId:receipts:reads:)` when the node refused a receipt envelope and its entries were put back (spec 11, Receipts). Festy's `switch` over `DeliveryUpdate` needs the new case; count with `.count` where it showed counts. Phone-log `receipts_envelope` lines gain `packet=`, `ids=`, `read_ids=`, `repeat=`.
- **Slot reserve** (P4-11): every packet MeshKit's engine builds except receipt envelopes carries `OutgoingPacket.slotReserve` = `DeliveryConfig.trackedSlotReserve` (4), so texts, events, announces and requests wait while the node reports 4 or fewer free TX slots (capped at a quarter of the node's queue length) and receipts can always use the last slots. Packets festy builds itself and sends through `Session` default to reserve 0; give festy's own automatic sends (position requests, anything periodic) `OutgoingPacket.defaultTrackedSlotReserve` so they never crowd out receipts. `Session` also sends a zero-airtime heartbeat probe when the node has reported 0 free for 15 s (P4-12, `SessionConfig.queueProbeAfterMs`).
- **Receipt rules** (spec 11, S1/S2): re-receipt limit 20 s (was 60 s); a refused receipt envelope's entries are resealed after `10 s x J`. No API change.
- **Airtime policy** (`AirtimePolicy`, P4-10): the raised level keeps 4 attempts and retry factor 2 (was 2 and 3). Festy picks this up if it uses `AirtimeGovernor`.
- **`ConversationItem` source change** (B11, P4-15): `init` no longer takes `bubbleTimeMs:`; `bubbleTimeMs` is always the sender's time, and the new `arrivedLabelMs` is set when the phone got an inbound item more than 60 s later. A festy call that passed `bubbleTimeMs:` stops compiling (none found in festy at 4c chat 2); drop the argument.
- **Receipt `want_ack` default on** (S3, decision P4-18): `DeliveryConfig.receiptWantAck` now defaults to `true`, so receipt envelopes go out with `want_ack` (spec 11, Receipts) and get the node's own retransmission. No API change. **Caveat:** under bursts on the 2026-10-16 bench (R3a), 8 of 20 `want_ack` receipt envelopes ended `packet.failed.5` (`MAX_RETRANSMIT`), 6 of them already applied by the receiver (about 18 wasted transmissions). The bench had two nodes and one phone: **festival load is UNTESTED**. If a busy festival channel shows receipt airtime trouble, `receiptWantAck = false` is the fallback (the behaviour before 0.3.0); a busy-channel test is its own initiative.
- **Receipt bench knobs** (`DeliveryConfig.receiptJitterMs`, `receiptRepeatAfterMs`, `receiptPriority`): development only, defaults = spec behaviour. Festy should not set them.
- **Hand-over items 2 and 4 (bench record, updated):** a "not delivered" or "Failed: no receipt" can still be a held or lost receipt, not a lost text; with 0.3.0 the sender gets more receipt chances (20 s re-receipt limit, refused receipts resent, raised level keeps 4 attempts) but late receipts still happen, so festy's delivery display must keep accepting a receipt minutes late (a `failed` record turns `delivered`), and show "Failed: no receipt" as "may not have arrived". Inbound bubbles show the sender's time plus "arrived HH:MM" when more than 60 s late (demo app, B11; hand-over item 6).

## 0.4.0 breaking changes (fable-40 Phase 2: groups 2A, 2B and 2D; finished list)

Tag `0.4.0` carries everything below. Festy follow-up is listed on each item.

Group 2A, delivery and position API. **Breaking source changes** (festy follow-up on each):
- **`DeliveryUpdate.record(DeliveryRecord)`** replaces `.outbound`, `.outboundEvent`, `.incomingText`, `.incomingEvent`. `public enum DeliveryRecord { case outbound(OutboundMessage); case incomingText(IncomingText); case incomingEvent(IncomingEvent) }`; a text or an event outbound is told apart by `OutboundMessage.payload`. `roster`, `dropped`, `memberHeard`, `receiptsSent`, `receiptsReceived`, `receiptsRequeued` are unchanged. Festy: match `.record(let r)` then switch on `r`.
- **`MessagePayload`** (`.text(String)` / `.event(EventMessage)`) is the stored body of `OutboundMessage.payload`. `text`, `event`, `isEvent` stay as read-only conveniences (no longer stored properties). `OutboundMessage.init(msgId:payload:sentAtMs:...)` is the full init; `init(msgId:text:...)` stays; the old `event:` init parameter is gone. Code that assigned `record.text`/`record.event` must build a `MessagePayload`. A text-only match needs `!m.isEvent`.
- **Snapshot version 4** (tagged `payload` JSON, written only in the new shape). Versions 1 to 3 load; a v3 file saved by 0.4.0 becomes v4, which a 0.3.0 build moves aside (downgrade loses the queue). Festy: nothing to do unless festy reads the file itself.
- **`AnnounceResult.cancelled`**: the calling task was cancelled and nothing was written to the node (it may have been sealed first; the nonce is discarded). Festy matches `if case .sent` only, so nothing breaks; do not show a failure for it.
- **`Session.positions(replayCurrent: Bool = false) async -> AsyncStream<NodePosition>`**: now `async` (a host that called it without `await` stops compiling; all festy and MeshKit callers already awaited). With `true` the stream first yields every node's current position (own node first, then by node number) with `origin == .replayed`, then follows live; snapshot and subscription happen in one actor turn, so nothing is missed or doubled.
- **`PositionOrigin`** (`.nodeInfo` a NodeDB copy: the handshake dump or a live `NodeInfo` push, so not always old; `.packet` a live position packet; `.replayed` from `positions(replayCurrent: true)`) and **`NodePosition.origin`** (default `.packet` in the memberwise init; JSON without it decodes as `.nodeInfo`, so festy's 0.3.0 stored positions load; fixture `Tests/Fixtures/location/node-position-0.3.0.json`). `MeshNode` JSON also carries it.
- **`NodePosition.altitudeM` is `Double?`** (was `Int32?`; whole-metre values in stored JSON still decode); `NodePosition.coarseAccuracyM: Double?` (half the cell diagonal from `precisionBits`; nil for 0 or >= 32; UNVERIFIED against firmware) feeds `LocationFix.accuracyM`.
- **`NodePosition.trustedFixTimeMs: Int64?`**: `fixTimeMs` when it is positive. Otherwise, for a live `.packet` position, `orderingTimeMs` (its receive time really is "now"); for a NodeDB position (`.nodeInfo`, `.replayed`) it is `gpsTimestampMs` when positive, else nil: never the receive time, because the node may have held the fix for hours. `NodeLocationSource`, `StatusSummary.fixText` and `PositionAccuracySampler` use it, so a node position with no node time (a NodeDB copy restamped at the handshake) is no longer treated as fresh. Behaviour change: a `gpsTimestampMs` of 0 now falls through to this rule in the sampler. For a friend's displayed age follow P3-18, not this property alone: `gpsTimestampMs` first, else "sent N ago" from `fixTimeMs`, unknown when both are absent; never `receivedAtMs`.
- **`Session.lastConnectError() -> Error?`**: the last failed connect attempt's error, cleared on any successful connect (even one superseded by `stop()`); not recorded when the connect was cancelled or superseded by `stop()`.
- **Fix (no API change):** `DeliveryEngine.handleInbound` ignores packets after `stop()` (no save, no `memberHeard`, no pending receipt); a packet suspended in the store load when `stop()` runs is dropped.
- Delivery limits (max attempts, max age, queue caps, retention) now come from one table per class in `DeliveryEngine`; values unchanged.

UNVERIFIED: none of the 2A changes ran against a real node or a device; the App target was checked only by the gate's Simulator build.

Group 2B, `MeshClient` and the moved helpers. **Breaking source changes** (festy follow-up on each; design `docs/archive/briefs/fable40-p2b-design.md`):
- **`BLETransport.restored(central:matching:config:clock:waitMs:) async -> BLETransport?`** (`matching:` is an optional `BLEPeripheralID`; an id missing from a non-empty restore list returns nil) replaces the sync form (and `#if os(iOS)` is gone: `restoredPeripheralIDs` is empty on macOS). It waits for the first central state other than `.unknown`, or `waitMs` (5 s) on the clock; cancelling or timing out still returns a transport when the restore list has an id (hub and Natan, 2026-10-16). Festy's only caller is its own `NodeDiscovery` copy.
- **`NodeDiscovery`, `DiscoveredNode`** (same shape and names as the demo's and festy's copies; festy's copy shadows MeshKit's inside the festy module until festy deletes it), **`BLENodeDiscovery`** (`init(central:)`, `shared(restoreIdentifier:)`: one `CoreBluetoothCentral` per identifier per process, so a second screen cannot create a second central; transports are plain `BLETransport`, no `ProbingTransport`: read `Session.lastConnectError()`), and **`SimulatedWorld`** (`Simulation/`: `Entry(id:name:rssi:node:)`, `init(entries:clock:scanIntervalMs:)`, `setFriends`; festy's `MockMeshWorld` can become a one-entry world).
- **`PairingState`** (`crewName`, `crewKeyId`, `pairedPeripheralId`, `pairedNodeName`, `pairedNodeNum`; `Codable`, version 1) and **`PairingStateStore`** (`InMemoryPairingStateStore`, `FilePairingStateStore(url:clock:)`, `FileAppStateStore`'s policy). Festy: switch from `FileAppStateStore`/`AppState` to `FilePairingStateStore` on the SAME url; its existing `app-state.json` loads (unknown keys ignored) and a lean file written by 0.4.0 still loads in a 0.3.0 build. Only do that when nothing else in that file is read: the store writes only the pairing keys, so any other key the host still reads from the file (`displayName`, `sendReadReceipts`, ...) is dropped on the first save, and two writers on one URL can quarantine each other's fresh file. A host that keeps other state in that file keeps one writer (wrap its own store as the demo's `DemoPairingStore` does) or gives the pairing its own URL. `AppState` (demo state) now embeds `pairing: PairingState`; its five old pairing properties are gone (use `appState.pairing.*`).
- **`MeshClient`** (`public actor`, `AppSupport/MeshClient.swift`) is the phone-host facade that replaces the pairing/session/engine/executor plumbing in the demo's `MeshRuntime` and festy's copy of it. `init(discovery:storage:clock:config:)` with `MeshClientStorage(pairing:marks:deliveryURL:)`; `start(crew:)` (load pairing, reconcile crew, resume or restore the node), `stop()` (single use), `pair(nodeID:name:)`, `unpair()`, `reconnect()`, `setCrew(_:)` (removes the old crew's delivery file in the R1 order), `send(text:replyTo:)`, `send(event:...)`, `announce(uid:displayName:)`, `markRead`, `setSendsReads`, `setRetryLimits`, `outbound()`/`outboundEvents()` (the stored queue while unpaired), `events()`, `snapshot()`, `nodes()`, `crewMatchHolds()`, and the escape hatches `currentSession()` and `currentExecutor()` (never start or stop what they return; the client owns the Session, engine, executor and connect guard). Host keeps: wording, PINs and `AppSecrets`, the unfinished-texts confirmation before `setCrew`, `AirtimeGovernor` (call `setRetryLimits`), roster-announce timers, diagnostics logging, the location selector (build it from `currentSession()` on `.link(.connecting)`; the client does not own it, F40-2B-1).
- **`MeshClientEvent`**: `snapshot` (first element of every stream), `link(MeshClientLink)`, `pairingFailed(MeshPairingFailure)` (its `code` is the log code; `handshakeTimedOut` and `nodeNotFound` replace log-text matching), `pairingChanged(_, crewEpoch:)`, `crewKeyLost`, `storageFailed`, `session`, `sender`, `delivery`, `nodeConfig`, `connectGuard`. Session events keep their order; sources are not ordered against each other. The node table comes from `.nodeUpdated`/`.nodesReloaded` (they precede every `.position`), so do not call `session.nodes()` per position. `MeshClientLink.derive` is the demo's old link rule (a connecting or handshaking state after a lost link reads as `reconnecting`; a `stopped` session during reconnect leaves the link unchanged).
- **`MeshClient` call order (F40-2B-6):** `pair`, `setCrew` and `unpair` before `start(crew:)` are ignored (no event, nothing saved); pass the latest invite to `start(crew:)`. `stop()` returns only once engine work an intent began (the teardown of an `unpair`, of a `pair` that replaces the node or of a `setCrew` detach, and an engine start) has finished, so no engine still saves its queue after it; a session or connect guard may still be stopping for a moment (no delivery data).
- **`MeshClient.send` and `noCrew`:** `send(text:)` and `send(event:...)` also throw `MeshClientError.noCrew` for a moment while `setCrew` switches crews (the old engine is stopping, the new one not yet attached) and after a failed pairing until its teardown ends. Treat it as "retry" (keep the draft), not as a node or crew problem; do not word it as "not configured for your crew". A distinct `crewSwitching` error is deferred (F40-FR-4).
- **`MeshClient.outbound()` while unpaired:** with no engine it reads the stored delivery file directly; once `unpair()` has returned, the stored queue is final (a read from another task while `unpair` is still saving can see the previous file). A corrupt file is moved aside and reads as empty without a `.storageFailed` event (deferred, F40-FR-6).
- **Fix (`CrewMemberRow.rows`, F40-2A-2):** a friend row's age and ordering use `NodePosition.trustedFixTimeMs`; a row without a trusted time reads "unknown", is stale and sorts last. The `lastHeardMs` fallback is gone.
- **Crew epoch (F40-2B-3, resolved 2026-10-17; reshaped by I-8 after the review of the first version):** events buffered in a host's `events()` stream when a crew switch happens may still be from the old crew, and a key id cannot tell A's old engine from A's new one (A→B→A, leave and rejoin). So `MeshClient.crewEpoch` counts crew changes (never reset; `start(crew:)` with a crew is the first change, epoch 1; `setCrew(nil)` over a saved pairing that names a crew with no key, the key-lost state, also counts), a `setCrew` that changes anything raises it by exactly 1 and returns it, `MeshClientSnapshot.crewEpoch` carries it, `.pairingChanged(_, crewEpoch:)` carries it (the stream position of the switch), and `.delivery(_, crewEpoch:)` and `.connectGuard(_, crewEpoch:)` carry the epoch their engine or guard was made in. Host rule: keep `latestEpoch = max(snapshot.crewEpoch, every .pairingChanged stamp, every .delivery/.connectGuard stamp seen)`. A `.pairingChanged` whose stamp is above `latestEpoch` is the switch point: everything before it in the stream is the old crew's, everything after the new one's; clear the old crew's host data there (no pre-raise before `setCrew`, no need for its return value) and then set `latestEpoch`. Drop a `.delivery` or `.connectGuard` whose stamp is below `latestEpoch`, and re-check the stamp after any `await` in a handler before it writes host state. `CrewEpochGate` (`Sources/MeshKit/AppSupport/CrewEpochGate.swift`) is this rule as a tested helper: seed it with the stored crew key id, feed it the snapshot, `.pairingChanged` and stamps; its `Switch.leftCrewKeyId` names the crew whose data to clear (nil when there was none, or the same crew is back). The demo uses it (`crewGate` in `MeshRuntime`). **Open `events()` and seed `CrewEpochGate(crewKeyId:)` from the stored pairing BEFORE `start(crew:)`** (subscribe, then start): the start-time reconcile (the saved pairing names crew A, the Keychain invite is crew B) emits `.pairingChanged` once, to the subscribers there are then, and that is the only switch point for a crew that changed while the app was closed. A snapshot is never a switch, so a host that subscribes after `start(crew:)` returns sees only a snapshot with the new crew, never learns `leftCrewKeyId`, and keeps the old crew's texts and member table. Pairing-scoped events (`session`, `sender`, `nodeConfig`) are not stamped: the host builds its per-pairing objects from `currentSession()` on `.link(.connecting)`.

UNVERIFIED: none of the 2B changes ran against a real node, a device or real Bluetooth restore; the demo port was checked by the Simulator build and by two runs of the simulated node (pair and save, relaunch and resume).

Group 2D, store and simulator (no source break for festy):
- **`FileDeliveryStore`** now sits on `AtomicJSONFile` (quarantine copies `<name>.corrupt-<ms>`, 0600, newest three kept). Public API, JSON encoding and version policy are unchanged (F40-2D-1): versions 1 to 4 load; any other version (a newer one included) and any decode error are quarantined and read as empty; a read error throws and is never quarantined.
- **`SimulatedNode.Friend.positionTimeMs`** (`Int64?`, default nil = "now"): the time of a friend's position in the NodeDB dump (`lastHeard` and `Position.time`); `moveFriend` records the move time. A friend without a position keeps `lastHeard` = now. Simulator only (F40-2D-2).

Cross-cutting 0.4.0 notes:
- **Replayed packet positions:** a live `.packet` position that `positions(replayCurrent: true)` replays arrives as `.replayed`, whose `trustedFixTimeMs` is nil without a node time, while the copy in `nodes()` still counts as "just now". A host that uses replay for a friends map takes the age from `nodes()` (fixed in 0.5.0, F40-FR-7).
- **Not in 0.4.0:** the location selector stays host-built (F40-2B-1, see `currentSession()` above); a host-visible `crewSwitching` error and a `.storageFailed` for a quarantined stored queue are deferred (F40-FR-4, F40-FR-6, in `decisions.md`).

## 0.5.0 changes (fable-40 P2E: shared location policy; breaking)

Tag `0.5.0`. The version is 0.5.0 because the public API breaks; no persisted format changed (delivery queue, pairing and position files load as before). Rules are numbered as in `docs/briefs/location-policy-draft.md`.

**Breaking source changes:**
- **`LocationSourceSelector.init`** loses `handoverDelayMs` and gains defaulted `allowed`, `crewMatch`, `navigating`, `phoneDenied`.
- **`latest()`** returns `ShownLocationFix?` (was `LocationFix?`).
- **`active()`** is `.phone` right after `start()`. The node source starts at `start()` and runs until `stop()`: it only subscribes to positions, so "active" means "feeding my location", not "running".

**Behaviour changes (rules 2-7, 12):**
- Rule 2: the source at launch is the phone (was the radio as soon as it connected).
- Rules 3 and 5: the phone switches to the radio only when all hold: allowed (rule 1), radio paired, connected, on this crew, the radio's fix at most 5 min old (rule 4), precision at least 19 bits when the fix carries them, else accuracy at most 60 m (rule 6), arrow/finder not open (skipped when the phone's permission is denied, rule 14), and the hold has passed (rule 7). Radio back to phone at once when any fails (was: only after 15 s disconnected, never for a stale fix).
- Rule 7: the 60 s hold applies phone to radio only; the selector wakes exactly when it ends.
- Rule 11: the policy is re-checked on every input change and every `LocationPolicy.recheckIntervalMs` (15 s).
- Rule 12: a switch no longer clears the shown fix; `latest()` keeps the last fix, marked `.aging`, until the new source's first fix.
- Rule 10: the radio's stamp is clamped. Crew markers (`NodePosition.checkedFixTimeMs(nowMs:)`): a GPS stamp from 2023 on (`stampSanityEpochMs`) is trusted however old, so a crew radio that lost lock shows its real age, live and replayed alike; the 15 min lower bound covers only the send time. My own (`NodePosition.myFixTimeMs(nowMs:)` also drops an own NodeDB seed older than 10 min; for my own live packet a present GPS stamp decides alone in both directions: however old, so a radio that lost lock indoors goes stale, and a stamp ahead of the clamp makes it nil rather than letting the send time stand in; my own packet with no stamp at all is nil).
- Rule 17: `MeshClient` writes the phone's clock to the radio after every handshake (`Session.init(..., setsRadioClock: Bool = false)`, `MeshClient` passes true; owed and sent once the link is ready again when a restart hold or a config re-read refused it). UNVERIFIED on hardware (whether firmware accepts it while it has GPS time).

**New API:**
- **`LocationPolicy`** (pure): `Condition`, `Inputs`, `unmet`, `decide`, `fixState`; statics `freshFixMs` 5 min, `maxAccuracyM` 60, `minPrecisionBits` 19, `switchHoldMs` 60 s, `lastSeenAfterMs` 15 min, `recheckIntervalMs` 15 s.
- **`LocationFixState`** (`.live`, `.aging`, `.lastSeen`), **`ShownLocationFix`**, **`selector.shownFixChanges()`**. `.lastSeen` is after 15 min: draw it as "last seen <time>", never hide it (rule 15).
- Setters on the selector: `setAllowed`, `setNodePaired`, `setCrewMatch`, `setNavigating`, `setPhoneDenied`.
- `NodeLocationSource.init(..., clock:)`; `NodePosition.checkedFixTimeMs(nowMs:)` (rule 10 clamp for any node, for crew markers; the NodeDB copy has no lower bound, so an old crew position stays findable), `NodePosition.myFixTimeMs(nowMs:)` (adds the 10-min own-seed rule), and the tolerance statics (with `stampSanityEpochMs`). `trustedFixTimeMs` is unchanged.
- **`LocationFix.precisionBits: UInt32?`** (new defaulted init parameter; `NodeLocationSource` fills it; rule 6 uses it before `accuracyM`).
- `SimulatedNode.radioClockSets` (test hook for rule 17).

**Fixes:** F40-FR-1 (the connect bound covers only a transport's first link; the known issue is gone; background reconnect UNVERIFIED on a device), F40-FR-6 (`.storageFailed(file: .deliveryQueue, operation: .load, code: "quarantined")` once, by the read that moved a stored queue aside), F40-FR-7 (replay stores the live packet's checked time, `checkedFixTimeMs` at arrival, as `fixTimeMs`), RV-3 (a crew packet's old GPS stamp is trusted from `stampSanityEpochMs` on), RV-4 (an owed clock write whose retry meets a new restart hold is owed again, not dropped for the link), RV-5 (`fixState` of a fix without a time is `.live` or `.aging` by source, never "last seen 1970").

**What festy must do in Task 2:**

festy builds its own `Session` (`App/Mesh/MeshRuntime.swift`), does not use `MeshClient`, and has no `LocationSourceSelector` yet (its own `MyLocationDirector`/`MyLocationPolicy` switch today), so it builds the selector rather than adapting one.

0. Pass `setsRadioClock: true` to `Session.init(transport:clock:config:...)` (or adopt `MeshClient`, which passes it). Without it rule 17 never runs and rule 10 is the only guard against wrong radio stamps. Done criterion for Task 2.
1. Build the selector from the session: `NodeLocationSource(positions: { await session.positions() }, myNodeNum: { await session.myNode()?.nodeNum }, clock:)` and `LocationSourceSelector.availability(from: session)`, as `App/Model/MeshRuntime+Events.swift` does. Wrap festy's `LocationManager` as the phone `LocationSource` (directly, or as a `PhoneLocationProvider` in `PhoneLocationSource(provider:)`): its fixes carry `source == .phone`, no `nodeNum`, and `fixTimeMs` always set, never 0. Pass its flag (`mesh.nodeIsPrimaryLocation`) as `allowed`, and push crew match, navigating (arrow/finder open), phone-denied and node-paired through the setters (`setAllowed`, `setCrewMatch`, `setNavigating`, `setPhoneDenied`, `setNodePaired`) on every change. Single use: build a new selector when the session changes.
2. Replace `MyLocationDirector`'s switching with the selector and delete `MyLocationPolicy`; the selector owns the switching.
3. Subscribe to `shownFixChanges()` (a `ShownLocationFix` with its `LocationFixState`) for the shown "my location", and to `myLocation()` where only the fixes are needed; `latest()` reads the current one.
4. Use `NodePosition.checkedFixTimeMs(nowMs:)` for crew markers (API unchanged; a marker now shows the real age of an old GPS fix, not "just now") and label them "last seen <time>" after 15 min (`LocationPolicy.lastSeenAfterMs`); never hide an old position.
5. Publish radio fixes with their +/- estimate (`accuracyM`), not -1 (`CrewModel.publishNodeFix`).

Rule 6 follows the draft's "under 19 bits" wording at any latitude (exit review item 2); the 60 m check applies only to a fix without precision bits (a phone fix).

## Draft 10 changes (spec Draft 10, design D phase D2; not in 0.5.0; not yet tagged)

Draft 10 adds personal keys and friends beside the crew key (spec 2, 8.1, 15 to 16). Everything below is additive: a client started with `start(crew:)` stays in Draft 9 "legacy single-key mode" (one key, permissive audience table, no attribution; it is deleted in a cleanup phase before any merge to main). Design record: `docs/briefs/design-d2-b.md` (decisions 1 to 7), deferred items N78 to N80 in `decisions.md`.

**Start in Draft 10 mode (decisions 1a, 3a: the host persists keys, friends and the registry):**
- `MeshClient.start(crew:keyring:registry:replacedKeys:)`. The engine exists whenever any key is held (own personal key or a crew key); the invite is the truth for the crew key (the keyring's crew keys are replaced by it).
- `setOwnIdentity(uid:personalKey:)`, `addScannedFriend(_:confirmingReplacementOf:)` (a `FriendInvite`; throws `KeyringError.confirmationNeeded(uid:heldKeyId:newKeyId:)`: show both ids, repeat the call with `confirmingReplacementOf: heldKeyId`), `setFriendKeyFromHost(uid:key:)` (replaces and verifies), `hostConfirms(uid:keyId:)`, `hostRefuses(uid:keyId:)`, `removeFriend(uid:)`, `setRegistry([NodeBinding])` (only the host sets the registry; no mesh message does, spec 16.3). Other refusals: `KeyringError` (`duplicateKey`, `ownUid`, `keyIdCollision`, `replacedKey`, `notHeld`), `MeshClientKeyError` (`unavailable`, `ownKeyAlreadySet`, `ownUidLocked`). A refusal changes nothing.
- `keyringSnapshot()`, `keyringSummary()` (ids and verified flags only), `keyringArchive()`: `KeyringArchive` is Codable, versioned (1) and never prints a key in `description`; `restore()` gives `Keyring` + `replacedKeys` for `start`. Store it after every `.keysChanged`. Keep the key bytes in the Keychain as today.
- **`MeshClientEvent.keysChanged(KeyringSummary)`** is a new case of a public enum: add it to festy's `switch` over `MeshClientEvent` (`App/Model/MeshRuntime+Events.swift` here has `case .keysChanged: break`).
- `MeshClientStorage` gains `deliveryFileURL: (@Sendable () -> URL)?` (init parameter, default nil falls back to `deliveryURL(0)`): Draft 10 keeps one delivery file per client.

**Sending (decision 5a; old signatures keep working and mean "the sole crew"):**
- `send(text:replyTo:)` and `send(event:...)`: the sole crew; throw `DeliveryError.noCrewKey` (no crew) or `.ambiguousCrew` (several), `.noPersonalKey` (no own personal key: nothing is queued, nothing probes the gate).
- New: `send(text:replyTo:crew: keyId)`, `send(event:...,audience: DeliveryAudience)` (`.friends` is sealed with the own personal key and written twice; `.crew(keyId:)` with that crew key), `announce(uid:displayName:)` (sealed with the personal key; `.gated(.notConfiguredForCrew)` without one; a uid with control characters or breaking 8.1's `u` rules is `.invalid(...)` before sealing). New errors `DeliveryError.noCrewKey`, `.ambiguousCrew`, `.noPersonalKey`, `.wrongAudience` (texts and receipts are never sealed with a personal key, a roster announce never with a crew key: nothing sealed, nothing written). Extend festy's `catch`/explanations (`FailureExplainer` covers them).
- `OutboundMessage.audience: DeliveryAudience` (`.friends` or `.crew(keyId:)`); an old record decodes as `.crew(keyId: 0)` and is migrated on load.
- **`DeliveryState.sent`** (new, terminal, shown as `Tick.sent`, label "Sent"): an event to all friends has no receipts; after its 2 writes (the 2nd `30 s x J` after the 1st; `.sent` when the 2nd is handed to the node or no `QueueStatus` came within 5 s) it ends `sent`, never `failed(noReceipt)`. `.sent` is finished: it never expires, is never superseded and does not count toward the 50-event limit. A late refusal of a counted copy still gets one more attempt. festy follow-up: handle `.sent` in every `switch` over `DeliveryState` (labels, finality, `Tick`) and in the Events UI.
- `setReceiptSuppression(_ knows: (holderUid, ofUid) -> Bool)` (default nil = never suppress): drops a pending first receipt that another member's receipt under the same crew key already covers; never a re-receipt or a read.
- `RosterAnnouncePolicy.draft10(random:)`: no stranger rule; announce on each completed handshake and every 24 to 36 min (`strangerRuleEnabled == false`).

**Receiving:**
- `ReceivedPacket.attribution: PacketAttribution?` (`.person(uid:viaChannelKey:)`, `.notAttributed`; nil = no receive context, Draft 9 behaviour). `IncomingText` and `IncomingEvent` gain `ownerUid: String?` and `key: KeyRole?` (`.crew` or `.personal(owner:)`); both nil for a legacy client. They carry no crew key id (N79: one crew per `MeshClient`).
- `DeliveryUpdate.friendProfile(owner:displayName:nodeNum:sentAtMs:)`: a valid roster announce from a friend's registered node (the shown name is the newest `sent_at_ms` per node; the registry is never changed by it). Add the case to festy's `switch` over `DeliveryUpdate` (the diagnostics map it to the existing `rosterAnnounce` kind).
- `NodePosition.attributedTo: String?` (Codable, default nil): native `POSITION_APP`, `NODEINFO_APP` and `TELEMETRY_APP` packets from a friend's registered node, decrypted with the friend's personal key, update the NodeDB and `positions()` like decoded ones; other native ports are dropped. A position older than the stored one and a recently seen `(from, id)` repeat are dropped (64 ids per node, 15 min). `Session.receiveCounters()` reads `unboundNode`, `noKey`, `repeated`, `stalePosition`.
- `SessionNote.Code.unboundNode` (info) and `.unboundNodeWarnable` (warning): a packet that decrypts under a held key but comes from a node no registry binding vouches for is dropped before anything is shown (spec 16.3). The optional user warning is only counted and noted (N80).
- Personal-key envelopes (events and roster announces) are never receipted, duplicates included.

**Migration and storage:** one delivery file per client; `DeliverySnapshot` version 5 holds the keyed replay window. A version 1 to 4 file is read once with its Draft 9 window re-keyed as `(crew, <the crew key id the file belonged to>)`, its records as `.crew(thatKeyId)` and its pending receipts with that key id; `MeshClient` passes the id when it moves the old `deliveryURL(crewKeyId)` file to the client file. Leaving a crew purges only that crew's records, pending receipts and window entries. Do not downgrade: an older MeshKit refuses a version 5 file.

**Delivery file versions (D2 exit review):** the legacy engine (`start(crew:)`) writes version 4; only a Draft 10 engine writes version 5. So a host can bump first and switch to Draft 10 mode later: the first Draft 10 load re-keys the version 4 file (decision 4a).

**Lost crew key purges its queue (D2 exit review):** in Draft 10 mode, a crew key the client no longer holds at start (Keychain lost the invite, or the key was refused) has its unfinished texts, events and owed receipts purged at load; Draft 9 mode kept the per-crew file for a rejoin. Keep the crew invite in the Keychain with the personal key.

**Not in this phase:** the 13.5 rotation exception and personal-key rotation (N78), several crews in one `MeshClient` (N79), the unbound-node user warning event (N80), `meshctl` and `SimulatedNode` Draft 10 support (D2c).

**Field tooling:** `tools/field_report.py` counts a `sent` record in `n` but as neither heard, delivered nor failed (friends events only).

## UNVERIFIED (software only)

- Background delivery with the screen locked, state restoration after an iOS relaunch.
- `want_ack` on a broadcast (`heardOnMesh`), real airtime of events and announces, the stranger rule's burst on a real mesh.
- `SimulatedNode` is written from firmware source, not a capture; with `autoReceipts` its friends receipt the phone's texts and events, and read (and reply to) texts only.
