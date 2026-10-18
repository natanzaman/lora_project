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
        /// nil while no crew is set: nothing seals envelopes without it.
        var engine: DeliveryEngine?
        /// Bumped by every attach and detach: the crew pumps of an older one drop what they read.
        var crewGeneration = 0
        var tasks: [Task<Void, Never>] = []
        var crewTasks: [Task<Void, Never>] = []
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
        await serially { await $0.startNow(crew: crew) }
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

    // MARK: Messaging

    /// Throws `MeshClientError.noCrew` without an engine; the engine's errors pass through.
    /// `noCrew` is also thrown for a moment while `setCrew` switches crews (the old engine is
    /// stopping, the new one not yet attached) and after a failed pairing until its teardown
    /// ends. Treat it as "retry", not as a node or crew problem.
    public func send(text: String, replyTo: Receipt? = nil) async throws -> OutboundMessage {
        try await currentEngine().send(text: text, replyTo: replyTo)
    }

    public func send(
        event kind: EventKind, ref: String? = nil, code: UInt32? = nil, etaMin: UInt32? = nil, sentAtMs: Int64? = nil
    ) async throws -> OutboundMessage {
        try await currentEngine().send(event: kind, ref: ref, code: code, etaMin: etaMin, sentAtMs: sentAtMs)
    }

    /// `.notReady` without an engine.
    public func announce(uid: String, displayName: String) async -> AnnounceResult {
        guard !stopped, let engine = context?.engine else { return .notReady }
        return await engine.announce(uid: uid, displayName: displayName)
    }

    /// False without an engine (the host must not mark the text read).
    public func markRead(fromNode: UInt32, msgId: UInt64, receivedAtMs: Int64) async -> Bool {
        guard !stopped, let engine = context?.engine else { return false }
        return await engine.markRead(fromNode: fromNode, msgId: msgId, receivedAtMs: receivedAtMs, now: clock.nowMs())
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

    private func startNow(crew invite: CrewInvite?) async {
        guard !stopped, !started else { return }
        started = true
        do {
            if let stored = try await storage.pairing.load() { pairing = stored }
        } catch {
            // Unreadable, or written by a newer app: run on an empty pairing and leave the file alone.
            pairingWritable = false
            emit(.storageFailed(file: .appState, operation: .load, code: DiagnosticCode(describing: error)))
        }
        guard !stopped else { return }
        reconcileCrew(invite)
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

        let engine = crew == nil ? nil : await attachCrew(ctx)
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
        await engine.setRetryLimits(retryLimits)
        await engine.setSendsReads(sendsReads)
        await ctx.session.requireCrew(crew.crewKey)
        let received = await ctx.session.receivedPackets()
        let updates = await engine.updates()
        guard isCurrent(ctx, crewGeneration: crewGen) else { return nil }
        ctx.crewTasks.append(spawn(received) { await $0.inbound($1, generation: gen, crewGeneration: crewGen) })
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
        for task in ctx.tasks + ctx.crewTasks { task.cancel() }
        ctx.tasks.removeAll()
        ctx.crewTasks.removeAll()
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
        let engineKeyId = engine == nil ? nil : crew?.crewKey.keyId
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

    private func inbound(_ packet: ReceivedPacket, generation: Int, crewGeneration: Int) async {
        guard let engine = current(generation, crewGeneration: crewGeneration)?.engine else { return }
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
        guard let engine = context?.engine else { throw MeshClientError.noCrew }
        return engine
    }

    /// The queue the next engine of the pairing's crew will resume, read from its file.
    private func storedQueue() async -> [OutboundMessage] {
        guard let keyId = pairing.crewKeyId else { return [] }
        do {
            let url = storage.deliveryURL(keyId)
            let asideBefore = Self.quarantinedCopies(of: url)
            if let snapshot = try await FileDeliveryStore(url: url, clock: clock).load() { return snapshot.outbound }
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
