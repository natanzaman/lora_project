import CoreLocation
import Foundation
import MeshKit
import UIKit

/// Everything the app builds for ONE paired node: transport, session, configuration executor,
/// delivery engine and the bookkeeping that goes with them. Thrown away and rebuilt on pair and
/// unpair (decisions N17: switching nodes is `unpair()` then `pair()`). A crew change keeps the
/// session and its link: the engine, the crew gate and the connect guard are attached to it or
/// detached from it (decisions N22: one crew per `Session`, so never two at once).
@MainActor
final class RuntimeContext {
    let nodeID: String
    let displayName: String?
    let probe: ProbingTransport?
    let session: Session
    let executor: NodeConfigExecutor
    /// nil while no crew exists: nothing seals envelopes without the engine.
    var engine: DeliveryEngine?
    var crew: CrewInvite?

    var tasks: [Task<Void, Never>] = []
    /// The readers of the engine's and the connect guard's streams: they end with the crew.
    var crewTasks: [Task<Void, Never>] = []
    var sessionState: SessionState = .stopped
    /// True from `pair()` until the first handshake: a failed first connect ends the attempt
    /// instead of retrying in the background.
    var firstHandshakePending: Bool
    var lastLog: String?
    var myNum: UInt32?
    var myNode: MyNodeSummary?
    var nodes: [UInt32: MeshNode] = [:]
    var executorStatus = NodeConfigStatus()
    var applyRunning = false
    /// Since when the link has been down (P3-15): set when a lost link starts to reconnect, cleared
    /// when the node is ready again or the context ends.
    var linkDownSinceMs: Int64?
    var lastReconnectAttempt = 1

    var governor = AirtimeGovernor()
    /// The own node is re-published on every update: only a new reading reaches the governor.
    var airtimeSamples = AirtimeSampleFilter()
    var airtimeLevel: AirtimeLevel = .normal
    var retryLimits = DeliveryRetryLimits()
    var pingGate = PingGate()
    /// Packets whose routing result may need an explanation (decisions F4): id to (node, hand-off time).
    var watched: [UInt32: WatchedPacket] = [:]
    struct WatchedPacket {
        var node: UInt32
        var handedOffAtMs: Int64?
    }

    init(
        nodeID: String, displayName: String?, probe: ProbingTransport?, session: Session,
        executor: NodeConfigExecutor, firstHandshakePending: Bool
    ) {
        self.nodeID = nodeID
        self.displayName = displayName
        self.probe = probe
        self.session = session
        self.executor = executor
        self.firstHandshakePending = firstHandshakePending
    }
}

/// Owns the services of the current run mode and turns MeshKit's streams into `AppModel` state.
///
/// Isolation: `@MainActor`. Everything it calls is an actor or an async function, so nothing
/// here blocks the UI; staying on one actor keeps the model's writes ordered without locks.
///
/// Secrets: the crew invite exists in the Keychain, as the string the user pastes, and for the
/// duration of `revealInvite()` (returned, never stored here). A PIN is read from the Keychain only
/// to pass it to `NodeConfigOptions` or for `revealPIN()`. Nothing secret is logged, put in an
/// error, in `AppState` or in a banner.
///
/// Background: the session keeps running when the scene goes inactive or to the background
/// (UIBackgroundModes `bluetooth-central`); there are no foreground timers except the scan list's
/// pruning. UNVERIFIED on a device: whether iOS keeps delivering packets with the screen locked
/// is a Phase 4 field test.
@MainActor
final class MeshRuntime {
    struct Services {
        var mode: RunMode
        var storage: AppStorage
        var secrets: AppSecrets
        var discovery: NodeDiscovery
        var phone: PhoneLocationProvider
        /// A second phone GPS for field-test mode only, so the selector's start and stop never
        /// touch it (its fixes go to `PositionAccuracySampler` and nowhere else).
        var fieldTestPhone: PhoneLocationProvider
        var clock: MeshClock
        /// The recorder of this run (one per launch).
        var log: DiagnosticLog
        #if DEBUG
        var world: SimulatedWorld?
        var driver: SimulationDriver?
        #endif
    }

