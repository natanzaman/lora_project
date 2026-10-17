# Design: fable-40 Phase 2 group 2B (MeshClient and host glue)

Design pass for the hub (session local_257350c5), written 2026-10-16 against `main` `4292c94`, read-only. Plan: `docs/briefs/fable40-p2.md` (section 3 2B rows, section 4 Wave 2). Evidence: `docs/briefs/fable40-post-p4-review-findings.md` (Table 1 rows 1, 10, 12, 17, 19, 23, 24; Table 2 R5, R6, R8, R11 to R14). 2B starts after 2A and 2D are merged and designs against 2A's **target** shapes from the plan. Every place that leans on a 2A shape is tagged **[2A-dep Dn]** (list in section 9): the hub checks each against 2A's merged code before Natan approves.

## Outline for Natan

Simple choices (what was chosen):
- `restored(central:) async`: MeshKit waits for Bluetooth to settle itself (5 s cap) and replaces the old call that made hosts wait; it now builds on macOS too, so it is tested.
- `ProbingTransport` is deleted; a failed pairing's reason comes from `Session`'s last connect error, which 2A adds.
- Scripted world: a generic `SimulatedWorld` (node entries, scan, friends, crew) moves into `MeshKit/Simulation`; the demo's node names, friends and scenarios stay in the demo as a small factory.
- `MeshClientRig` in `Tests/` is built first: it pins today's hand wiring of Session + engine + executor before `MeshClient` exists.
- meshctl is not touched: it keeps wiring the primitives itself (R6).
- The location selector stays with the host (festy does not use it); `MeshClient` hands out the current session to build one.
- Work split: the 2B orchestrator writes two shared declarations first, then three Opus implementers run in parallel, a fourth (scripted world) takes the first free slot, then one implementer ports the demo app and deletes what it replaced.
- 2B never edits `DeliveryEngine` or `Session`; two ordering checks go back to the hub as 2A follow-ups (section 9).

