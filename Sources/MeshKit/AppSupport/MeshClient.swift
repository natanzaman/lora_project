import Foundation

/// The phone host's facade: owns one pairing (a `Session` and a `NodeConfigExecutor` per paired
/// node, plus a `DeliveryEngine` while a crew is set), restores it at launch and saves it. Hosts
/// (the demo, festy) keep wording, PINs, secrets, airtime policy and location; node setup goes
/// through `currentExecutor()`.
///
/// One client per process, single use: after `stop()` every intent is a no-op or throws
/// `MeshClientError.stopped`. Intents run one at a time (each waits for the one before), except
/// `stop()`, which never waits: a stop during the restore wait at launch must not be held up by it,
/// so every intent re-checks `stopped` after each suspension. A failed first pairing stops its
/// parts at once and finishes (file check, release, events) as an intent; `stop()` waits for that
/// finish, and so for the intents queued before it. It also waits for engine work an intent has
/// begun (a teardown by `unpair`, a `pair` that replaces the node or a crew detach, and an engine
/// start, which stops the engine again when a stop came meanwhile), so no engine of this client
/// still saves its queue after `stop()` returns. A session or connect guard may still be stopping
/// for a moment then; they hold no delivery data.
///
/// Events: `events()` opens with a snapshot, then forwards every event of the current pairing's
/// Session, executor, engine and connect guard (each source in its own order) plus the client's
/// own. Every pairing and every crew attach has a generation; a pump of an older one drops what it
/// reads, so nothing of an old pairing reaches the host after `unpair`, a failed pairing or a crew
/// switch.
public actor MeshClient {
    /// Everything built for one paired node. Only ever touched on the actor.
    private final class Context {
        let generation: Int
        let nodeID: String
        let name: String?
        let session: Session
        let executor: NodeConfigExecutor
        /// nil while no crew is set (Draft 10: no key held): nothing seals envelopes without it.
        var engine: DeliveryEngine?
        /// Bumped by every attach and detach: the crew pumps of an older one drop what they read.
        /// Draft 10 mode does not bump it at a crew switch: the engine and its one update pump stay.
        var crewGeneration = 0
        /// Bumped by every engine attach and detach (not by a Draft 10 crew switch): the inbound
        /// pipe lives as long as its engine. Equal to `crewGeneration` in legacy mode.
        var engineGeneration = 0
        /// Draft 10: the connect guard's pump, and the own key it was started with.
        var guardTasks: [Task<Void, Never>] = []
        var guardKey: CrewKey?
        var guardGeneration = 0
        var tasks: [Task<Void, Never>] = []
        var crewTasks: [Task<Void, Never>] = []
        /// Draft 10: the inbound pipe, which outlives a crew switch.
        var engineTasks: [Task<Void, Never>] = []
        var sessionState: SessionState = .stopped
        /// From `pair` until the first handshake: a failed first connect ends the pairing instead of
        /// retrying in the background.
        var firstHandshakePending: Bool
        var handshakeTimedOut = false
        /// Since when a link that was up has been down (P3-15); cleared when the node is ready again.
        var linkDownSinceMs: Int64?
        var lastReconnectAttempt = 1
        var myNode: MyNodeSummary?
        /// Kept from `.nodeUpdated` and `.nodesReloaded`, which the session sends before every
        /// `.position` (R5): no `session.nodes()` call per position.
        var nodes: [UInt32: MeshNode] = [:]

        init(
            generation: Int, nodeID: String, name: String?, session: Session, executor: NodeConfigExecutor,
            firstHandshakePending: Bool
        ) {
            self.generation = generation
            self.nodeID = nodeID
            self.name = name
            self.session = session
            self.executor = executor
            self.firstHandshakePending = firstHandshakePending
        }
    }

    private let discovery: any NodeDiscovery
    private let storage: MeshClientStorage
    private let clock: any MeshClock
    private let config: MeshClientConfig
    private let makeSession: @Sendable (MeshTransport) -> Session
    /// Each engine's store for its crew's delivery file.
    private let makeDeliveryStore: @Sendable (URL) -> any DeliveryStore

    private var started = false
    private var stopped = false
    private var pairing = PairingState()
    /// False when the stored pairing could not be read or is from a newer app: never save over it.
    private var pairingWritable = true
    private var crew: CrewInvite?
    /// Draft 10 mode (`start(crew:keyring:registry:)`, decisions 1a and 3a): the client owns the
    /// keyring and node registry, and the engine is the keyed one. False is Draft 9 legacy mode.
    private var keyringMode = false
    private var keyring = Keyring(ownUid: "")
    private var registry = NodeRegistry()
    /// The keys friends' keys replaced, as this client made the replacements (the keyring reports
    /// only their ids), by uid bytes, oldest first: what `keyringArchive()` stores.
    private var replacedLog: [Data: [CrewKey]] = [:]
    /// Bumped by exactly one by every `setCrew` that changes the crew or its mirror (this includes
    /// `setCrew(nil)` when only the saved pairing names a crew: key lost, no engine), and by the
    /// start when the invite sets a crew. Every bump sends a `.pairingChanged` (at the start also
    /// when the saved mirror already names the crew). Never reset (not by `stop()` either). Stamps
    /// every `.pairingChanged`, and the `.delivery`/`.connectGuard` events of the engine and guard made
    /// in it, so a host can switch at its place in the stream and drop an older crew's events,
    /// even when the switch came back to it.
    public private(set) var crewEpoch = 0
    private var crewKeyLost = false
    /// Applied to every engine this client makes.
    private var sendsReads = true
    private var retryLimits = DeliveryRetryLimits()
    /// Applied to every engine this client makes (spec 11, Draft 10 "Receipt suppression"); nil never suppresses.
    private var receiptSuppression: (@Sendable (_ holderUid: String, _ ofUid: String) -> Bool)?

    private var context: Context?
    private var nextGeneration = 0
    private var link: MeshClientLink = .notPaired

    private var subscribers: [Int: AsyncStream<MeshClientEvent>.Continuation] = [:]
    private var nextSubscriberId = 0
    private var intentTail: Task<Void, Never>?
    /// The last failed pairing's teardown, queued as an intent: `stop()` waits for it.
    private var teardownTail: Task<Void, Never>?
    /// Engine work an intent is running that can save a delivery queue (`unpairNow`'s `stopContext`,
    /// `setCrewNow`'s `detachCrew`, `startEngine`), each a task that ends when the work has:
    /// `stop()` waits for them, not for the intent.
    private var inFlight: [Int: Task<Void, Never>] = [:]
    private var inFlightEnds: [Int: AsyncStream<Void>.Continuation] = [:]
    private var nextInFlightId = 0
    /// Counts crew switches, so a failed pairing's teardown can tell that one ran before it.
    private var crewSwitches = 0
    /// Saves run one after another, so an older pairing can never land after a newer one.
    private var saveTail: Task<Void, Never>?

    public init(
        discovery: any NodeDiscovery, storage: MeshClientStorage, clock: any MeshClock = SystemClock(),
        config: MeshClientConfig = MeshClientConfig()
    ) {
        let sessionConfig = Self.forcingReconnect(config).session
        self.init(
            discovery: discovery, storage: storage, clock: clock, config: config,
            makeSession: { Session(transport: $0, clock: clock, config: sessionConfig, setsRadioClock: true) })
    }

    /// Tests build their sessions themselves (scripted ids and jitter, no heartbeat), and may wrap
    /// the engines' file stores (to hold a save open).
    init(
        discovery: any NodeDiscovery, storage: MeshClientStorage, clock: any MeshClock, config: MeshClientConfig,
        makeSession: @escaping @Sendable (MeshTransport) -> Session,
        makeDeliveryStore: (@Sendable (URL) -> any DeliveryStore)? = nil
    ) {
        self.discovery = discovery
        self.storage = storage
        self.clock = clock
        self.config = Self.forcingReconnect(config)
        self.makeSession = makeSession
        self.makeDeliveryStore = makeDeliveryStore ?? { FileDeliveryStore(url: $0, clock: clock) }
    }

    /// A first pairing fails on `.waitingToReconnect` and a lost link reconnects on its own; a
    /// session that ends in `.stopped` instead would leave the link stuck at connecting.
    private static func forcingReconnect(_ config: MeshClientConfig) -> MeshClientConfig {
        var config = config
        config.session.autoReconnect = true
        return config
    }

    // MARK: Lifecycle

    /// Loads the pairing, reconciles it with `crew` (the host's invite from `AppSecrets`), then
    /// resumes the saved node, if any. Once only. `pair`, `setCrew` and `unpair` calls before
    /// `start()` are ignored (no event, nothing saved); pass the latest invite here.
    public func start(crew: CrewInvite?) async {
        await serially { await $0.startNow(crew: crew, keys: nil) }
    }

    /// Draft 10 start (decisions 1a and 3a): as `start(crew:)`, and the client holds `keyring` and
    /// `registry` (the host persists them; `keyringArchive()` and `KeyringArchive` are the format).
    /// The invite is the truth for the crew: the keyring's crew keys are replaced by the invite's.
    /// A crew key the keyring refuses (the same bytes held as a personal key) counts as a lost
    /// crew key. `replacedKeys`: the keys friends' keys replaced (`KeyringArchive.Restored`).
    /// Emits `.keysChanged` once. The engine exists whenever any key is held.
    public func start(
        crew: CrewInvite?, keyring: Keyring, registry: NodeRegistry = NodeRegistry(),
        replacedKeys: [String: [CrewKey]] = [:]
    ) async {
        await serially {
            await $0.startNow(crew: crew, keys: StartKeys(keyring: keyring, registry: registry, replaced: replacedKeys))
        }
    }

    /// Draft 10 keys handed to `start`.
    struct StartKeys: Sendable {
        var keyring: Keyring
        var registry: NodeRegistry
        var replaced: [String: [CrewKey]]
    }

    /// Stops the pairing (engine, guard, session) without forgetting it, then finishes every
    /// `events()` stream. Not restartable.
    public func stop() async {
        guard !stopped else { return }
        stopped = true
        crew = nil
        if let ctx = context {
            context = nil
            await stopContext(ctx)
        }
        // An intent's engine work: an engine may still be saving its queue.
        while let work = inFlight.values.first { await work.value }
        // A failed pairing is out of `context` but its session may still run until its teardown.
        await teardownTail?.value
        await saveTail?.value
        setLink(.notPaired)
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    // MARK: Pairing

    /// Pairs with `nodeID`; a current node is unpaired first. Saved only after the first handshake.
    /// Ignored before `start()` (no event).
    public func pair(nodeID: String, name: String?) async {
        await serially { await $0.pairNow(nodeID: nodeID, name: name) }
    }

    /// Stops the pairing and forgets the node; the crew stays. Ignored before `start()` (no event).
    public func unpair() async {
        await serially { await $0.unpairNow() }
    }

    /// Drops the link and connects again on the same Session, for a fresh handshake. Not a new
    /// Session: a transport has one reader of its events, and the old session's is still on it.
    public func reconnect() async {
        await serially { await $0.reconnectNow() }
    }

    // MARK: Crew

    /// The crew changed (created, joined, left). The link stays up (decisions N22): the old crew's
    /// engine and guard come off the live session, its delivery file goes once the engine has
    /// saved, and the new crew's go on. The host asks about unfinished texts before calling this.
    /// Ignored before `start()` (no event, `crewEpoch` unchanged): pass the latest invite to
    /// `start(crew:)` instead.
    ///
    /// Returns `crewEpoch` after the call: one higher when it changed anything (unless stopped meanwhile), and the engine and
    /// guard it attaches carry that value; the current one when nothing changed, or the client is
    /// stopped or not started. A host does not need it for the crew rule on `MeshClientEvent`:
    /// the switch's `.pairingChanged`, stamped with the same value, comes in the stream before any
    /// event of the new crew (which may come before this returns). Clear the old crew's data
    /// there (`CrewEpochGate`), not after this returns.
    @discardableResult
    public func setCrew(_ invite: CrewInvite?) async -> Int {
        await serially(returning: { await $0.setCrewNow(invite) })
    }

    // MARK: Keys (Draft 10)

    /// Sets the client's own person and personal key (spec 2, 16.1). The uid of a client started
    /// with `Keyring(ownUid:)` is already known: then only the key is set. Another uid is taken
    /// only while no friend's key is held (a new account starts from a new keyring). A key already
    /// held is never replaced: rotating the own key is out of this phase (`ownKeyAlreadySet`).
    /// Throws `MeshClientKeyError.unavailable` outside Draft 10 mode, `KeyringError` for a refusal;
    /// a refusal changes nothing.
    public func setOwnIdentity(uid: String, personalKey: CrewKey) async throws {
        try await changeKeys { ring, _, log in
            if Array(uid.utf8) == Array(ring.ownUid.utf8) {
                if let held = ring.ownKey, held != personalKey { throw MeshClientKeyError.ownKeyAlreadySet }
                try ring.setOwnKey(personalKey)
                return
            }
            guard ring.ownKey == nil else { throw MeshClientKeyError.ownKeyAlreadySet }
            guard ring.personalKeys.isEmpty else { throw MeshClientKeyError.ownUidLocked }
            var fresh = Keyring(ownUid: uid)
            for key in ring.crewKeys { try fresh.addCrewKey(key) }
            try fresh.setOwnKey(personalKey)
            ring = fresh
            log = [:]
        }
    }

    /// A scanned friend invite (spec 16.1): stored unverified. When a key is held for the uid this
    /// throws `KeyringError.confirmationNeeded(uid:heldKeyId:newKeyId:)`: show both ids, and call
    /// again with `confirmingReplacementOf: heldKeyId` once the user agrees.
    public func addScannedFriend(_ invite: FriendInvite, confirmingReplacementOf heldKeyId: UInt32? = nil) async throws {
        try await changeKeys { ring, _, log in
            let before = ring.personalKey(of: invite.uid)
            try ring.addScannedFriend(invite, confirmingReplacementOf: heldKeyId)
            Self.noteReplacement(&log, uid: invite.uid, before: before, ring: ring)
        }
    }

    /// A key received through the host: it replaces the one held for `uid` and is verified.
    public func setFriendKeyFromHost(uid: String, key: CrewKey) async throws {
        try await changeKeys { ring, _, log in
            let before = ring.personalKey(of: uid)
            try ring.setFriendKeyFromHost(uid: uid, key: key)
            Self.noteReplacement(&log, uid: uid, before: before, ring: ring)
        }
    }

    /// The host confirmed that the key with `keyId` is `uid`'s current key.
    public func hostConfirms(uid: String, keyId: UInt32) async throws {
        try await changeKeys { ring, _, _ in try ring.hostConfirms(uid: uid, keyId: keyId) }
    }

    /// The host refused the key with `keyId` for `uid`: it is dropped.
    public func hostRefuses(uid: String, keyId: UInt32) async throws {
        try await changeKeys { ring, _, _ in try ring.hostRefuses(uid: uid, keyId: keyId) }
    }

    /// Forgets `uid`'s key (the host no longer lists the friend).
    public func removeFriend(uid: String) async throws {
        try await changeKeys { ring, _, _ in ring.removeFriend(uid: uid) }
    }

    /// Replaces the node registry (spec 16.3) as a whole; only the host sets it, no mesh message does.
    public func setRegistry(_ bindings: [NodeBinding]) async throws {
        try await changeKeys { _, registry, _ in registry = NodeRegistry(bindings: bindings) }
    }

    /// The keys as they are now (an empty keyring outside Draft 10 mode).
    public func keyringSnapshot() -> Keyring { keyring }

    /// Ids and flags only.
    public func keyringSummary() -> KeyringSummary { KeyringSummary(keyring) }

    /// What the host stores (decision 3a), with the replaced keys this client logged. Store it after
    /// every `.keysChanged`.
    public func keyringArchive() -> KeyringArchive {
        var replaced: [String: [CrewKey]] = [:]
        for (uid, keys) in replacedLog { replaced[String(decoding: uid, as: UTF8.self)] = keys }
        return KeyringArchive(keyring: keyring, replacedKeys: replaced)
    }

    // MARK: Messaging

    /// Throws `MeshClientError.noCrew` without an engine; the engine's errors pass through (Draft 10:
    /// `noCrewKey`, `ambiguousCrew`, then `noPersonalKey`, in the engine's order). In Draft 10 mode this
    /// is the text for the sole crew; `send(text:replyTo:crew:)` names the crew.
    /// `noCrew` is also thrown for a moment while `setCrew` switches crews (the old engine is
    /// stopping, the new one not yet attached) and after a failed pairing until its teardown
    /// ends. Treat it as "retry", not as a node or crew problem.
    public func send(text: String, replyTo: Receipt? = nil) async throws -> OutboundMessage {
        try await currentEngine().send(text: text, replyTo: replyTo)
    }

    /// A text for the crew with crew key `crew` (Draft 10; `wrongAudience` when that key is not held).
    public func send(text: String, replyTo: Receipt? = nil, crew keyId: UInt32) async throws -> OutboundMessage {
        try await currentEngine().send(text: text, replyTo: replyTo, crew: keyId)
    }

    public func send(
        event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil, sentAtMs: Int64? = nil
    ) async throws -> OutboundMessage {
        try await currentEngine().send(event: kind, ref: ref, code: code, etaMin: etaMin, sentAtMs: sentAtMs)
    }

    /// An event for `audience` (Draft 10, spec 16.2): `.friends` is sealed with the own personal key and
    /// written twice, `.crew(keyId:)` with that crew key. Without the own personal key `.friends` throws
    /// `DeliveryError.noPersonalKey`; nothing is queued.
    public func send(
        event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil,
        sentAtMs: Int64? = nil, audience: DeliveryAudience
    ) async throws -> OutboundMessage {
        try await currentEngine().send(
            event: kind, ref: ref, code: code, etaMin: etaMin, sentAtMs: sentAtMs, audience: audience)
    }

    /// `.notReady` without an engine. Draft 10: sealed with the own personal key (`.gated(.notConfiguredForCrew)`
    /// without one); `RosterAnnouncePolicy.draft10` says when.
    public func announce(uid: String, displayName: String) async -> AnnounceResult {
        guard !stopped, let engine = context?.engine else { return .notReady }
        return await engine.announce(uid: uid, displayName: displayName)
    }

    /// False without an engine (the host must not mark the text read). `crewKeyId` is the crew the
    /// text came in (Draft 10: a read goes out sealed with that crew's key); without it the read follows
    /// the pair's pending entry, else the sole crew key the client holds. Ignored in Draft 9 mode.
    public func markRead(
        fromNode: UInt32, msgId: UInt64, receivedAtMs: Int64, crewKeyId: UInt32? = nil
    ) async -> Bool {
        guard !stopped, let engine = context?.engine else { return false }
        return await engine.markRead(
            fromNode: fromNode, msgId: msgId, receivedAtMs: receivedAtMs, now: clock.nowMs(),
            crewKeyId: keyringMode ? (crewKeyId ?? soleCrewKeyId) : nil)
    }

    /// The only crew key held (Draft 10), where the client knows which crew a read belongs to.
    private var soleCrewKeyId: UInt32? { keyring.crewKeys.count == 1 ? keyring.crewKeys[0].keyId : nil }

    /// Receipt suppression (spec 11, Draft 10; SHOULD): `knows(holderUid, ofUid)` says whether the host
    /// knows that person `holderUid` holds `ofUid`'s personal key. Kept, and applied to the current
    /// engine and every later one. Nil, the default, never suppresses.
    public func setReceiptSuppression(_ knows: (@Sendable (_ holderUid: String, _ ofUid: String) -> Bool)?) async {
        receiptSuppression = knows
        await context?.engine?.setReceiptSuppression(knows)
    }

    /// Kept, and applied to the current engine and every later one.
    public func setSendsReads(_ on: Bool) async {
        sendsReads = on
        await context?.engine?.setSendsReads(on)
    }

    /// Kept, and applied to the current engine and every later one (the host's governor decides).
    public func setRetryLimits(_ limits: DeliveryRetryLimits) async {
        retryLimits = limits
        await context?.engine?.setRetryLimits(limits)
    }

    /// Our text records: the engine's, or while there is none the stored queue of the crew the
    /// pairing names. With no engine (unpaired) it reads the stored file directly; once
    /// `unpair()` has returned the stored queue is final (a read from another task while
    /// `unpair` is still saving can see the previous file).
    public func outbound() async -> [OutboundMessage] {
        if let engine = context?.engine { return await engine.outbound() }
        return await storedQueue().filter { !$0.isEvent }
    }

    /// Our event records, from the same place as `outbound()`.
    public func outboundEvents() async -> [OutboundMessage] {
        if let engine = context?.engine { return await engine.outboundEvents() }
        return await storedQueue().filter(\.isEvent)
    }

    // MARK: Queries

    /// The first element is always `.snapshot`. Open this stream, and seed
    /// `CrewEpochGate(crewKeyId:)` from the stored pairing, BEFORE `start(crew:)`: a crew that
    /// changed while the app was closed is told once, by the start-time reconcile's
    /// `.pairingChanged`, to the subscribers there are then. That event is the only switch point
    /// for it; a snapshot is never a switch, so a host that subscribes after `start` never learns
    /// which crew's data to clear.
    public func events() async -> AsyncStream<MeshClientEvent> {
        let (stream, continuation) = AsyncStream<MeshClientEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation.yield(.snapshot(snapshot()))
        guard !stopped else {
            continuation.finish()
            return stream
        }
        let id = nextSubscriberId
        nextSubscriberId += 1
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    public func snapshot() -> MeshClientSnapshot {
        MeshClientSnapshot(
            pairing: pairing, link: link, sessionState: context?.sessionState, myNode: context?.myNode,
            nodes: nodes(), crewKeyLost: crewKeyLost, crewEpoch: crewEpoch)
    }

    /// The node table kept from the session's node events, sorted by node number.
    public func nodes() -> [MeshNode] {
        (context?.nodes.values).map { $0.sorted { $0.num < $1.num } } ?? []
    }

    /// nil without a crew.
    public func crewMatchHolds() async -> Bool? {
        await context?.session.crewMatchHolds()
    }

    /// For a `LocationSourceSelector`, pings and `positions(replayCurrent:)`. Never start or stop it.
    public func currentSession() -> Session? { context?.session }

    /// For check, apply, SOS, extra-channel removal and marks. Never start or stop its guard.
    public func currentExecutor() -> NodeConfigExecutor? { context?.executor }

    /// Tests: whether the client still holds a crew invite (key material).
    var holdsCrew: Bool { crew != nil }

    /// Tests: whether `stop()` has begun (it sets this before its first suspension).
    var stopBegan: Bool { stopped }

    // MARK: Intents

    /// Runs `body` after every intent before it has finished.
    private func serially(_ body: @escaping @Sendable (MeshClient) async -> Void) async {
        await enqueue(body).value
    }

    /// `serially` with a result, taken inside the intent: a later intent may run before the caller
    /// resumes, so reading actor state after the wait could see its effect.
    private func serially<T: Sendable>(returning body: @escaping @Sendable (MeshClient) async -> T) async -> T {
        let previous = intentTail
        let task = Task { [self] () -> T in
            await previous?.value
            return await body(self)
        }
        intentTail = Task { _ = await task.value }
        return await task.value
    }

    /// Queues `body` behind every intent so far and returns at once; for work the event pumps
    /// start, which must not wait on an intent themselves.
    private func enqueue(_ body: @escaping @Sendable (MeshClient) async -> Void) -> Task<Void, Never> {
        let previous = intentTail
        let task = Task { [self] in
            await previous?.value
            await body(self)
        }
        intentTail = task
        return task
    }

    private func startNow(crew requested: CrewInvite?, keys: StartKeys?) async {
        guard !stopped, !started else { return }
        started = true
        var invite = requested
        if let keys {
            keyringMode = true
            registry = keys.registry
            replacedLog = [:]
            for (uid, list) in keys.replaced { replacedLog[Data(uid.utf8)] = list }
            var ring = keys.keyring
            for key in ring.crewKeys where key != invite?.crewKey { ring.removeCrewKey(key) }
            if let wanted = invite, !ring.crewKeys.contains(wanted.crewKey) {
                do { try ring.addCrewKey(wanted.crewKey) } catch { invite = nil }
            }
            keyring = ring
        }
        do {
            if let stored = try await storage.pairing.load() { pairing = stored }
        } catch {
            // Unreadable, or written by a newer app: run on an empty pairing and leave the file alone.
            pairingWritable = false
            emit(.storageFailed(file: .appState, operation: .load, code: DiagnosticCode(describing: error)))
        }
        guard !stopped else { return }
        reconcileCrew(invite)
        if keyringMode { emit(.keysChanged(KeyringSummary(keyring))) }
        if let id = pairing.pairedPeripheralId {
            await resume(id: id)
        } else {
            setLink(.notPaired, force: true)
        }
    }

    /// The invite is the truth for "which crew"; the pairing only mirrors its name and key id.
    private func reconcileCrew(_ invite: CrewInvite?) {
        let bumped = crew != invite
        if bumped { crewEpoch += 1 }
        crew = invite
        if let invite {
            let keyId = invite.crewKey.keyId
            guard pairing.crewKeyId != keyId || pairing.crewName != invite.crewName else {
                // Every bump has its switch point in the stream; the pairing is unchanged, so no save.
                if bumped { emit(.pairingChanged(pairing, crewEpoch: crewEpoch)) }
                return
            }
            // Another crew's texts and queue must not show up under this one.
            // Draft 10 has one file for every key (the engine drops a crew's data when its key goes), but
            // a Draft 9 file of the departed crew may still be on disk: it goes like in Draft 9.
            if let stale = CrewSwitch.staleKeyId(stored: pairing.crewKeyId, inviteKeyId: keyId) {
                removeDeliveryFile(keyId: stale)
            }
            pairing.crewName = invite.crewName
            pairing.crewKeyId = keyId
            persistPairing()
        } else if pairing.crewKeyId != nil {
            // The mirror stays: the host shows which crew's key is gone.
            crewKeyLost = true
            emit(.crewKeyLost(crewName: pairing.crewName))
        }
    }

    /// After a relaunch by iOS the system may still hold the link: the restored transport adopts it,
    /// and only for the node we paired. Otherwise a background reconnect.
    private func resume(id: String) async {
        setLink(.connecting(firstPairing: false))
        var transport = await discovery.restoredTransport(matching: id)
        guard !stopped else {
            if transport != nil { discovery.release(id: id) }
            return
        }
        if transport == nil {
            transport = discovery.transport(for: id, crew: crew?.crewKey, firstPairing: false)
        }
        guard let transport else {
            // The pairing stays: the node may come back.
            emit(.pairingFailed(MeshPairingFailure(
                nodeID: id, nodeNotFound: true, code: DiagnosticCode("pairing.node_not_found"))))
            setLink(.notPaired)
            return
        }
        await startContext(nodeID: id, name: pairing.pairedNodeName, transport: transport, firstPairing: false)
    }

    private func pairNow(nodeID: String, name: String?) async {
        guard !stopped, started else { return }
        if context != nil { await unpairNow() }
        guard !stopped else { return }
        guard let transport = discovery.transport(for: nodeID, crew: crew?.crewKey, firstPairing: true) else {
            emit(.pairingFailed(MeshPairingFailure(
                nodeID: nodeID, nodeNotFound: true, code: DiagnosticCode("pairing.node_not_found"))))
            setLink(.notPaired)
            return
        }
        await startContext(nodeID: nodeID, name: name, transport: transport, firstPairing: true)
    }

    private func unpairNow() async {
        guard !stopped, started else { return }
        let ctx = context
        context = nil
        // Saved before the teardown suspends: a `stop()` meanwhile then waits for this save.
        var next = pairing
        next.pairedPeripheralId = nil
        next.pairedNodeName = nil
        next.pairedNodeNum = nil
        if next != pairing {
            pairing = next
            persistPairing()
        }
        if let ctx {
            let work = beginInFlight()
            await stopContext(ctx)
            endInFlight(work)
        }
        guard !stopped else { return }
        setLink(.notPaired)
    }

    private func reconnectNow() async {
        guard !stopped, let ctx = context else { return }
        await ctx.session.stop()
        guard context === ctx, !stopped else { return }
        await ctx.session.start()
        // A stop or failed pairing meanwhile already stopped it; this start must not outlive that.
        if context !== ctx { await ctx.session.stop() }
    }

    /// Returns the crew epoch after the switch.
    private func setCrewNow(_ invite: CrewInvite?) async -> Int {
        guard !stopped, started else { return crewEpoch }
        if keyringMode { return await setCrewKeyedNow(invite) }
        let newKeyId = invite?.crewKey.keyId
        if crew == invite, pairing.crewKeyId == newKeyId, pairing.crewName == invite?.crewName { return crewEpoch }
        let oldKeyId = pairing.crewKeyId
        crewSwitches += 1
        // R1 order: the engine saves its queue when it stops, so it stops before its file goes.
        if let ctx = context {
            let work = beginInFlight()
            await detachCrew(ctx)
            endInFlight(work)
        }
        guard !stopped else { return crewEpoch }
        if let oldKeyId, oldKeyId != newKeyId { removeDeliveryFile(keyId: oldKeyId) }
        crew = invite
        crewEpoch += 1
        let epoch = crewEpoch
        crewKeyLost = false
        pairing.crewName = invite?.crewName
        pairing.crewKeyId = newKeyId
        persistPairing()
        guard let ctx = context else { return epoch }
        // The simulated node seals its friends' texts with the new crew from now on.
        discovery.crewChanged(id: ctx.nodeID, crew: invite?.crewKey)
        let engine = await attachCrew(ctx)
        guard context === ctx else { return epoch }
        await startEngine(engine, ctx)
        return epoch
    }

    /// Marks engine work `stop()` waits for, until `endInFlight`. No suspension in between the two
    /// but the work's own: its first steps stay in the caller's turn. Call it with no suspension
    /// since a check that `stop()` has not begun (`!stopped`, or `context === ctx`: `stop()` clears
    /// `context` before its first suspension), so a running `stop()` never misses it.
    private func beginInFlight() -> Int {
        let id = nextInFlightId
        nextInFlightId += 1
        let (done, finish) = AsyncStream<Void>.makeStream()
        inFlightEnds[id] = finish
        inFlight[id] = Task.detached { for await _ in done {} }
        return id
    }

    private func endInFlight(_ id: Int) {
        // Out of the list before its task ends: `stop()` never waits on a finished one again.
        inFlight[id] = nil
        inFlightEnds.removeValue(forKey: id)?.finish()
    }

    // MARK: Context

    /// Today's `startContext`/`attachCrew`/`startEngine` order: Session, executor; subscribe to
    /// everything before anything starts (the first state and the handshake must not be missed);
    /// with a crew the engine, gate, inbound pipe and guard; `session.start()`; `engine.start()`.
    private func startContext(nodeID: String, name: String?, transport: MeshTransport, firstPairing: Bool) async {
        guard !stopped else {
            discovery.release(id: nodeID)
            return
        }
        let session = makeSession(transport)
        let executor = NodeConfigExecutor(session: session, clock: clock, markStore: storage.marks)
        nextGeneration += 1
        let ctx = Context(
            generation: nextGeneration, nodeID: nodeID, name: name, session: session, executor: executor,
            firstHandshakePending: firstPairing)
        context = ctx
        // Sent again even after `resume`'s: hosts read `currentSession()` on this one.
        setLink(.connecting(firstPairing: firstPairing), force: true)

        let sessionEvents = await session.sessionEvents()
        let senderEvents = await session.events()
        let statuses = await executor.statusChanges()
        guard context === ctx else { return }
        let gen = ctx.generation
        ctx.tasks.append(spawn(sessionEvents) { await $0.sessionEvent($1, generation: gen) })
        ctx.tasks.append(spawn(senderEvents) { await $0.forward(.sender($1), generation: gen) })
        ctx.tasks.append(spawn(statuses) { await $0.forward(.nodeConfig($1), generation: gen) })

        let engine: DeliveryEngine?
        if keyringMode {
            // Before the first packet: the keys and the node registry decide what a packet is.
            await session.setReceiveContext(receiveContext())
            engine = wantsKeyedEngine ? await attachKeyedEngine(ctx) : nil
        } else {
            engine = crew == nil ? nil : await attachCrew(ctx)
        }
        guard context === ctx else { return }
        await session.start()
        guard context === ctx else {
            await session.stop()
            return
        }
        await startEngine(engine, ctx)
    }

    /// Gives the context the current crew: the engine (with the stored limits and reads choice), the
    /// gate first (no envelope of this crew may reach a node that is not this crew's, spec 13.5),
    /// the inbound pipe, the engine's updates and the connect guard. Works before the session starts
    /// and on a live one. Returns the engine, to start once the session runs.
    private func attachCrew(_ ctx: Context) async -> DeliveryEngine? {
        guard let crew, ctx.engine == nil else { return nil }
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: crew.crewKey), sender: ctx.session,
            store: makeDeliveryStore(storage.deliveryURL(crew.crewKey.keyId)), clock: clock,
            config: config.delivery)
        nextGeneration += 1
        let crewGen = nextGeneration
        let gen = ctx.generation
        // Taken now, not at emit time: a later switch must not restamp this engine's events.
        let epoch = crewEpoch
        ctx.engine = engine
        ctx.crewGeneration = crewGen
        ctx.engineGeneration = crewGen
        await engine.setRetryLimits(retryLimits)
        await engine.setSendsReads(sendsReads)
        await engine.setReceiptSuppression(receiptSuppression)
        await ctx.session.requireCrew(crew.crewKey)
        let received = await ctx.session.receivedPackets()
        let updates = await engine.updates()
        guard isCurrent(ctx, crewGeneration: crewGen) else { return nil }
        ctx.crewTasks.append(spawn(received) { await $0.inbound($1, generation: gen, engineGeneration: crewGen) })
        ctx.crewTasks.append(spawn(updates) {
            await $0.forward(.delivery($1, crewEpoch: epoch), generation: gen, crewGeneration: crewGen)
        })
        let guardEvents = await ctx.executor.startConnectGuard(crewKey: crew.crewKey)
        guard isCurrent(ctx, crewGeneration: crewGen) else {
            // Stopped meanwhile: the guard started after the stop turned it off.
            await ctx.executor.stopConnectGuard()
            return nil
        }
        ctx.crewTasks.append(spawn(guardEvents) {
            await $0.forward(.connectGuard($1, crewEpoch: epoch), generation: gen, crewGeneration: crewGen)
        })
        return engine
    }

    /// Every caller comes here right after a `context === ctx` check, so a `stop()` that has begun
    /// never misses this work.
    private func startEngine(_ engine: DeliveryEngine?, _ ctx: Context) async {
        guard let engine else { return }
        let work = beginInFlight()
        await engine.start()
        // Stopped or detached meanwhile: that stop may have run before this start (and saved nothing
        // while the store was loading); this one saves.
        if !(context === ctx && ctx.engine === engine) { await engine.stop() }
        endInFlight(work)
    }

    /// Takes the crew off the context: the engine and the guard stop (the engine saves its queue
    /// first) and the session stops acting for a crew. The link is not touched.
    private func detachCrew(_ ctx: Context) async {
        // Out of the context first: `send` must not reach an engine that is stopping.
        let engine = ctx.engine
        ctx.engine = nil
        nextGeneration += 1
        ctx.crewGeneration = nextGeneration
        ctx.engineGeneration = nextGeneration
        for task in ctx.crewTasks { task.cancel() }
        ctx.crewTasks.removeAll()
        await ctx.executor.stopConnectGuard()
        await engine?.stop()
        await ctx.session.requireCrew(nil)
        discovery.crewChanged(id: ctx.nodeID, crew: nil)
    }

    /// Call with `ctx` already out of `context`.
    private func stopContext(_ ctx: Context) async {
        let engine = ctx.engine
        ctx.engine = nil
        await stopParts(ctx, engine: engine)
        discovery.release(id: ctx.nodeID)
    }

    /// Everything of `ctx` but the release: pumps, guard, `engine` (it saves its queue), session.
    private func stopParts(_ ctx: Context, engine: DeliveryEngine?) async {
        for task in ctx.tasks + ctx.crewTasks + ctx.engineTasks + ctx.guardTasks { task.cancel() }
        ctx.tasks.removeAll()
        ctx.crewTasks.removeAll()
        ctx.engineTasks.removeAll()
        ctx.guardTasks.removeAll()
        await ctx.executor.stopConnectGuard()
        await engine?.stop()
        await ctx.session.stop()
    }

    /// A first connect that fails ends the pairing attempt with the reason (wrong PIN, a node used
    /// over USB, out of range); only an established link retries on its own. Nothing was saved.
    ///
    /// Called from the session pump, so it must not suspend: the context goes now and the parts
    /// start stopping at once (a failed Session must not keep retrying behind an intent queue);
    /// the file check, release and events run as an intent, in order with a `setCrew` or `pair`
    /// the host calls meanwhile.
    private func failPairing(_ ctx: Context) {
        context = nil
        // Out of the context before anything suspends: nothing else can stop (and save) this engine.
        let engine = ctx.engine
        ctx.engine = nil
        nextGeneration += 1
        ctx.crewGeneration = nextGeneration
        ctx.engineGeneration = nextGeneration
        // Draft 10 has one delivery file for every key: a failed pairing never drops it.
        let engineKeyId = engine == nil || keyringMode ? nil : crew?.crewKey.keyId
        let switches = crewSwitches
        // The error is read before the Session stops.
        let stopping = Task { [self] () -> Error? in
            let error = await ctx.session.lastConnectError()
            await stopParts(ctx, engine: engine)
            return error
        }
        teardownTail = enqueue {
            await $0.finishFailedPairing(
                ctx, stopping: stopping, engineKeyId: engineKeyId, crewSwitches: switches)
        }
    }

    private func finishFailedPairing(
        _ ctx: Context, stopping: Task<Error?, Never>, engineKeyId: UInt32?, crewSwitches switches: Int
    ) async {
        let error = await stopping.value
        let code: DiagnosticCode
        if let error {
            code = DiagnosticCode(describing: error)
        } else if ctx.handshakeTimedOut {
            code = DiagnosticCode("pairing.handshake_timeout")
        } else {
            code = DiagnosticCode("transport.connect_failed")
        }
        // A `setCrew` queued before this teardown already dropped the old crew's file; the engine's
        // stop just wrote it again (R1). Any switch counts, also one that came back to the same crew.
        if let engineKeyId, engineKeyId != pairing.crewKeyId || switches != crewSwitches {
            removeDeliveryFile(keyId: engineKeyId)
        }
        // A pairing the host started meanwhile is not this one's to report over, nor to release
        // when it is the same node.
        if context?.nodeID != ctx.nodeID { discovery.release(id: ctx.nodeID) }
        guard context == nil, !stopped else { return }
        emit(.pairingFailed(MeshPairingFailure(
            nodeID: ctx.nodeID, error: error, handshakeTimedOut: ctx.handshakeTimedOut, code: code)))
        setLink(.notPaired)
    }

    // MARK: Draft 10 keys inside

    /// Runs `mutate` on copies, on the intent queue, and keeps the result only when it did not throw;
    /// then tells the session, the engine and the guard, and the host (`.keysChanged`).
    private func changeKeys(
        _ mutate: @escaping @Sendable (inout Keyring, inout NodeRegistry, inout [Data: [CrewKey]]) throws -> Void
    ) async throws {
        let outcome: Result<Void, Error> = await serially(returning: { await $0.changeKeysNow(mutate) })
        try outcome.get()
    }

    private func changeKeysNow(
        _ mutate: (inout Keyring, inout NodeRegistry, inout [Data: [CrewKey]]) throws -> Void
    ) async -> Result<Void, Error> {
        guard !stopped else { return .failure(MeshClientError.stopped) }
        guard keyringMode, started else { return .failure(MeshClientKeyError.unavailable) }
        var ring = keyring
        var reg = registry
        var log = replacedLog
        do { try mutate(&ring, &reg, &log) } catch { return .failure(error) }
        keyring = ring
        registry = reg
        replacedLog = log
        await applyKeysToContext()
        if !stopped { emit(.keysChanged(KeyringSummary(keyring))) }
        return .success(())
    }

    /// Mirrors `Keyring`'s own bookkeeping: the key a replacement displaced is remembered.
    private static func noteReplacement(
        _ log: inout [Data: [CrewKey]], uid: String, before: HeldPersonalKey?, ring: Keyring
    ) {
        guard let before, let now = ring.personalKey(of: uid), now.key != before.key else { return }
        var list = log[Data(uid.utf8)] ?? []
        list.removeAll { $0 == now.key }
        if !list.contains(before.key) { list.append(before.key) }
        log[Data(uid.utf8)] = list
    }

    /// The engine exists whenever any key is held (decision 1a).
    private var wantsKeyedEngine: Bool { keyring.ownKey != nil || !keyring.crewKeys.isEmpty }

    /// Spec 13.5: no key is a tool; the own personal key decides the match; crew keys alone never match.
    private var gateIdentity: SendGateIdentity {
        if let own = keyring.ownKey { return .ownPersonal(own) }
        return keyring.crewKeys.isEmpty ? .none : .crewKeysOnly
    }

    /// Personal keys only: a crew key never decrypts a channel layer (spec 16.1, P41).
    private func receiveContext() -> ReceiveContext {
        ReceiveContext(
            keys: keyring.personalKeys.map { ChannelKey(owner: $0.owner, key: $0.key) }, registry: registry,
            ownUid: keyring.ownKey == nil ? nil : keyring.ownUid)
    }

    /// The client's one delivery file (decision 4a). A file the Draft 9 client kept for the pairing's
    /// crew moves there once; the engine re-keys it on load (`legacyCrewKeyId`).
    private func prepareKeyedDeliveryFile() -> URL {
        let url = storage.keyedDeliveryURL
        let manager = FileManager.default
        guard !manager.fileExists(atPath: url.path), let id = pairing.crewKeyId else { return url }
        let old = storage.deliveryURL(id)
        if old != url, manager.fileExists(atPath: old.path) { try? manager.moveItem(at: old, to: url) }
        return url
    }

    private func isCurrent(_ ctx: Context, engineGeneration: Int) -> Bool {
        context === ctx && ctx.engineGeneration == engineGeneration
    }

    /// Draft 10 `attachCrew`: the keyed engine (with the stored limits and reads choice), the gate
    /// first, the inbound pipe, the update pump and the connect guard. Returns the engine, to start
    /// once the session runs.
    private func attachKeyedEngine(_ ctx: Context) async -> DeliveryEngine? {
        guard keyringMode, wantsKeyedEngine, ctx.engine == nil else { return nil }
        let engine = DeliveryEngine(
            keyring: keyring, registry: registry, sender: ctx.session,
            store: makeDeliveryStore(prepareKeyedDeliveryFile()), clock: clock, config: config.delivery,
            legacyCrewKeyId: pairing.crewKeyId, crewEpoch: crewEpoch)
        nextGeneration += 1
        let engineGen = nextGeneration
        let gen = ctx.generation
        ctx.engine = engine
        ctx.engineGeneration = engineGen
        ctx.crewGeneration = engineGen
        await engine.setRetryLimits(retryLimits)
        await engine.setSendsReads(sendsReads)
        await engine.setReceiptSuppression(receiptSuppression)
        await ctx.session.requireGate(gateIdentity)
        let received = await ctx.session.receivedPackets()
        let updates = await engine.taggedUpdates()
        guard isCurrent(ctx, engineGeneration: engineGen) else { return nil }
        ctx.engineTasks.append(spawn(received) { await $0.inbound($1, generation: gen, engineGeneration: engineGen) })
        // The one pump of this engine's updates: it outlives crew switches (`forwardUpdate` filters by
        // the crew epoch the engine tagged each update with).
        ctx.crewTasks.append(spawn(updates) {
            await $0.forwardUpdate($1, generation: gen, crewGeneration: engineGen)
        })
        await syncGuard(ctx)
        guard isCurrent(ctx, engineGeneration: engineGen) else { return nil }
        return engine
    }

    /// The connect guard runs with the OWN personal key and only while one is held (P41: a crew key
    /// never reaches an executor or a node). Starts, restarts for a changed key, or stops.
    private func syncGuard(_ ctx: Context) async {
        let key = keyring.ownKey
        guard ctx.guardKey != key else { return }
        for task in ctx.guardTasks { task.cancel() }
        ctx.guardTasks.removeAll()
        ctx.guardGeneration += 1
        ctx.guardKey = key
        let guardGen = ctx.guardGeneration
        guard let key else {
            await ctx.executor.stopConnectGuard()
            return
        }
        let gen = ctx.generation
        let events = await ctx.executor.startConnectGuard(crewKey: key)
        guard context === ctx else {
            // Stopped meanwhile: the guard started after the stop turned it off.
            await ctx.executor.stopConnectGuard()
            return
        }
        guard ctx.guardGeneration == guardGen else { return }
        ctx.guardTasks.append(spawn(events) { await $0.forwardGuard($1, generation: gen, guardGeneration: guardGen) })
    }

    /// The keyed engine goes: no key is held any more. It saves its queue first; the session stops
    /// gating.
    private func detachKeyedEngine(_ ctx: Context) async {
        let engine = ctx.engine
        ctx.engine = nil
        nextGeneration += 1
        ctx.crewGeneration = nextGeneration
        ctx.engineGeneration = nextGeneration
        for task in ctx.crewTasks + ctx.engineTasks { task.cancel() }
        ctx.crewTasks.removeAll()
        ctx.engineTasks.removeAll()
        await syncGuard(ctx)
        await engine?.stop()
        await ctx.session.requireGate(.none)
    }

    /// Sends the current keys to the live context: the session's receive context, the engine
    /// (made, replaced keys, or removed) and the guard. No-op while unpaired: `startContext` reads
    /// the keys.
    private func applyKeysToContext() async {
        guard keyringMode, let ctx = context else { return }
        await ctx.session.setReceiveContext(receiveContext())
        guard context === ctx else { return }
        if let engine = ctx.engine {
            let work = beginInFlight()
            if wantsKeyedEngine {
                await engine.updateKeys(keyring: keyring, registry: registry, crewEpoch: crewEpoch)
                if context === ctx, ctx.engine === engine { await syncGuard(ctx) }
            } else {
                await detachKeyedEngine(ctx)
            }
            endInFlight(work)
        } else if wantsKeyedEngine {
            let engine = await attachKeyedEngine(ctx)
            guard context === ctx else { return }
            await startEngine(engine, ctx)
        }
    }

    /// A crew switch in Draft 10 mode (decision 1a): the engine stays and drops the old crew's data
    /// when it gets the new keys. Its one update pump keeps running (an update the engine accepted
    /// while it swaps keys is never lost); `forwardUpdate` drops what belongs to the departed crew.
    private func setCrewKeyedNow(_ invite: CrewInvite?) async -> Int {
        let newKeyId = invite?.crewKey.keyId
        if crew == invite, pairing.crewKeyId == newKeyId, pairing.crewName == invite?.crewName { return crewEpoch }
        var ring = keyring
        for key in ring.crewKeys { ring.removeCrewKey(key) }
        if let invite {
            // A key the keyring refuses (held as a personal key) changes nothing.
            do { try ring.addCrewKey(invite.crewKey) } catch { return crewEpoch }
        }
        crewSwitches += 1
        keyring = ring
        crew = invite
        crewEpoch += 1
        let epoch = crewEpoch
        crewKeyLost = false
        // A Draft 9 file of the departed crew that no engine has moved in yet (no node paired).
        if let old = pairing.crewKeyId, old != newKeyId { removeDeliveryFile(keyId: old) }
        pairing.crewName = invite?.crewName
        pairing.crewKeyId = newKeyId
        let ctx = context
        persistPairing()
        if let ctx {
            // The simulated node seals its friends' texts with the new crew from now on.
            discovery.crewChanged(id: ctx.nodeID, crew: invite?.crewKey)
            await applyCrewSwitch(ctx)
        }
        if !stopped { emit(.keysChanged(KeyringSummary(keyring))) }
        return epoch
    }

    private func applyCrewSwitch(_ ctx: Context) async {
        guard !stopped, context === ctx else { return }
        guard let engine = ctx.engine else {
            if wantsKeyedEngine {
                let made = await attachKeyedEngine(ctx)
                guard context === ctx else { return }
                await startEngine(made, ctx)
            }
            return
        }
        guard wantsKeyedEngine else {
            let work = beginInFlight()
            await detachKeyedEngine(ctx)
            endInFlight(work)
            return
        }
        let work = beginInFlight()
        await engine.updateKeys(keyring: keyring, registry: registry, crewEpoch: crewEpoch)
        endInFlight(work)
    }

    /// Draft 10 updates arrive tagged with the crew epoch current when the engine emitted them, so one
    /// still in the pump's backlog when the crew switches (or produced with the old keys just before
    /// the swap) is told from a current one. A current tag is forwarded with the current epoch; an
    /// older one only if it belongs to no crew (see `forwardsDraft10`).
    private func forwardUpdate(
        _ tagged: (crewEpoch: Int, update: DeliveryUpdate), generation: Int, crewGeneration: Int
    ) {
        guard current(generation, crewGeneration: crewGeneration) != nil else { return }
        guard forwardsDraft10(tagged.update, tag: tagged.crewEpoch) else { return }
        emit(.delivery(tagged.update, crewEpoch: crewEpoch))
    }

    /// The Draft 10 drop rule of `forwardUpdate`, separate so a test can drive it without a race.
    /// - Older tag: forwarded only when it belongs to no crew: an incoming item opened by a personal
    ///   key, a record for the friends audience, a friend profile. Roster announces, member presence,
    ///   receipts bookkeeping, drops and crew records are the departed crew's, and are dropped (also on
    ///   A -> B -> A, where the key is held again but the record is the first A's).
    /// - Current tag: records of a crew key the keyring no longer holds are dropped as a second guard
    ///   (outbound by audience, incoming by the id of the key that opened them). Personal-key traffic
    ///   and every other update is forwarded.
    func forwardsDraft10(_ update: DeliveryUpdate, tag: Int) -> Bool {
        if tag < crewEpoch { return Self.belongsToNoCrew(update) }
        guard case .record(let record) = update else { return true }
        func held(_ keyId: UInt32) -> Bool { keyring.crewKeys.contains { $0.keyId == keyId } }
        switch record {
        case .outbound(let message):
            if case .crew(let keyId) = message.audience { return held(keyId) }
        case .incomingText(let text):
            if let keyId = text.crewKeyId { return held(keyId) }
        case .incomingEvent(let event):
            if let keyId = event.crewKeyId { return held(keyId) }
        }
        return true
    }

    /// Old-tag `.receiptsSent/.receiptsReceived/.receiptsRequeued` (friends traffic included) and
    /// `.dropped` are dropped after a crew switch on purpose: they carry no key so cannot be
    /// classified, and the delivered state still arrives via `.record`.
    private static func belongsToNoCrew(_ update: DeliveryUpdate) -> Bool {
        switch update {
        case .record(.outbound(let message)):
            if case .friends = message.audience { return true }
            return false
        case .record(.incomingText(let text)): return text.crewKeyId == nil
        case .record(.incomingEvent(let event)): return event.crewKeyId == nil
        case .friendProfile: return true
        case .roster, .dropped, .memberHeard, .receiptsSent, .receiptsReceived, .receiptsRequeued: return false
        }
    }

    /// Guard events carry the epoch current when they are read: the guard belongs to the own key,
    /// which a crew switch does not change.
    private func forwardGuard(_ event: NodeConfigGuardEvent, generation: Int, guardGeneration: Int) {
        guard let ctx = current(generation), ctx.guardGeneration == guardGeneration else { return }
        emit(.connectGuard(event, crewEpoch: crewEpoch))
    }

    // MARK: Events in

    private func spawn<Element: Sendable>(
        _ stream: AsyncStream<Element>, _ handle: @escaping @Sendable (MeshClient, Element) async -> Void
    ) -> Task<Void, Never> {
        Task.detached { [weak self] in
            for await element in stream {
                guard let self else { return }
                await handle(self, element)
            }
        }
    }

    private func isCurrent(_ ctx: Context, crewGeneration: Int) -> Bool {
        context === ctx && ctx.crewGeneration == crewGeneration
    }

    private func current(_ generation: Int, crewGeneration: Int? = nil) -> Context? {
        guard let ctx = context, ctx.generation == generation else { return nil }
        if let crewGeneration, ctx.crewGeneration != crewGeneration { return nil }
        return ctx
    }

    private func forward(_ event: MeshClientEvent, generation: Int, crewGeneration: Int? = nil) {
        guard current(generation, crewGeneration: crewGeneration) != nil else { return }
        emit(event)
    }

    private func inbound(_ packet: ReceivedPacket, generation: Int, engineGeneration: Int) async {
        guard let ctx = current(generation), ctx.engineGeneration == engineGeneration, let engine = ctx.engine else {
            return
        }
        // A switch during this call stops the engine, which then drops the packet (R1).
        await engine.handleInbound(packet)
    }

    private func sessionEvent(_ event: SessionEvent, generation: Int) async {
        guard let ctx = current(generation) else { return }
        switch event {
        case .state(let state):
            ctx.sessionState = state
            if case .waitingToReconnect(let attempt) = state {
                if ctx.firstHandshakePending {
                    emit(.session(event))
                    failPairing(ctx)
                    return
                }
                if ctx.linkDownSinceMs == nil { ctx.linkDownSinceMs = clock.nowMs() }
                ctx.lastReconnectAttempt = max(1, attempt)
            }
            if case .ready = state { ctx.linkDownSinceMs = nil }
            if case .stopped = state { ctx.linkDownSinceMs = nil }
            emit(.session(event))
            publishLink(ctx)
        case .handshakeComplete(let summary):
            ctx.myNode = summary
            emit(.session(event))
            var next = pairing
            if ctx.firstHandshakePending {
                ctx.firstHandshakePending = false
                next.pairedPeripheralId = ctx.nodeID
                next.pairedNodeName = ctx.name
            }
            next.pairedNodeNum = summary.nodeNum
            if next != pairing {
                pairing = next
                persistPairing()
            }
        case .nodeUpdated(let node):
            ctx.nodes[node.num] = node
            emit(.session(event))
        case .nodesReloaded(let nodes):
            ctx.nodes = Dictionary(nodes.map { ($0.num, $0) }, uniquingKeysWith: { _, new in new })
            emit(.session(event))
        case .note(let note):
            if note.code == .handshakeTimeout { ctx.handshakeTimedOut = true }
            emit(.session(event))
        case .position, .packet, .queueStatus, .debugText, .log:
            emit(.session(event))
        }
    }

    /// A live context's `.stopped` is a reconnect in progress (or the teardown), not "not paired".
    private func publishLink(_ ctx: Context) {
        if case .stopped = ctx.sessionState { return }
        setLink(MeshClientLink.derive(
            state: ctx.sessionState, linkDownSinceMs: ctx.linkDownSinceMs, lastAttempt: ctx.lastReconnectAttempt,
            firstPairing: ctx.firstHandshakePending, myNode: ctx.myNode))
    }

    // MARK: Events out

    private func emit(_ event: MeshClientEvent) {
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func setLink(_ next: MeshClientLink, force: Bool = false) {
        guard force || next != link else { return }
        link = next
        emit(.link(next))
    }

    private func removeSubscriber(_ id: Int) {
        subscribers[id] = nil
    }

    // MARK: Storage

    private func persistPairing() {
        let snapshot = pairing
        // After a crew switch's bump and before its attach: the host's switch point in the stream.
        emit(.pairingChanged(snapshot, crewEpoch: crewEpoch))
        guard pairingWritable else { return }
        let store = storage.pairing
        let previous = saveTail
        saveTail = Task.detached { [weak self] in
            await previous?.value
            do {
                try await store.save(snapshot)
            } catch {
                await self?.saveFailed(error)
            }
        }
    }

    private func saveFailed(_ error: Error) {
        emit(.storageFailed(file: .appState, operation: .save, code: DiagnosticCode(describing: error)))
    }

    private func currentEngine() throws -> DeliveryEngine {
        guard !stopped else { throw MeshClientError.stopped }
        // Draft 10: with an engine the engine decides, in its own order (noCrewKey, ambiguousCrew,
        // wrongAudience, then noPersonalKey), so the client and the engine never disagree. Nothing is
        // sealed, queued or probed without the own personal key (spec 13.5).
        if let engine = context?.engine { return engine }
        // No engine to ask (unpaired, or no key at all): the missing personal key is the actionable half.
        if keyringMode, keyring.ownKey == nil { throw DeliveryError.noPersonalKey }
        throw MeshClientError.noCrew
    }

    /// The queue the next engine of the pairing's crew will resume, read from its file.
    private func storedQueue() async -> [OutboundMessage] {
        if !keyringMode && pairing.crewKeyId == nil { return [] }
        do {
            let url = keyringMode ? prepareKeyedDeliveryFile() : storage.deliveryURL(pairing.crewKeyId ?? 0)
            let asideBefore = Self.quarantinedCopies(of: url)
            if var snapshot = try await FileDeliveryStore(url: url, clock: clock).load() {
                // A Draft 9 file belonged to the pairing's crew (decision 4a).
                if keyringMode, snapshot.version < 5, let id = pairing.crewKeyId {
                    snapshot = snapshot.migrated(legacyCrewKeyId: id)
                }
                return snapshot.outbound
            }
            // A corrupt file was just moved aside by this read and reads as empty: say so, once (FR-6).
            // A copy kept from an earlier read is not news.
            if !Self.quarantinedCopies(of: url).subtracting(asideBefore).isEmpty {
                emit(.storageFailed(file: .deliveryQueue, operation: .load, code: DiagnosticCode("quarantined")))
            }
            return []
        } catch {
            emit(.storageFailed(file: .deliveryQueue, operation: .load, code: DiagnosticCode(describing: error)))
            return []
        }
    }

    /// The crew's delivery file and any moved-aside corrupt copy of it (the same data).
    private func removeDeliveryFile(keyId: UInt32) {
        let url = storage.deliveryURL(keyId)
        // Never the client's one file, even if a host maps both to the same path.
        if keyringMode, url == storage.keyedDeliveryURL { return }
        let manager = FileManager.default
        try? manager.removeItem(at: url)
        let directory = url.deletingLastPathComponent()
        for name in Self.quarantinedCopies(of: url) {
            try? manager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// The names of the moved-aside corrupt copies of `url` (`AtomicJSONFile.quarantine()`).
    private static func quarantinedCopies(of url: URL) -> Set<String> {
        let prefix = url.lastPathComponent + ".corrupt-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return Set(names.filter { $0.hasPrefix(prefix) })
    }
}