    unowned let model: AppModel
    let services: Services
    let stateStore: FileAppStateStore
    var appState = AppState()
    /// False when the stored state could not be read or is from a newer app: never save over it.
    var stateWritable = true
    var invite: CrewInvite?
    var markedNodes: Set<UInt32> = []
    /// The mark file could not be read: which nodes are marked is unknown, so every node counts as
    /// marked. Cleared only when a load succeeds again, which the store allows after a save.
    var marksUnknown = false
    /// One store for the app's reads and the executor's writes.
    let markStore: FileNodeMarkStore
    /// Texts as the engine (or the stored queue, while unpaired) knows them.
    var outbound: [UInt64: OutboundMessage] = [:]
    /// Inbound texts whose read is being handed to the engine (main actor only).
    struct ReadKey: Hashable { let node: UInt32; let msgId: UInt64 }
    var readsInFlight: Set<ReadKey> = []
    var context: RuntimeContext?
    /// The node for which the "not configured" banner already offered Reconnect (decisions N23: once,
    /// before the node is blamed). Survives the context rebuild that Reconnect does; cleared when
    /// the node or the crew changes.
    var reconnectOfferedFor: String?

    // Scan list
    var scanTask: Task<Void, Never>?
    var pruneTask: Task<Void, Never>?
    var heard: [String: (listing: NodeListing, seenMs: Int64)] = [:]

    // Location
    var selector: LocationSourceSelector?
    var locationTasks: [Task<Void, Never>] = []
    var locationGeneration = 0
    /// Whether the phone's location was refused when the selector was built (P3-12 fallback to the node).
    var selectorBuiltDenied = false
    var activeSource: LocationSourceSelector.Active = .none
    var lastFix: LocationFix?

    var saveTail: Task<Void, Never>?
    var bluetoothTask: Task<Void, Never>?
    /// When the phone's Bluetooth last turned on (P3-15), and the timer that re-checks the link error.
    var bluetoothOnSinceMs: Int64?
    var linkErrorTask: Task<Void, Never>?
    /// Only real state changes of a text reach the log (an update repeats on every receipt).
    var outboundTracker = DiagnosticOutboundTracker()
    /// The last phone-location permission and Bluetooth state written to the log: only changes are.
    var loggedLocationPermission: DiagnosticLocationPermission?
    var loggedBluetoothState: BLECentralState?
    /// Planned node restarts (Apply, Restart and set up): a link-down inside it is not an incident.
    let restartWindow: ExpectedRestartWindow
    /// One manager, made on first use, that only reads the phone's location permission.
    var permissionProbe: CLLocationManager?

    // Field tests (4a)
    /// Remembers what the tracker needs between events; one per run.
    var fieldTracker = DiagnosticFieldTracker()
    /// The one pending flush of a held `txQueue` line.
    var queueFlushTask: Task<Void, Never>?
    var batteryObservers: [NSObjectProtocol] = []
    /// Updated by `sceneChanged`; read from the application at start, since no change is reported then.
    var sceneActive = false
    var sampler = PositionAccuracySampler()
    /// Whether the field-test phone GPS is meant to be running; `fieldTestGeneration` ends stale starts.
    var fieldTestActive = false
    var fieldTestGeneration = 0
    var fieldTestFixTask: Task<Void, Never>?
    /// Orders the provider's start and stop calls, so a quick off-on cannot end with the GPS stopped.
    var fieldTestTail: Task<Void, Never>?
    /// The newest fix of the field-test GPS, in memory only: it lets a new node position be compared
    /// at once. Never published, stored or logged; dropped when the GPS stops.
    var fieldTestPhoneFix: LocationFix?

    init(model: AppModel, services: Services) {
        self.model = model
        self.services = services
        stateStore = FileAppStateStore(url: services.storage.appStateURL)
        markStore = FileNodeMarkStore(url: services.storage.nodeMarksURL)
        restartWindow = ExpectedRestartWindow(clock: services.clock)
    }

    var clock: MeshClock { services.clock }
    var log: DiagnosticLog { services.log }
    var secrets: AppSecrets { services.secrets }
    var storage: AppStorage { services.storage }

    // MARK: Launch