Complex choices:
- **MeshClient API shape.** One `MeshClient` actor per app process, for phone hosts (demo, festy). It owns the pairing (one Session + executor per paired node, plus an engine while a crew is set), restores it at launch, and saves the pairing. Intent methods: `start`, `pair`, `unpair`, `reconnect`, `setCrew`, `send`, `announce`, `markRead`, `stop`. Node setup (check, apply, SOS) stays on the executor the client hands out; wording, banners, PINs, airtime policy and location stay in the host.
- **Event stream.** One `events()` stream: it starts with a snapshot of the current state, then forwards every Session, engine, executor and guard event of the current pairing in order, plus a few client events (link phase, pairing failed, pairing saved, storage failure). Events from an old pairing never leak after unpair or a crew switch. The client keeps the node table from the node events Session already sends before each position, so no host refetches `nodes()` per position (R5).
- **Pairing-state migration.** A new lean `PairingState` (crew name and id, paired node id, name, number) with `FilePairingStateStore` reads today's `app-state.json` unchanged, at the same version, so festy keeps its paired node on upgrade and an older build still reads the new file. The demo's `AppState` keeps its demo fields and embeds `PairingState` with the same JSON keys, so the demo's file does not change either. A committed fixture of today's file proves both (R13).
- **Discovery move.** The `NodeDiscovery` protocol and `BLENodeDiscovery` move into MeshKit unchanged in shape. `BLENodeDiscovery.shared(restoreIdentifier:)` hands out one instance (one Bluetooth central) per process, so festy can no longer create a second central with the same restore id (#24). The simulated world implements the same protocol.

## 1. Scope

In: #1 (`MeshClient`), #12 + #24 (discovery, one central), #10 (scripted world), #17 + #23 (lean pairing state), #19 (`restored async`); R5, R6, R8 part 2 (`ProbingTransport` removal), R11, R12, R13, R14. Out: everything in `fable40-p2.md` section 3 "Not in Phase 2"; `Sources/meshctl/` (R6); `DeliveryEngine.swift`, `Session/*` (2A's; follow-ups go to the hub); `LocationSourceSelector` (see 2.6); spec and wire format (no change, so no adversary run).

## 2. MeshClient (item #1, R5, R6, R8)

### 2.1 Chosen: an actor that owns the pairing; primitives stay reachable

`public actor MeshClient` in `Sources/MeshKit/AppSupport/MeshClient.swift` (types in `MeshClientTypes.swift`). Actor like `Session` and `DeliveryEngine`, so the client's state needs no locks and the host's main actor never blocks. It replaces the demo's `RuntimeContext` plumbing (`MeshRuntime.swift:361-510`, `MeshRuntime+Events.swift:11-161`) and festy's copy of it.

Rejected: (a) a full facade wrapping every executor call (check, apply, SOS, extra-channel removal, marks): it doubles a large API that 2A does not change and hosts already use well; the client hands out `currentExecutor()` instead. (b) a thin owner that only builds the trio and leaves sends to the host: the host would then hold an engine that a crew switch has already stopped, the race R1 is about.

```swift
public actor MeshClient {
    public init(discovery: any NodeDiscovery, storage: MeshClientStorage, clock: any MeshClock = SystemClock(),
                config: MeshClientConfig = MeshClientConfig())
    // internal init adds `makeSession: (MeshTransport) -> Session` for tests (ids, random, heartbeat 0)

    // Lifecycle. Single use: after stop() every intent is a no-op or throws .stopped.
    public func start(crew: CrewInvite?) async          // load pairing, reconcile crew, resume or restore the node
    public func stop() async                            // engine.stop, guard off, session.stop, streams finish

    // Pairing
    public func pair(nodeID: String, name: String?) async   // unpairs a current node first
    public func unpair() async                               // stops the pairing, clears the node part, keeps the crew
    public func reconnect() async                            // same Session: stop + start (one reader per transport)

    // Crew (the host owns AppSecrets and the "unfinished texts" confirmation)
    public func setCrew(_ invite: CrewInvite?) async     // detach, remove old crew's delivery file, attach new

    // Messaging, routed to the current engine
    public func send(text: String, replyTo: Receipt? = nil) async throws -> OutboundMessage   // [2A-dep D2]
    public func send(event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil,
                     sentAtMs: Int64? = nil) async throws -> OutboundMessage                    // [2A-dep D3]
    public func announce(uid: String, displayName: String) async -> AnnounceResult           // [2A-dep D4]
    public func markRead(fromNode: UInt32, msgId: UInt64, receivedAtMs: Int64) async -> Bool
    public func setSendsReads(_ on: Bool) async          // kept and applied to every later engine
    public func setRetryLimits(_ limits: DeliveryRetryLimits) async   // same (host's AirtimeGovernor decides)
    public func outbound() async -> [OutboundMessage]    // engine records, or the stored queue while unpaired [2A-dep D2, D7]

    // Queries and escape hatches (never start/stop these, never start/stop the guard)
    public func events() async -> AsyncStream<MeshClientEvent>
    public func snapshot() -> MeshClientSnapshot
    public func nodes() -> [MeshNode]                    // the table kept from events (R5)
    public func crewMatchHolds() async -> Bool?
    public func currentSession() -> Session?             // for a LocationSourceSelector, ping, positions(replayCurrent:) [2A-dep D5]
    public func currentExecutor() -> NodeConfigExecutor? // check, apply, SOS, removeExtraChannels, markedNodes
}

public struct MeshClientStorage: Sendable {
    public var pairing: any PairingStateStore
    public var marks: any NodeMarkStore                  // shared by every pairing's executor
    public var deliveryURL: @Sendable (UInt32) -> URL    // per crew keyId, e.g. delivery-%08x.json
}
public struct MeshClientConfig: Sendable { public var session = SessionConfig(autoReconnect: true); public var delivery = DeliveryConfig() }
public enum MeshClientError: Error, Sendable, Equatable { case stopped, noCrew }
```

Errors: `send` without an engine throws `MeshClientError.noCrew`; engine errors pass through unchanged. `announce` without an engine returns `.notReady` (today's meaning). `markRead` without an engine returns false.

### 2.2 Event stream (R5)

```swift
public enum MeshClientEvent: Sendable {
    case snapshot(MeshClientSnapshot)          // first element of every events() stream
    case link(MeshClientLink)                  // derived link phase, emitted on change
    case pairingFailed(MeshPairingFailure)     // a first pairing ended; the pairing is gone
    case pairingChanged(PairingState)          // what was saved (paired, node number learned, unpaired, crew mirror)
    case crewKeyLost(crewName: String?)        // start(crew: nil) while the saved pairing names a crew
    case storageFailed(file: DiagnosticStorageFile, operation: DiagnosticStorageOperation, code: DiagnosticCode)
    case session(SessionEvent)                 // every event of the current Session, Session's order
    case sender(PacketSenderEvent)
    case delivery(DeliveryUpdate)              // current crew's engine, unchanged [2A-dep D2]
    case nodeConfig(NodeConfigStatus)
    case connectGuard(NodeConfigGuardEvent)
}
public enum MeshClientLink: Sendable, Equatable {
    case notPaired, connecting(firstPairing: Bool), handshaking, ready(MyNodeSummary), reconnecting(attempt: Int)
}
public struct MeshClientSnapshot: Sendable { pairing, link, sessionState: SessionState?, myNode, nodes: [MeshNode], crewKeyLost: Bool }
public struct MeshPairingFailure: Sendable {
    public var nodeID: String
    public var error: (any Error)?             // Session's last connect error [2A-dep D1]
    public var handshakeTimedOut: Bool         // from SessionNote .handshakeTimeout, no log-text matching
    public var nodeNotFound: Bool              // discovery returned no transport
    public var code: DiagnosticCode            // error's code, pairing.handshake_timeout, pairing.node_not_found, transport.connect_failed
}
```

- Chosen: pass the primitives' events through, wrapped, plus six client events. Rejected: a curated host-level event set (a `.textArrived`, `.nodeMoved` ...): it would re-map every `DeliveryUpdate` case 2A is reshaping right now and hide fields hosts use (`.note`, `.queueStatus` for the diagnostic log).
- Order: one pump per source, each forwarding in its source's order; sources are not ordered against each other (as today: separate streams). The client subscribes before `session.start()` (festy-integration "Subscribe, then start"), so a host that subscribes to `events()` right after `pair` misses nothing: the snapshot carries what came before.
- Stale events: each pairing and each crew attach has a generation; pumps of an old generation drop their events (today's `context === ctx` checks). Tested.
- R5: `Session` emits `.nodeUpdated` or `.nodesReloaded` before every `.position` (`Session.swift:767-768, 1037-1038, 1151-1157`). The client keeps its table from those two events only and never calls `session.nodes()` per position; `.session(.position)` is forwarded as it is. The demo's `nodesChanged(refetch: true)` (`MeshRuntime+Events.swift:64-65`) goes away. [2A-dep D5]
- `MeshClientLink` is the demo's `publishLink` rule (`MeshRuntime+Events.swift:104-113`: connecting or handshaking after a lost link reads as reconnecting) as a pure `static func derive(state:linkDownSinceMs:lastAttempt:)`, unit tested. Host wording (`Explanation`, `LinkRowPolicy`, banners) stays in the host.
- Buffering: unbounded, like `Session`'s fanout; a small private fanout in `MeshClient.swift` (Session's is private and 2B must not edit Session).

### 2.3 Lifecycle

- `start(crew:)`: `pairing.load()`; a throw (unreadable, `newerVersion`) emits `.storageFailed(.appState, .load, ...)` and the client runs on an empty pairing and never saves (today's `stateWritable = false`). Crew reconcile = today's `loadInvite` (`MeshRuntime.swift:228-258`): a different crew in `crew` than the saved mirror removes the old crew's delivery file (`CrewSwitch.staleKeyId`), updates and saves the mirror; no crew but a saved mirror emits `.crewKeyLost` and keeps the mirror. Then, with a saved node, resume (below); without one, `.link(.notPaired)`.
- Resume and background restore: `discovery.restoredTransport(matching:)` first (iOS relaunch; `BLENodeDiscovery` uses `await BLETransport.restored(central:)`, section 5), else `discovery.transport(for:crew:firstPairing: false)`; nil emits `.pairingFailed(nodeNotFound)` and keeps the pairing (the node may come back; today's "Forget the node" advice is host wording).
- `stopped` is re-checked after every suspension in `start`, `pair` and `setCrew`: a `stop()` during the 5 s restore wait leaves no started Session behind (festy's own guard, `festy_app/App/Mesh/MeshRuntime.swift:90-92`).
- Context start, in this order (today's `startContext`/`attachCrew`/`startEngine`): Session, executor (shared mark store); subscribe session events, sender events, executor status; with a crew: engine with stored retry limits and sends-reads, `requireCrew`, subscribe received packets (piped to `handleInbound`), engine updates, `startConnectGuard`; `session.start()`; `engine.start()`.
- First pairing: `.waitingToReconnect` while the first handshake is pending ends the pairing: read the session's last connect error [2A-dep D1] and the handshake-timeout note, stop the context, `discovery.release`, emit `.pairingFailed`; nothing is saved. The first `.handshakeComplete` saves node id, name and number; a later one with another node number saves the number.
- Crew switch (`setCrew`), order fixed by R1: cancel crew pumps, `stopConnectGuard`, `engine.stop()` (saves its queue), `requireCrew(nil)`, `discovery.crewChanged(nil)`, remove the old crew's delivery file when the key id changed, save the mirror, then attach the new crew on the live session and `discovery.crewChanged(new)`. The link stays up (decisions N22). [2A-dep D6]
- `unpair`: stop the context (pumps, guard, engine, session), `discovery.release`, clear the node part of the pairing, keep the crew, `.link(.notPaired)`. `reconnect`: `session.stop()` then `start()` on the same Session (`MeshRuntime.swift:350-359`: one reader per transport).
- `stop`: like `unpair` without clearing the pairing, then finishes every `events()` stream. Not restartable (festy's runtime is already single use; a new client is cheap).
- iOS background: nothing extra; the Session runs without foreground timers (festy-integration "BLE background"). No scene hooks in the client.

### 2.4 What stays in the host

Wording and banners, `FailureExplainer` calls, PINs and `AppSecrets`, the unfinished-texts confirmation before a crew switch, `AirtimeGovernor` (calls `setRetryLimits`), `RosterAnnouncePolicy` timers, field test, diagnostics logging (from the events; `MeshPairingFailure.code` is the log code), the location selector, the demo's conversation state.

### 2.5 meshctl (R6)

Unchanged. `CLIWatchCommand.swift:153-200` and `CLISendTextCommand.swift:363` keep wiring the primitives (locks, printers, no pairing store). The rig (section 6) pins the same wiring contract they follow.

### 2.6 Location selector: not owned

Rejected owning `LocationSourceSelector`: festy does not use it (`festy_app/App/Mesh/MyLocationDirector.swift` has its own policy), its phone provider is platform code, and it is single use per pairing anyway. Hosts build it on `.link(.connecting)` from `currentSession()` as the demo does today (`MeshRuntime+Events.swift:505-525`). Plan note #1 listed the selector; this narrows it, question 1.

## 3. Lean pairing state (#17 + #23, R13)

Chosen: `Sources/MeshKit/AppSupport/PairingState.swift`.

- `PairingState { crewName: String?, crewKeyId: UInt32?, pairedPeripheralId: String?, pairedNodeName: String?, pairedNodeNum: UInt32? }`, `Sendable, Codable, Equatable`, memberwise init with nil defaults. `currentVersion = 1`, equal to `AppState.currentVersion`: same file, same version line. Encodes `version` plus its five keys, `.sortedKeys`; decodes any v1 file and ignores the other keys; version outside `1...currentVersion` throws.
- `PairingStateStore` protocol (load/save, the `AppStateStore` contract), `InMemoryPairingStateStore`, `FilePairingStateStore(url:clock:)` on `AtomicJSONFile` with `FileAppStateStore`'s policy word for word (`AppState.swift:246-290`): newer version throws `AppStateError.newerVersion` on load and save and is never moved or overwritten; undecodable is quarantined and loads as nil; unreadable throws.
- `AppState` (stays the demo's state, in AppSupport like the other demo helpers) replaces its five pairing fields with `public var pairing: PairingState`, decoded from the same container (`PairingState(from: decoder)`) and encoded flat with the same keys. The demo's `app-state.json` is byte-identical before and after. Its demo fields (`incoming`, `memberLastHeard`, `sendReadReceipts`, `fieldTestMode`, `locationPreference`, `displayName`, `simulated`) and their logic and tests stay.
- Migration: none needed on disk. festy (`FileAppStateStore` on `appStateURL` today) switches to `FilePairingStateStore` on the same URL and reads its existing file. A lean file written by 0.4.0 still loads in a 0.3.0 build (every non-version key is `decodeIfPresent` there, `AppState.swift:139-166`), so a downgrade loses nothing festy stored.
- Demo bridge: the demo gives `MeshClient` a `DemoPairingStore` (App/Model) whose `save` sets `appState.pairing` and calls the demo's existing `persistState()`, so one writer owns the demo's file. festy uses `FilePairingStateStore` directly.

Rejected: (a) a second demo file (`demo-state.json`) with a copy-once migration: a crash window and a migration step for no gain; (b) two independent types with duplicated pairing keys: two decoders that can drift; (c) the client not persisting at all: every host would re-implement "save after the first handshake, clear on unpair".

## 4. NodeDiscovery and BLENodeDiscovery into MeshKit (#12 + #24, R8, R11)

- `Sources/MeshKit/AppSupport/NodeDiscovery.swift` (step 0, orchestrator): `public struct DiscoveredNode` and `public protocol NodeDiscovery: AnyObject, Sendable` with today's seven requirements and the two defaults, same names and semantics (`App/Model/NodeDiscovery.swift:4-38`). Same shape keeps the demo port mechanical and lets festy's own copy shadow it until festy's 0.4.0 phase.
- `Sources/MeshKit/AppSupport/BLENodeDiscovery.swift`: `public final class BLENodeDiscovery: NodeDiscovery`, `public init(central: any BLECentral)`, `public static func shared(restoreIdentifier: String) -> BLENodeDiscovery` (process-wide, lock-protected cache keyed by identifier, builds `CoreBluetoothCentral(restoreIdentifier:)` once; an internal `shared(restoreIdentifier:make:)` lets tests use `FakeBLECentral`, so no test touches CoreBluetooth). Transports are plain `BLETransport` (first pairing `BLETransportConfig()`, reconnect `connectTimeoutMs: nil`); `restoredTransport(matching:)` is `await BLETransport.restored(central:)` plus the id match. Rejected: doc-only "create once" (festy already makes one per crew entry, note #24). <!-- check-secrets: allow (file paths, not a key) -->
- `ProbingTransport` (`App/Model/NodeDiscovery.swift:41-67`) is deleted with the App file in step 5; the client reads `Session`'s last connect error instead [2A-dep D1]. Rejected: moving the wrapper (decision 3 of `fable40-p2.md`).

## 5. `BLETransport.restored(central:) async` (#19)

In the `BLETransport` restore extension only (`BLETransport.swift:671-688`): `public static func restored(central:config:clock:waitMs: Int64 = 5_000) async -> BLETransport?` waits for the first `stateUpdates()` element other than `.unknown` or `waitMs` on `clock` (whichever first; cancellation returns promptly), then returns a transport for `restoredPeripheralIDs.first` or nil, as the demo's task group does today (`App/Model/NodeDiscovery.swift:111-132`). The sync form is removed (festy's only caller is its own `NodeDiscovery` copy) and so is `#if os(iOS)`: the protocol property exists on every platform and is empty on macOS, so the tests run in `swift test`. Rejected: keeping both forms (an async overload silently changes festy's call), or keeping `#if os(iOS)` (untestable).

## 6. Scripted world in MeshKit/Simulation (#10, R12)

`Sources/MeshKit/Simulation/SimulatedWorld.swift`: `public final class SimulatedWorld: NodeDiscovery, @unchecked Sendable`, `public struct Entry { id, name, rssi, node: SimulatedNode }`, `init(entries:clock:scanIntervalMs: Int64 = 2_000)`, `entries`, `entry(_:)`, `setFriends(_:)` (every entry's node), and the protocol: `scan()` yields every entry each interval with the demo's small RSSI wobble, sleeping on `clock` (not `Task.sleep`, so `ManualClock` drives it); `transport(for:crew:firstPairing:)` sets the node's crew and returns that entry's `SimulatedLink` transport (one per pairing, R12, `SimulatedLink.swift:1-36` unchanged); `crewChanged` forwards; `restoredTransport` nil; `waitUntilReady`, `release` no-ops; `bluetoothStates` nil. The demo's three nodes, friends Ari/Bo/Cy and the `factory`/`configured`/`othercrew` mapping (`App/Debug/SimulatedWorld.swift:20-58`) stay in the demo as a factory; festy's `MockMeshWorld` can become a one-entry world in its phase. Rejected: moving the demo's scenarios too (demo content, not a helper). Depends on 2D's `Friend.positionTimeMs` only in that friends may carry it.

## 7. MeshClientRig (R14), the first step

`Tests/MeshKitTests/MeshClient/MeshClientRig.swift`: `ManualClock`, one or more `SimulatedNode`s with friends, a `SimulatedLink` each, a temp directory with `FileDeliveryStore` URLs per key id and a `FileNodeMarkStore`, `InMemoryPairingStateStore`, the fixed `SimRig.crewKey`, and a test `RigDiscovery: NodeDiscovery` that records `transport(for:)`, `release` and `crewChanged` calls and can script `restoredTransport` (return one, return nil, or suspend until released). Two builders: `primitives()` wires Session + engine + executor by hand exactly as `docs/festy-integration.md` "Subscribe, then start" says; `client()` builds a `MeshClient` on the same pieces through the internal `makeSession` (heartbeat 0, scripted ids and random, as `SimRig` does). Collectors reuse `SessionCollector` and `eventually`. <!-- check-secrets: allow (file paths, not a key) -->

Rig tests first (`MeshClientRigTests.swift`, primitives only, green on day one): handshake and first state are not missed; a friend text reaches `handleInbound` and comes out as an incoming record [2A-dep D2]; a phone text ends `delivered` with `autoReceipts`; leaving the crew (stop engine, then delete the file) with a friend text in flight never recreates the file [2A-dep D6]; re-pairing the same node through `SimulatedLink` handshakes again (FR2).

## 8. Tests first, per behaviour

Each test is written and seen failing (or, for pins of existing behaviour, green against today's code) before the change.

MeshClient (`Tests/MeshKitTests/MeshClient/MeshClientPairingTests.swift`, `MeshClientCrewTests.swift`, `MeshClientLifecycleTests.swift`):
1. `events()` opens with `.snapshot`; after `pair`, `.link(.connecting(firstPairing: true))`, `.session(.handshakeComplete)`, `.link(.ready)` arrive in order.
2. The first handshake saves id, name and node number; nothing is saved before it.
3. A refused pairing (`node.setPairingSucceeds(false)`): `.pairingFailed` with the session's error and its code, context stopped, `release` called, nothing saved [2A-dep D1]. A handshake timeout: `handshakeTimedOut`, code `pairing.handshake_timeout`. No transport: `nodeNotFound`.
4. R5: a friend position packet gives `.session(.nodeUpdated)` then `.session(.position)`; when the `.position` event is read, `nodes()` already holds that position.
5. `setCrew` on a ready session: `crewMatchHolds()` becomes non-nil, the guard runs, a friend text arrives as `.delivery`; `send(text:)` works.
6. Crew switch with a friend text in flight: old file gone and not recreated, mirror saved, the new engine starts with the stored sends-reads and retry limits, no `.delivery` from the old engine after the switch.
7. `setCrew(nil)`: engine and guard stopped, file removed, `crewMatchHolds()` nil, `crewChanged(nil)` called.
8. `start` with a saved node: restored transport used when the discovery returns one (`transport(for:)` not called), else `firstPairing: false`.
9. `stop()` while `restoredTransport` is suspended: after release, no Session connects (the node's transport never connected), and `pair` afterwards is a no-op.
10. A store whose load throws `newerVersion`: `.storageFailed(.appState, .load, ...)`, the client runs, `save` is never called.
11. `reconnect()` keeps the transport (`transport(for:)` not called again) and reaches ready with a second handshake.
12. After `unpair`, events of the old session (a dropped link, a friend text) are not forwarded; `.link(.notPaired)`; the crew mirror stays.
13. Without a crew: `send` throws `.noCrew`, `announce` is `.notReady`; after `stop`, `send` throws `.stopped`.
14. `outbound()` while unpaired returns the saved queue of the current crew from its file [2A-dep D7].
15. `MeshClientLink.derive` table: every `SessionState` with and without a lost link.

Pairing state (`Tests/MeshKitTests/AppSupport/PairingStateTests.swift`, fixture as a Swift string literal in `PairingStateFixtures.swift`; the test target has no resources and `Package.swift` is not 2B's): the fixture is today's full `app-state.json`, produced by today's encoder with fake values (no key, no PIN). (a) `FilePairingStateStore` loads its five fields; (b) the new `AppState` decodes it to the same values as today's and re-encodes it byte-identical (written and green before the change); (c) a lean save writes `version` plus five keys only, and `AppState` decodes that file with demo defaults; (d) newer version: load and save throw, file bytes unchanged; undecodable: quarantined, nil; unreadable: throws; `{"version":1}` loads empty.

BLE (`Tests/MeshKitTests/BLE/BLETransportRestoreTests.swift`, `Tests/MeshKitTests/AppSupport/BLENodeDiscoveryTests.swift`): `restored` returns the restored id's transport once the fake leaves `.unknown`; returns nil after `waitMs` on `ManualClock` with no id; cancellation returns at once. Discovery: scan maps advertisements; first pairing bounded, reconnect unbounded (by behaviour on the fake or an internal accessor); bad id nil; `restoredTransport(matching:)` nil for another id; `shared(restoreIdentifier:make:)` builds one central per identifier.

World (`Tests/MeshKitTests/Simulation/SimulatedWorldTests.swift`): scan yields every entry per interval on `ManualClock`; `transport(for:)` sets the crew and a Session handshakes over it; unknown id nil; a second pairing retires the first transport; `crewChanged` reaches the node; a refused-pairing entry fails connect.

## 9. Dependencies on 2A (hub: check each against 2A's merged code)

- **D1** `Session` keeps the last connect `Error` (2A-pos, R8). Assumed `public func lastConnectError() -> (any Error)?`, set in the connect `catch` before `endOfLink()` emits `.waitingToReconnect` (`Session.swift:598-604, 636`), cleared on a successful connect, still readable after `stop()`. **2A follow-up 1** if the shape or this order differs.
- **D2** `DeliveryUpdate` with one `.record` case and the payload enum in `OutboundMessage` (2A-del). The client forwards updates unchanged; tests match the new case; `send(text:)` and `outbound()` mirror the merged signatures (if 2A folds `outbound()`/`outboundEvents()` into one, the client has one).
- **D3** The event `send` signature as merged (2A may take the payload enum).
- **D4** `AnnounceResult.cancelled` (additive); passed through.
- **D5** `NodePosition` origin and async `positions(replayCurrent:)` (2A-pos). R5 assumes `SessionEvent.position` stays and still follows its `.nodeUpdated`/`.nodesReloaded`. **2A follow-up 2** if a replayed or `nodeInfo`-origin position is now emitted on `sessionEvents()` without that node event before it.
- **D6** R1: `handleInbound` drops packets after `stop()` (2A-del). The crew-switch tests rely on it.
- **D7** `DeliverySnapshot` version 4 (2A-del): the unpaired `outbound()` reads `FileDeliveryStore.load()` and its record list as merged.
- 2D (merged before 2B): `FileDeliveryStore` API unchanged; `Friend.positionTimeMs` optional.
- **Checked 2026-10-16 by the hub on `bd85956` (2A merged): D1 to D7 hold, no 2A follow-ups.** D1 set in the connect catch before `.waitingToReconnect`, cleared on a successful connect, kept after `stop()`; D2 `DeliveryUpdate.record(DeliveryRecord)` + `MessagePayload`, `outbound()`/`outboundEvents()` stay separate; D3 `send(event kind:ref:code:etaMin:sentAtMs:)` unchanged; D4 `.cancelled`; D5 position still emitted after `.nodeUpdated`; D6 inbound dropped after stop; D7 `currentVersion = 4`. 2D merged at `5bc4548`.

## 10. Implementer split and files

Build folders `.build-impl-1` to `.build-impl-3`; at most three at once; no two on one file. Implementers Opus high (plan section 4), `meshkit-implementer`. Command for each: `swift test --scratch-path .build-impl-N -Xswiftc -warnings-as-errors` (filtered while iterating, whole package before reporting). The orchestrator runs `tools/check.sh` (incl. the iOS build) after each round.

**Step 0, orchestrator** (shared declarations, project `CLAUDE.md`): new `Sources/MeshKit/AppSupport/NodeDiscovery.swift` (section 4, verbatim shape, public) and new `Sources/MeshKit/AppSupport/PairingStateStore.swift` (`PairingStateStore` protocol, `InMemoryPairingStateStore`; the `PairingState` struct itself, without `Codable`, which I-2 adds in an extension). Gate, commit on the branch. The demo's own `NodeDiscovery`/`DiscoveredNode` shadow MeshKit's inside the App module until step 5.

**Round 1, in parallel:**
- **I-1 rig + MeshClient** (`.build-impl-1`): new `Tests/MeshKitTests/MeshClient/MeshClientRig.swift`, `MeshClientRigTests.swift`, `MeshClientPairingTests.swift`, `MeshClientCrewTests.swift`, `MeshClientLifecycleTests.swift`; new `Sources/MeshKit/AppSupport/MeshClient.swift`, `MeshClientTypes.swift`. Rig and rig tests first, then client tests, then the client. Done: tests 1 to 15 and the rig tests pass; whole package green, zero warnings; no edit outside the list (`git status`). <!-- check-secrets: allow (file paths, not a key) -->
- **I-2 lean pairing state** (`.build-impl-2`): new `Sources/MeshKit/AppSupport/PairingState.swift` (`Codable` extension, `FilePairingStateStore`), `Sources/MeshKit/AppSupport/AppState.swift` (embed `pairing`; keep get/set forwarding properties for the five old names so the App compiles until step 5; the init takes `pairing:`), `Tests/MeshKitTests/AppSupport/PairingStateTests.swift`, `PairingStateFixtures.swift`, `AppStateTests.swift` (init call sites only). Done: (a) to (d) pass, every existing AppState and AtomicJSONFile test unchanged and green, fixture holds no secret (the gate's scan passes).
- **I-3 discovery move + restored async** (`.build-impl-3`): new `Sources/MeshKit/AppSupport/BLENodeDiscovery.swift`; `Sources/MeshKit/Transport/BLE/BLETransport.swift` (restore extension only); `Tests/MeshKitTests/BLE/FakeBLE.swift` (settable `restoredPeripheralIDs` only); new `Tests/MeshKitTests/BLE/BLETransportRestoreTests.swift`, `Tests/MeshKitTests/AppSupport/BLENodeDiscoveryTests.swift`; `App/Model/NodeDiscovery.swift` (the restore wait becomes `await BLETransport.restored(central:)`, nothing else). Done: BLE tests pass, all existing BLE tests green, no CoreBluetooth in any test.

**Round 2, first free slot:** **I-4 scripted world**: new `Sources/MeshKit/Simulation/SimulatedWorld.swift`, `Tests/MeshKitTests/Simulation/SimulatedWorldTests.swift`. Done: world tests pass; `SimulatedLink`, `SimulatedNode*` untouched.

**Round 3:** **I-5 demo port** (`.build-impl-1`, Opus high), after rounds 1 and 2 are gated and committed: `App/Model/*.swift`, `App/Debug/*.swift`, `App/MeshKitDemoApp.swift`, `App/Platform/AppStorage.swift`, `Sources/MeshKit/AppSupport/AppState.swift` (remove the forwarding properties only), `Tests/MeshKitTests/AppSupport/AppStateTests.swift` (follow that removal). `MeshRuntime` keeps the model, wording, PINs, setup, governor, field test, location and logging and drives a `MeshClient`; new `App/Model/DemoPairingStore.swift`; `BLENodeDiscovery.shared(restoreIdentifier: "com.natanzaman.meshkitdemo.central")`; `App/Debug/SimulatedWorld.swift` becomes a factory returning MeshKit's `SimulatedWorld` (renamed type, for example `DemoWorld`). Deleted: `App/Model/NodeDiscovery.swift` (protocol, `ProbingTransport`, `BLENodeDiscovery`), `RuntimeContext`'s session/engine/executor plumbing, `startContext`/`attachCrew`/`startEngine`/`detachCrew`/`stopContext`/`spawn`/`resumePairing`/`failPairing`/`pairingFailureCode`/`refreshNodes`, `loadStoredQueue`, the delivery-file removal in `adopt`/`leaveCrew`/`loadInvite`. Done: the gate passes (iOS build), `grep -rn "ProbingTransport\|refetch:" App Sources` is empty, `xcodegen generate` was rerun, a simulated run (`-SimulatedNode -SimScenario configured -SimAutoScript 1`, no SOS, no invite or PIN on screen) is logged as run or UNVERIFIED. <!-- check-secrets: allow (file paths, not a key) -->

**Orchestrator after round 3:** `docs/festy-integration.md` (a MeshClient section; 2B items in "0.4.0 breaking changes": `PairingState` replaces festy's use of `AppState`, `restored` is async, MeshKit's `NodeDiscovery`/`BLENodeDiscovery`/`SimulatedWorld` replace festy's copies), `CLAUDE.md` layout lines (AppSupport, Simulation), `docs/testing-map.md`, `decisions.md` (F40 entries for sections 2.6, 3, 4, 5). Exit review in chat 2: `meshkit-code-reviewer`, Opus high, over the 2B diff; fix re-check (Opus medium) for any pairing-state (data-loss) fix.

## 11. Risks

- 2A's merged shapes differ from D1 to D7: client signatures follow 2A; D1 and D5 ordering are behaviour, hence follow-ups.
- Name shadowing in the App during rounds 1 and 2 (`NodeDiscovery`, `DiscoveredNode`, later `SimulatedWorld`): Swift prefers the App module's own declarations, so it compiles; the round gates include the iOS build to prove it. Step 5 removes the duplicates.
- Pairing-file data loss if the flat encoding drifts: fixture tests (b) and (c), written first; exit review checks them.
- Behaviour drift in the port (link phases, first-pairing failure, crew switch order): each rule moved into the client has a test copied from today's code path, cited by line in sections 2.2 and 2.3.
- Real Bluetooth restore (`restored async`, `shared`) stays UNVERIFIED on a device: tests use `FakeBLECentral` only.

## 12. Open questions for Natan (recommendation first)

1. **Location selector:** keep it out of `MeshClient` (host builds it from `currentSession()`). Why: festy has its own location policy and never uses the selector; owning it would add platform code to the client. Alternative: the client owns one selector per pairing.
2. **Demo state file:** one file, `AppState` embedding `PairingState` with the same keys. Why: nothing on disk changes for either app, so there is no migration to get wrong. Alternative: a separate demo file with a one-time copy.
3. **`restored(central:)`:** replace the sync form with the async one. Why: festy's only caller is the copy it deletes in its 0.4.0 phase; one form avoids silent overload changes. Alternative: keep both.
4. **Crew-switch file removal in MeshKit:** the client removes the old crew's delivery file on a crew switch, as both apps do by hand today. Why: one tested place for an ordering bug (R1). Alternative: the host removes it after `setCrew` returns.

### Natan's answers (2026-10-16, word for word)
- 1: "wha tis the "meshclient" that the host builds it own of? what is the "loctaion selector"?" (asked what the terms mean; hub explained; recommendation stands until Natan confirms).
- 2: "okay" (one file, `AppState` embeds `PairingState` under the same keys).
- 3: "okay sounds optimal" (replace sync `restored(central:)` with the async form).
- 4: "sounds good" (MeshClient removes the old crew's delivery file on a crew switch).
