# Final Fable review of fable-40 (efedf11..94a4a43)

Reviewer: Fable, read-only, 2026-10-17, from `docs/archive/briefs/fable40-final-review-brief.md`. Nothing built or run.
Summary: all 41 notes are at `main` as the status table and `decisions.md` say (37 done, #11/#14/#20/#27 dropped or "none" by decision, #41 a design item); no blocker and no data-loss path found in `MeshClient`, the delivery store migration or the position API.
Findings: 0 blocker, 3 should-fix (one pre-existing reconnect bound that `MeshClient` now hands festy, two host-facing doc gaps), 4 minor.

## Question 1: notes coverage

Every note checked against `main` (grep, then the code or doc line). Not done at `main`, by decision only:
- #11 (data-driven validation tables): "none" in the plan, revisit with the next body type.
- #14 (`CrewKey init?`): dropped (F40-2).
- #20 (listen-only guard) and #27 (roster vectors without `from_node 0`): dropped (p2 decisions 1 and 2).
- #41 (multiple crews): design item, no work.

No "done" item has an incomplete fix. Spot checks that confirmed the Phase 1 and 2 items: #2/#21/#37/#39 doc lines (`docs/festy-integration.md:115,22,37,17`), #9 `SystemKeychainSecretStore.swift`, #13/#22 `FailureExplainer.explain(_:appExplanation:crewSetupAdvice:)`, #25 `tools/vectors/vecgen/`, #26/#33 `docs/briefs/checklist-enum-cases.md` and `CLAUDE.md:66`, #29 `DiagnosticMapper.kinds(for: DeliveryRecord)`, #30 `DeliveryEventTestSupport.sealEvent`, #36 `RosterAnnouncePolicy.onReadyIfNeeded`, #7 `proto/meshtastic` vendored and no `.gitmodules`, #3/#28/#34/#38 (`MessagePayload`, `DeliveryRecord`, `ClassPolicy`, `AnnounceResult.cancelled`), #5/#16/#18 (`altitudeM: Double?`, `coarseAccuracyM`, `positions(replayCurrent:) async`, `PositionOrigin`), #6 (`FileDeliveryStore` on `AtomicJSONFile`), #15 (`Friend.positionTimeMs`), #1/#12/#24/#10/#17/#23/#19 (`MeshClient`, `NodeDiscovery` + `BLENodeDiscovery.shared`, `SimulatedWorld`, `PairingState`, `restored(...) async`).

## Findings (most severe first)

### FR-1 (should-fix, pre-existing) A node paired in this launch reconnects for ever with the 20 s first-pairing bound
- `Sources/MeshKit/AppSupport/BLENodeDiscovery.swift:75-84`, `Sources/MeshKit/Transport/BLE/BLETransport.swift:276`, `Sources/MeshKit/AppSupport/MeshClient.swift:409-415,440-447`.
- Scenario: festy pairs over `MeshClient.pair` → `transport(for:crew:firstPairing: true)` → `BLETransportConfig()` (connectTimeoutMs 20 s). The client keeps that one Session and transport for the whole pairing (`reconnectNow` reuses it; only a relaunch's `resume` gets the unbounded `connectTimeoutMs: nil` transport). After the first handshake every lost-link reconnect of that launch is a 20 s-bounded `central.connect` plus a `clock.sleep` backoff loop in `Session.supervise`, never a pending CoreBluetooth connect. With the app in the background iOS does not run those timers reliably, so a node that walks out of range and back after a same-launch pairing may not reconnect until the app is foregrounded, while the same node after a relaunch reconnects by itself. The two paths also behave differently for the user ("connecting" for ever vs "reconnecting, attempt N").
- Confirmed: code read for the bound and the transport reuse; the background stall itself is plausible, not traced (docs mark background delivery UNVERIFIED). Pre-existing in the 0.3.0 demo (`git show 0.3.0:App/Model/NodeDiscovery.swift:107`), so not a Phase 2 regression, but festy now inherits it through MeshKit instead of its own copy.
- Fix: let the bound cover only the first connect of a transport: `BLETransportConfig.connectTimeoutMs` consumed once a connect has succeeded (or a `firstConnectTimeoutMs` field; `BLETransport.connect` takes the bound only while no link has ever come up on this transport). `BLENodeDiscovery.config(firstPairing:)` then keeps its two shapes.
- Test: `BLETransportTests` with the fake central: first `connect()` times out at 20 s on the manual clock; after a successful connect and a drop, a second `connect()` is still pending at 21 s. `MeshClientPairingTests`: pair, handshake, drop the link, advance 25 s, assert the session is still `.connecting`/pending, not `.waitingToReconnect`.

### FR-2 (should-fix, docs) `FilePairingStateStore` on festy's existing `app-state.json` drops every other key on its first save
- `Sources/MeshKit/AppSupport/PairingStateStore.swift:83-91` (writes only the five pairing keys), `Sources/MeshKit/AppSupport/AtomicJSONFile.swift:7-8` (one owner per URL), `docs/festy-integration.md:156` ("switch ... to `FilePairingStateStore` on the SAME url").
- Scenario: festy follows the doc and points the store at its `app-state.json`, but still reads any non-pairing `AppState` key from that file (`displayName`, `sendReadReceipts`, `incoming`, `memberLastHeard` ...) through `FileAppStateStore`. The client's first `.pairingChanged` save rewrites the file with the pairing keys only: those values are gone, and two writers on one URL can quarantine each other's fresh file (read-then-quarantine is check-then-act). Notes #17/#23 say the extra fields are demo-only, so festy may well not read them, but the doc does not say the save is destructive for them.
- Confirmed: code read.
- Fix: one sentence in the 2B section: "only when nothing else in that file is read; a host that keeps other state there keeps one writer and wraps its store as the demo's `DemoPairingStore` does, or gives the pairing its own URL". Optionally make `FilePairingStateStore.save` merge over the existing JSON object (keep unknown keys), which removes the trap for every host.
- Test: `FilePairingStateStoreTests`: write the demo fixture `app-state.json`, save a pairing, assert which keys remain (pins the chosen behaviour either way).

### FR-3 (should-fix, docs) The crew-epoch rule does not say the host must open `events()` before `start(crew:)` and seed the gate from its stored pairing
- `docs/festy-integration.md:163` (crew epoch paragraph), `Sources/MeshKit/AppSupport/MeshClient.swift:263-277,338-355`, `Sources/MeshKit/AppSupport/CrewEpochGate.swift:39-49`.
- Scenario: at launch the Keychain invite is crew B and the stored pairing names A. `startNow` → `reconcileCrew` removes A's delivery file, bumps the epoch to 1 and emits `.pairingChanged(B, 1)` once, to the subscribers it has then. A host that subscribes after `start` (or after awaiting it) gets a snapshot with epoch 1 and mirror B; `observe(snapshot:)` is "never a switch", so `CrewEpochGate` never reports `leftCrewKeyId = A` and the host keeps A's received texts and member table under B. The demo avoids it (`App/Model/MeshRuntime.swift:218-221` subscribes first, and `loadInvite` has its own stale check), but festy codes against the doc, which only says "subscribe, then start" for `Session` (0.2.0 section) and nothing for `MeshClient`.
- Confirmed: code read; `CrewEpochGateTests.testTheSnapshotRaisesLatestWithoutASwitch` pins the gate side.
- Fix: in the 2B bullets and the `events()` doc comment: "open `events()` and seed `CrewEpochGate(crewKeyId:)` from the stored pairing before `start(crew:)`; the reconcile's `.pairingChanged` is the only switch point for a crew that changed while the app was closed". Alternative in code: `MeshClientSnapshot` could carry `previousCrewKeyId`/a pending switch for late subscribers, but the doc line is enough for festy.
- Test: `MeshClientCrewEpochTests`: stored pairing A, `start(crew: B)`, then `events()`: assert the snapshot alone gives no `Switch` (documents the rule).

### FR-4 (minor) `send` throws `.noCrew` while a crew switch is between detach and attach; the demo words it as "not configured for your crew"
- `Sources/MeshKit/AppSupport/MeshClient.swift:593-594,804-807`, `App/Model/MeshRuntime+Actions.swift:310-312`.
- Scenario: the user taps Send while `setCrew` runs (the old engine is stopping, the new one not yet attached) or while a failed pairing's teardown is queued; `currentEngine()` throws `noCrew`, and a host that maps `noCrew` with `context != nil` to `notConfiguredForCrew` shows a node problem that does not exist.
- Confirmed: code read; a race of one UI action against a switch, no data lost (the text stays in the draft).
- Fix: either a `MeshClientError.crewSwitching` thrown while `crew != nil && context?.engine == nil` within an intent, or a doc line on `send` ("`noCrew` is also thrown for a moment during `setCrew` and after a failed pairing; retry").
- Test: `MeshClientCrewTests`: hold the old engine's store save open (the rig can wrap stores), call `send` during `setCrew`, assert the error kind.

### FR-5 (minor, docs) The construct section still describes the sync `BLETransport.restored(central:)`
- `docs/festy-integration.md:17`: "after a relaunch `BLETransport.restored(central:)` once the central reported a state other than `.unknown`". The call is `async` now and waits itself (0.4.0 section, line 150); a reader of the construct section writes the old wait again.
- Confirmed: doc read against `BLETransport.swift:683-706`.
- Fix: replace with "after a relaunch `await BLETransport.restored(central:matching:)` (it waits for the central state itself)". No test.

### FR-6 (minor) `outbound()` while unpaired reads the file through a throwaway store: a quarantine there is silent, and a read during `unpair` can be stale
- `Sources/MeshKit/AppSupport/MeshClient.swift:811-819`, `Sources/MeshKit/Delivery/DeliveryStore.swift:178-190`.
- Scenario: (a) the delivery file is corrupt; the host calls `outbound()` while no engine exists; `FileDeliveryStore.load()` moves the file aside and returns nil, so the host sees an empty queue and no `.storageFailed` (that event is only for a thrown read). (b) the host calls `outbound()` right after `unpair()` returned to its pump but while `unpairNow`'s `stopContext` is still saving (the client clears `context` before the save): the read is the previous file, atomic but stale. Neither loses data the engine would have kept (its own load quarantines the same file).
- Confirmed: code read; (b) plausible, not traced.
- Fix: for (a) emit `.storageFailed(file: .deliveryQueue, operation: .load, code: "quarantined")` when `load()` returns nil and `AtomicJSONFile.hasQuarantinedFile()` is true; for (b) a doc line on `outbound()` ("after `unpair()` returns the stored queue is final") since `unpair` awaits the save before returning (it does, through `stopContext`), so only a host that reads from a pump mid-unpair sees it.
- Test: write a corrupt delivery file, `outbound()` while unpaired, assert the storage event.

### FR-7 (minor) `positions(replayCurrent: true)` restamps a live packet position as `.replayed`, which has no trusted time without a node time
- `Sources/MeshKit/Session/Session.swift:356-366`, `Sources/MeshKit/Location/NodePosition.swift:58-66`.
- Scenario: a friend's node without a time source sends a `POSITION_APP` (fixTimeMs 0); the session stores it in the node table as `.packet` with `receivedAtMs` = now, so `trustedFixTimeMs` is "now". A host that opens `positions(replayCurrent: true)` a second later gets the same position as `.replayed`, whose `trustedFixTimeMs` is nil ("unknown"), while the node table's copy (`nodes()`) still says "just now". Two answers for one fix.
- Confirmed: code read. MeshKit's own consumers do not replay (F40-2A-3), so only a host that uses replay for a friends map sees it.
- Fix: keep the stored `origin` and mark replay separately (`replayed: Bool`, or `PositionOrigin.replayed(of: PositionOrigin)`), or compute `trustedFixTimeMs` from the stored origin before overwriting. Doc alternative: "a replayed packet position loses its receive-time trust; use `nodes()` for its age".
- Test: `SessionPositionTests`: packet position with time 0, then `positions(replayCurrent: true)`: assert the replayed element's `trustedFixTimeMs` equals the table copy's.

## Checked and fine
- `MeshClient` lifecycle: intents one at a time (`serially`/`enqueue`), `stop()` never waits on intents but on `inFlight` (unpair teardown, setCrew detach, engine start with its late `engine.stop()`), `teardownTail` and `saveTail`; `beginInFlight` always after a same-turn `!stopped`/`context === ctx` check; stop during the restore wait, during `startContext` (session started then stopped), during `attachCrew` (guard started after the stop is turned off); pair/setCrew/unpair before `start()` are no-ops.
- Failed first pairing: `failPairing` does not suspend, takes the engine out of the context before anything stops it, reads `lastConnectError()` before the session stops; the teardown intent's file rule (`engineKeyId != pairing.crewKeyId || switches != crewSwitches`) keeps the queue of a failed pairing with no switch and removes it after any switch; a `pair(X)` queued behind X's teardown is not released or reported over; `unpair` during a teardown; the host's `pairingFailed` guard on the node id.
- Crew switch (R1 order): engine stops and saves before its file goes, also with a friend text in flight (`inbound` gen check plus the engine's `stopped` gate); `requireCrew(nil)` after the stop; `discovery.crewChanged`; the simulated node's crew on `transport(for:)`.
- Crew epoch: bumped once per change (start with an invite, name-only change, key-lost leave, rejoin), `.pairingChanged` emitted synchronously before `attachCrew` reads the epoch, so no new-crew `.delivery`/`.connectGuard` precedes its switch point; `CrewEpochGate` A→B→A and key-lost-then-rejoin (`leftCrewKeyId` nil); `isCurrent` after awaits in the demo's guard handler.
- Pairing persistence: `PairingState` flat codec shared with `AppState` (same keys, version line once), `FilePairingStateStore` newer-version check on load and on every save, quarantine only on decode failure, read errors thrown; `DemoPairingStore` keeps one writer; the client's `pairingWritable` after a failed load; saves chained so an older pairing never lands after a newer one; the pairing saved only at the first handshake, cleared before an unpair's teardown.
- Delivery store: `OutboundMessage` v1 to v3 legacy keys, v4 tagged payload, payload-plus-legacy and mixed-kind rejected, v4 written without any key a v3 build could misread; `FileDeliveryStore` version policy (1...4 load, else quarantine) on `AtomicJSONFile`; `DeliveryEngine.persist` guarded on `loaded`, so a stop during the load writes nothing and `startEngine`'s late stop writes the loaded queue; `handleInbound` stopped gates before and after the load; `send`/`send(event:)`/`markReadOutcome` re-check after the load; `announce` `.cancelled` only for `Task.isCancelled` and `CancellationError`; `ClassPolicy` values match the 0.3.0 constants.
- Position API: `NodePosition` decoder for 0.3.0 JSON (no origin, integer altitude, unknown origin → `.nodeInfo`), `trustedFixTimeMs` rule and its three users, `coarseAccuracyM` range (1...31), `positions(replayCurrent:)` snapshot and subscribe in one turn with own node first, `lastConnectError` set on failure (not on cancel or supersede) and cleared on success.
- BLE: `restored(central:matching:)` waits for the first non-`.unknown` state or `waitMs`, cancelling ends the wait and still returns a transport when the list has the id; a `matching` id absent from a non-empty list returns nil (no fallback to the first); `CoreBluetoothCentral.stateUpdates()` yields the current state in the same queue turn; `BLENodeDiscovery.shared` one central per identifier under a lock.
- Simulation: `SimulatedWorld` scan loop ends on cancel or clock error, duplicate ids keep the first entry, one `SimulatedLink` per entry retiring the previous pairing's transport; `Friend.positionTimeMs` into `lastHeard` and `Position.time`.
- Demo port: `RuntimeContext` made on the `.link(.connecting)` of each pairing from `currentSession()`, dropped on `.notPaired`/`pairingFailed`; selector rebuilt on the session; `markRead` re-checks the crew after the await; `.delivery`/`.connectGuard` gated by the epoch; `adopt`/`leaveCrew` ordering of Keychain and `setCrew` is crash-consistent with `reconcileCrew` at the next launch.
- Docs vs code: every 0.4.0 signature, default and ordering claim read in the 2A and 2B sections matches the code except FR-2, FR-3 and FR-5.

## Not checked
- `SystemKeychainSecretStore.swift` and `AtomicJSONFile` beyond read/write/quarantine (Phase 1, shipped in 0.3.0; F40-D1 stands), `tools/vectors`, `spec/`, `Sources/MeshProto`.
- Tests line by line (`Tests/MeshKitTests/MeshClient/*` read for names and coverage only), the `MeshClientRig`.
- `Session.swift` outside the connect/supervisor, `requireCrew`, `positions` and `lastConnectError` regions; `NodeConfigExecutor` outside the connect guard; `LocationSourceSelector`; meshctl beyond the `CLIFormat` diff.
- App views, `SimulationDriver`, `DemoWorld` scenarios beyond the entries list.
- Anything on a device or real Bluetooth (restore, background reconnect, FR-1's stall), and the deferred items in `decisions.md` (F40-D1 to D3, F40-2A-1 to 5, F40-2B-5, F40-2B-7), which were not re-litigated.

## Open questions for the hub
1. FR-1: fix before `0.4.0` (it changes `BLETransportConfig` semantics, a Transport/BLE edit) or ship as a deferred finding with a doc line in the 2B section? Festy's background reconnect is unverified either way.
2. FR-2: doc line only, or make `FilePairingStateStore.save` key-preserving (one more `AtomicJSONFile` read-modify-write, and then the "one writer" rule still holds)?