    /// Loads what was saved and, if a node was paired, reconnects to it.
    func start() async {
        do {
            try storage.prepare()
        } catch {
            logStorage(.appState, .save, error)
            model.report(error, id: "storage.prepare", kind: .error, persistent: true)
        }
        watchBluetooth()
        sceneActive = UIApplication.shared.applicationState == .active
        watchPhoneBattery()
        await loadState()
        await refreshPinState()  // a stored node's PIN state is known at once, not at the handshake
        await loadInvite()
        await loadMarks()
        await loadStoredQueue()
        publishCrew()
        model.storageSummary = Self.storageSummary(simulated: services.mode.isSimulated)
        rebuildConversation()
        if let id = appState.pairedPeripheralId {
            await resumePairing(id: id)
        } else {
            await restartLocation()
            await refreshStatus()
        }
    }

    private func loadState() async {
        do {
            if let stored = try await stateStore.load() { appState = stored }
        } catch {
            // Unreadable, or written by a newer app: run on defaults and leave the file alone.
            stateWritable = false
            logStorage(.appState, .load, error)
            model.report(error, id: "state.load", kind: .error, persistent: true)
        }
        model.locationPreference = appState.locationPreference
        model.pairedNodeName = appState.pairedNodeName
        model.pairedNodeNum = appState.pairedNodeNum
    }

    private func loadInvite() async {
        do {
            invite = try await secrets.loadInvite()
        } catch {
            invite = nil
            logStorage(.secrets, .load, error)
            model.report(error, id: "invite.load", kind: .error, persistent: true)
        }
        if let invite {
            // The Keychain is the truth for "which crew"; the state file only mirrors its name and id.
            if appState.crewKeyId != invite.crewKey.keyId || appState.crewName != invite.crewName {
                // A different crew in the Keychain: the old crew's texts and queue must not show up
                // under the new one.
                if let stale = CrewSwitch.staleKeyId(stored: appState.crewKeyId, inviteKeyId: invite.crewKey.keyId) {
                    storage.remove(storage.deliveryURL(keyId: stale))
                    appState = Self.state(appState, crewName: nil, keyId: nil, clearIncoming: true)
                }
                appState.crewName = invite.crewName
                appState.crewKeyId = invite.crewKey.keyId
                persistState()
            }
        } else if appState.crewKeyId != nil {
            model.setBanner(Banner(
                id: "crew.keyLost", kind: .error,
                explanation: Explanation(
                    title: "Crew key lost",
                    detail: "This phone no longer has the key for the crew \"\(appState.crewName ?? "")\". It cannot read or send crew messages until you join again.",
                    advice: ["Ask a crew member to show their invite, then join again"]),
                actions: [.joinAgain], isPersistent: true))
        }
    }

    private func loadMarks() async {
        await reloadMarks()
        publishMarks()
    }

    /// Reads the mark file. Unknown marks are treated as marked: the safe side is to ask for a
    /// restart, in a card that stays (see `publishMarks`). A successful load clears the flag; the
    /// store only succeeds again after a save, so an empty file cannot hide lost marks.
    func reloadMarks() async {
        do {
            markedNodes.formUnion(try await markStore.load())
            marksUnknown = false
        } catch {
            marksUnknown = true
            logStorage(.nodeMarks, .load, error)
        }
    }

    /// The queue the engine will resume, shown while no node is paired.
    private func loadStoredQueue() async {
        guard let keyId = appState.crewKeyId else { return }
        do {
            if let snapshot = try await FileDeliveryStore(url: storage.deliveryURL(keyId: keyId)).load() {
                outbound = Dictionary(snapshot.outbound.map { ($0.msgId, $0) }, uniquingKeysWith: { _, new in new })
            }
        } catch {
            logStorage(.deliveryQueue, .load, error)
        }
    }

    // MARK: Pairing

    /// Reconnects after a launch. After a relaunch by iOS (state restoration) the system may still
    /// hold the link: the restored transport adopts it, and only for the node we paired.
    func resumePairing(id: String) async {
        model.link = .connecting
        let transport: MeshTransport?
        if let restored = await services.discovery.restoredTransport(matching: id) {
            transport = restored
        } else {
            transport = services.discovery.transport(for: id, crew: invite?.crewKey, firstPairing: false)
        }
        guard let transport else {
            model.link = .failed(Explanation(
                title: "Node not found", detail: "The saved node is not known to this phone any more.",
                advice: ["Forget the node and pair again"]))
            return
        }
        await startContext(nodeID: id, name: appState.pairedNodeName, transport: transport, firstPairing: false)
    }

    func pair(_ id: String, name: String?) async {
        if context != nil { await unpair() }
        reconnectOfferedFor = nil
        // No name and no peripheral id: only that a pairing began.
        log.record(.pairingStarted)
        stopScan()
        model.link = .connecting
        model.linkNotice = .none
        guard let transport = services.discovery.transport(for: id, crew: invite?.crewKey, firstPairing: true) else {
            log.record(.pairingFailed(code: DiagnosticCode("pairing.node_not_found")))
            model.link = .failed(Explanation(
                title: "Node not found", detail: "This node is not known to the phone any more.",
                advice: ["Scan again and pick it from the list"]))
            return
        }
        await startContext(nodeID: id, name: name, transport: transport, firstPairing: true)
    }

    /// Stops the session and forgets the node. The crew, its texts and the node's PIN stay.
    func unpair() async {
        if let ctx = context {
            context = nil
            updateFieldTest()
            await stopContext(ctx)
        }
        reconnectOfferedFor = nil
        appState.pairedPeripheralId = nil
        appState.pairedNodeName = nil
        appState.pairedNodeNum = nil
        persistState()
        resetNodeDerivedState()
        model.link = .notPaired
        #if DEBUG
        services.driver?.paired(nodeID: nil)
        #endif
        await restartLocation()
        await refreshStatus()
    }

    /// Drops the link and connects again on the same session, for a fresh handshake (the Reconnect
    /// banner action). The session is kept, not rebuilt: a transport has one reader of its events,
    /// and a second session on it (the first one's reader is still draining it) loses events and
    /// never handshakes. A real node pays one BLE round trip, as before.
    func reconnect() async {
        guard let ctx = context, !model.setupBusy else { return }
        await ctx.session.stop()
        guard context === ctx else { return }
        await ctx.session.start()
    }

    func startContext(nodeID: String, name: String?, transport: MeshTransport, firstPairing: Bool) async {
        let session = Session(transport: transport, clock: clock, config: SessionConfig(autoReconnect: true))
        let executor = NodeConfigExecutor(
            session: session, clock: clock, markStore: markStore)
        let ctx = RuntimeContext(
            nodeID: nodeID, displayName: name, probe: transport as? ProbingTransport, session: session,
            executor: executor, firstHandshakePending: firstPairing)
        context = ctx
        model.link = .connecting
        #if DEBUG
        services.driver?.paired(nodeID: nodeID)
        #endif

        // Subscribe before anything starts: the first state and the handshake must not be missed.
        let sessionEvents = await session.sessionEvents()
        let senderEvents = await session.events()
        let executorStatus = await executor.statusChanges()
        spawn(ctx) { rt, ctx in
            for await event in sessionEvents {
                if Task.isCancelled { break }
                await rt.handle(event, ctx)
            }
        }
        spawn(ctx) { rt, ctx in
            for await event in senderEvents {
                if Task.isCancelled { break }
                rt.handle(senderEvent: event, ctx)
            }
        }
        spawn(ctx) { rt, ctx in
            for await status in executorStatus {
                if Task.isCancelled { break }
                await rt.handle(executorStatus: status, ctx)
            }
        }
        let engine = invite == nil ? nil : await attachCrew(to: ctx)
        await session.start()
        await startEngine(engine, ctx)
        await restartLocation()
    }

    /// Gives the context the current crew (`invite`): the engine that seals its texts, the readers of
    /// its streams and the connect guard (decisions N1), which removes a leftover SOS channel on this
    /// crew's node after every connect and reports a node that is not this crew's. Works before the
    /// session starts and on a live one (the guard then checks the ready session once). Returns the
    /// engine, to be started with `startEngine` once the session runs.
    func attachCrew(to ctx: RuntimeContext) async -> DeliveryEngine? {
        guard let invite, ctx.engine == nil else { return nil }
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: invite.crewKey), sender: ctx.session,
            store: FileDeliveryStore(url: storage.deliveryURL(keyId: invite.crewKey.keyId)), clock: clock,
            config: LaunchOptions.current.receiptKnobs.applied(to: DeliveryConfig()))
        // A new engine starts at the current airtime level, not at the defaults.
        await engine.setRetryLimits(ctx.retryLimits)
        // Before the engine starts, so its first flush already follows the stored choice.
        await engine.setSendsReads(appState.sendReadReceipts)
        ctx.engine = engine
        ctx.crew = invite
        // The gate first: no envelope of this crew may reach a node that is not this crew's (spec 13.5).
        await ctx.session.requireCrew(invite.crewKey)
        let received = await ctx.session.receivedPackets()
        let updates = await engine.updates()
        spawn(ctx, crew: true) { rt, ctx in
            for await packet in received {
                if Task.isCancelled { break }
                await ctx.engine?.handleInbound(packet)
            }
        }
        spawn(ctx, crew: true) { rt, ctx in
            for await update in updates {
                if Task.isCancelled { break }
                rt.handle(update, ctx)
            }
        }
        let guardEvents = await ctx.executor.startConnectGuard(crewKey: invite.crewKey)
        spawn(ctx, crew: true) { rt, ctx in
            for await event in guardEvents {
                if Task.isCancelled { break }
                await rt.handle(guardEvent: event, ctx)
            }
        }
        return engine
    }

    func startEngine(_ engine: DeliveryEngine?, _ ctx: RuntimeContext) async {
        guard let engine else { return }
        await engine.start()
        guard context === ctx, ctx.engine === engine else { return }
        for message in await engine.outbound() { outbound[message.msgId] = message }
        rebuildConversation()
    }

    /// Takes the crew off the context: the engine and the guard stop (the engine saves its queue
    /// first, so call this before deleting the crew's files) and the session stops acting for a crew.
    /// The link is not touched.
    func detachCrew(from ctx: RuntimeContext) async {
        // Out of the context first: `send(text:)` must not reach an engine that is stopping.
        let engine = ctx.engine
        ctx.engine = nil
        ctx.crew = nil
        for task in ctx.crewTasks { task.cancel() }
        ctx.crewTasks.removeAll()
        await ctx.executor.stopConnectGuard()
        await engine?.stop()
        await ctx.session.requireCrew(nil)
        // The simulated node stops sealing its friends' texts with the old crew.
        services.discovery.crewChanged(id: ctx.nodeID, crew: nil)
    }

    /// The crew changed on a live session (created, joined, left): attach the new one, or none.
    /// What the node showed for the old crew (setup state, "not configured") is dropped; the
    /// guard's check of the ready session brings back what holds for the new one.
    func attachCurrentCrew() async {
        guard let ctx = context else { return }
        model.setup = .notStarted
        model.fixGpsApplyIds = nil
        model.setupNote = nil
        model.nodeNeedsSetup = false
        model.textsHeldReason = nil
        model.removeBanners(prefix: "node.")
        model.removeBanners(prefix: "guard.")
        model.removeBanner(id: "sos.channel")
        services.discovery.crewChanged(id: ctx.nodeID, crew: invite?.crewKey)
        let engine = await attachCrew(to: ctx)
        await startEngine(engine, ctx)
        await refreshPinState()
        await refreshStatus()
    }

    func spawn(
        _ ctx: RuntimeContext, crew: Bool = false,
        _ body: @escaping @MainActor (MeshRuntime, RuntimeContext) async -> Void
    ) {
        let task = Task { [weak self, weak ctx] in
            guard let self, let ctx else { return }
            await body(self, ctx)
        }
        if crew { ctx.crewTasks.append(task) } else { ctx.tasks.append(task) }
    }

    func stopContext(_ ctx: RuntimeContext) async {
        if context === ctx || context == nil { linkErrorTask?.cancel(); linkErrorTask = nil }
        for task in ctx.tasks + ctx.crewTasks { task.cancel() }
        ctx.tasks.removeAll()
        ctx.crewTasks.removeAll()
        await ctx.executor.stopConnectGuard()
        await ctx.engine?.stop()
        await ctx.session.stop()
        services.discovery.release(id: ctx.nodeID)
    }

    /// Mirrors the phone's Bluetooth state into the model, and into one banner while it is off or
    /// not allowed (P3-12). A simulated run has no radio to watch.
    func watchBluetooth() {
        guard bluetoothTask == nil, let states = services.discovery.bluetoothStates() else { return }
        bluetoothTask = Task { [weak self] in
            for await state in states {
                guard let self, !Task.isCancelled else { return }
                // The link needs a moment after Bluetooth returns: no error for a while (P3-15).
                if state == .poweredOn, self.model.bluetoothState != .poweredOn {
                    self.bluetoothOnSinceMs = self.clock.nowMs()
                    if let ctx = self.context { self.updateLinkProblem(ctx) }
                }
                if self.loggedBluetoothState != state {
                    self.loggedBluetoothState = state
                    self.log.record(.bluetoothState(state: state))
                }
                self.model.bluetoothState = state
                if let problem = self.model.bluetoothProblem {
                    self.model.setBanner(Banner(
                        id: "bluetooth.state", kind: .warning, explanation: problem, isPersistent: true, isClosable: true,
                        statusCard: StatusCards.bluetoothProblem(problem, isClosable: true)), first: true)
                } else {
                    self.model.removeBanner(id: "bluetooth.state")
                }
            }
        }
    }

    /// Stops everything (app teardown, tests of the model).
    func stop() async {
        bluetoothTask?.cancel()
        bluetoothTask = nil
        stopWatchingPhoneBattery()
        queueFlushTask?.cancel()
        queueFlushTask = nil
        // A held tx_queue line would be lost with the cancelled flush task.
        log.record(fieldTracker.flush(nowMs: clock.nowMs(), force: true))
        stopScan()
        if let ctx = context {
            context = nil
            await stopContext(ctx)
        }
        updateFieldTest()
        await fieldTestTail?.value
        locationGeneration += 1
        for task in locationTasks { task.cancel() }
        locationTasks.removeAll()
        await selector?.stop()
        selector = nil
        await log.flush()
    }

    /// What the model shows about a node, cleared when the node goes.
    func resetNodeDerivedState() {
        model.members = []
        model.status = nil
        model.crewMatch = nil
        model.setup = .notStarted
        model.fixGpsApplyIds = nil
        model.nodeBroadcastSecs = nil
        model.setupNote = nil
        model.nodeNeedsSetup = false
        model.textsHeldReason = nil
        model.airtime = AirtimeInfo(isRaised: false, pingMinIntervalSecs: 30, line: nil)
        model.pinSaved = false
        model.generatedPinNotApplied = false
        model.linkNotice = .none
        model.removeBanners(prefix: "node.")
        model.removeBanners(prefix: "guard.")
        model.removeBanners(prefix: "packet.")
        model.removeBanner(id: "sos.channel")
    }

    // MARK: Scanning

    func startScan() {
        guard context == nil, scanTask == nil else { return }
        model.scanState = .waitingForBluetooth
        let discovery = services.discovery
        scanTask = Task { [weak self] in
            do {
                try await discovery.waitUntilReady()
            } catch {
                self?.scanEnded(with: error)
                return
            }
            self?.model.scanState = .scanning
            do {
                for try await found in discovery.scan() {
                    if Task.isCancelled { return }
                    self?.hear(found)
                }
            } catch {
                self?.scanEnded(with: error)
            }
        }
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                self?.pruneHeard()
            }
        }
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        pruneTask?.cancel()
        pruneTask = nil
        heard.removeAll()
        model.scanList = []
        model.scanState = .idle
    }

    private func scanEnded(with error: Error) {
        guard !(error is CancellationError) else { return }
        scanTask = nil
        pruneTask?.cancel()
        pruneTask = nil
        model.scanState = .unavailable(FailureExplainer.explain(error))
    }

    private func hear(_ found: DiscoveredNode) {
        let listing = NodeListing(
            id: found.id, name: Self.cleanName(found.name), rssi: found.rssi,
            signalBars: Self.bars(rssi: found.rssi), isSimulated: services.mode.isSimulated)
        heard[found.id] = (listing, SystemClock().nowMs())
        publishHeard()
    }

    /// Listings not heard for 15 s are dropped (a node that moved away or was switched off).
    func pruneHeard(nowMs: Int64 = SystemClock().nowMs()) {
        let before = heard.count
        heard = heard.filter { nowMs - $0.value.seenMs < 15_000 }
        if heard.count != before { publishHeard() }
    }

    private func publishHeard() {
        model.scanList = heard.values.map(\.listing).sorted { a, b in
            if a.rssi != b.rssi { return (a.rssi ?? Int.min) > (b.rssi ?? Int.min) }
            return (a.name, a.id) < (b.name, b.id)
        }
    }

    /// Any device can advertise any name: no control characters, bounded length.
    static func cleanName(_ name: String?) -> String {
        let cleaned = String((name ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(40))
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Meshtastic node" : cleaned
    }

    static func bars(rssi: Int?) -> Int {
        guard let rssi else { return 0 }
        switch rssi {
        case (-55)...: return 4
        case (-65)...: return 3
        case (-75)...: return 2
        case (-85)...: return 1
        default: return 0
        }
    }

    // MARK: Persistence

    func persistState() {
        guard stateWritable else { return }
        let snapshot = appState
        let store = stateStore
        let previous = saveTail
        saveTail = Task { [weak self] in
            await previous?.value
            do {
                try await store.save(snapshot)
            } catch {
                self?.logStorage(.appState, .save, error)
                self?.model.report(error, id: "state.save", kind: .error, persistent: false)
            }
        }
    }

    /// A load or save that failed: the file kind and the code of the error, never a path or message.
    func logStorage(_ file: DiagnosticStorageFile, _ operation: DiagnosticStorageOperation, _ error: Error) {
        log.record(.storageFailure(file: file, operation: operation, code: DiagnosticCode(describing: error)))
    }

    func publishCrew() {
        model.sendReadReceipts = appState.sendReadReceipts
        model.fieldTestMode = appState.fieldTestMode
        if let name = appState.crewName, let keyId = appState.crewKeyId {
            model.crew = CrewSummary(
                name: name, keyIdHex: String(format: "%08x", keyId), keyLost: invite == nil)
        } else {
            model.crew = nil
        }
    }

    func publishMarks() {
        // An open transaction marks the node on purpose (a kill mid-run must come back marked), so
        // the warning waits until no run is active; a mark seen at launch has no context and shows.
        var runActive = false
        if let ctx = context {
            let status = ctx.executorStatus
            runActive = ctx.applyRunning || status.busy || status.transactionOpen || status.nodeRestarting
        }
        model.unsavedTransactionWarning = StatusCards.unsavedChange(
            marked: markedNodes, unknown: marksUnknown, pairedNodeNum: appState.pairedNodeNum,
            pairedNodeName: appState.pairedNodeName, runActive: runActive)
        model.pairedNodeMarked = MarksWarning.pairedNodeMarked(
            marked: markedNodes, unknown: marksUnknown, pairedNodeNum: appState.pairedNodeNum, runActive: runActive)
    }

    /// What is stored where. No values.
    static func storageSummary(simulated: Bool) -> [StorageItem] {
        let place = simulated ? " (simulated run: separate storage)" : ""
        return [
            StorageItem(
                title: "Crew invite and node PIN",
                location: "iOS Keychain, this device only" + place,
                detail: "Never in a file or a log, not synced to iCloud and not restored to another device. Shown only when you ask. Leaving the crew removes the invite; the node PIN stays."),
            StorageItem(
                title: "Crew name, paired node, received texts",
                location: "app-state.json in the app's private storage" + place,
                detail: "Not backed up. Holds no key and no PIN. Newest 200 received texts."),
            StorageItem(
                title: "Sent texts and their delivery state",
                location: "delivery-<crew key id>.json in the app's private storage" + place,
                detail: "Not backed up. Removed when you leave the crew."),
            StorageItem(
                title: "Nodes that may hold an unsaved change",
                location: "node-marks.json in the app's private storage" + place,
                detail: "Node numbers only."),
        ]
    }
}
