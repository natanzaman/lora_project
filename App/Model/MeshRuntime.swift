import CoreLocation
import Foundation
import MeshKit
import UIKit

/// What the app keeps about the `MeshClient`'s current pairing that the client does not: link
/// bookkeeping for the node card, the airtime governor, the ping gate, watched packets and the
/// setup run. Made when the pairing's first event arrives and dropped when it ends (decisions N17:
/// switching nodes is `unpair()` then `pair()`); a crew change keeps it (decisions N22).
@MainActor
final class RuntimeContext {
    let nodeID: String
    /// Handed out by the client (`currentSession()`, `currentExecutor()`) for status queries, pings
    /// and setup. The client starts and stops them; the app never does.
    let session: Session
    let executor: NodeConfigExecutor

    var sessionState: SessionState = .stopped
    /// True from `pair()` until the first handshake: a failed first connect ends the attempt (the
    /// client reports it as `.pairingFailed`), so it is not shown as a lost link.
    var firstHandshakePending: Bool
    var myNum: UInt32?
    var myNode: MyNodeSummary?
    /// The client's node table, kept from the same node events it keeps it from (R5).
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

    init(nodeID: String, session: Session, executor: NodeConfigExecutor, firstHandshakePending: Bool) {
        self.nodeID = nodeID
        self.session = session
        self.executor = executor
        self.firstHandshakePending = firstHandshakePending
    }
}

/// Owns the services of the current run mode, drives one `MeshClient` (pairing, session, engine,
/// executor and connect guard live there) and turns its events into `AppModel` state.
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
        var discovery: any NodeDiscovery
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
    var appState = AppState(pairing: PairingState())
    /// False when the stored state could not be read or is from a newer app: never save over it.
    var stateWritable = true
    var invite: CrewInvite?
    var markedNodes: Set<UInt32> = []
    /// The mark file could not be read: which nodes are marked is unknown, so every node counts as
    /// marked. Cleared only when a load succeeds again, which the store allows after a save.
    var marksUnknown = false
    /// One store for the app's reads and the executor's writes.
    let markStore: FileNodeMarkStore
    /// One per launch; single use (`stop()` ends it with the runtime).
    let client: MeshClient
    let pairingStore: DemoPairingStore
    var eventTask: Task<Void, Never>?
    /// Texts as the engine (or the stored queue, while unpaired) knows them.
    var outbound: [UInt64: OutboundMessage] = [:]
    /// Inbound texts whose read is being handed to the engine (main actor only).
    struct ReadKey: Hashable { let node: UInt32; let msgId: UInt64 }
    var readsInFlight: Set<ReadKey> = []
    var context: RuntimeContext?
    /// The node the user is pairing with, from `pair()` until its first handshake or failure: its
    /// failure gets the pairing wording, and the unpair that `pair()` does first does not show as
    /// "not paired".
    var pairAttempt: String?
    /// Crew gate for the event pump (the host rule on `MeshClientEvent`), fed only by the pump in
    /// stream order: the crew switches at its `.pairingChanged` with a new epoch (also A→B→A, or
    /// leaving and rejoining A), and a `.delivery` or `.connectGuard` stamped below it is an old
    /// crew's, whose texts and guard results must not land on the new crew. Seeded in `start()`.
    var crewGate = CrewEpochGate()
    /// The node for which the "not configured" banner already offered Reconnect (decisions N23: once,
    /// before the node is blamed). Survives the reconnect that Reconnect does; cleared when the node
    /// or the crew changes.
    var reconnectOfferedFor: String?

    // Scan list
    var scanTask: Task<Void, Never>?
    var pruneTask: Task<Void, Never>?
    var heard: [String: (listing: NodeListing, seenMs: Int64)] = [:]

    // Location
    var selector: LocationSourceSelector?
    var locationTasks: [Task<Void, Never>] = []
    var locationGeneration = 0
    /// The phone-denied value last given to the selector (rule 14: the radio may feed with the arrow open).
    var selectorBuiltDenied = false
    var activeSource: LocationSourceSelector.Active = .none
    /// "My location" as the selector says to draw it (live, aging through a switch, or last seen).
    var shownFix: ShownLocationFix?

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
        let marks = FileNodeMarkStore(url: services.storage.nodeMarksURL)
        markStore = marks
        restartWindow = ExpectedRestartWindow(clock: services.clock)
        let pairingStore = DemoPairingStore()
        self.pairingStore = pairingStore
        let storage = services.storage
        client = MeshClient(
            discovery: services.discovery,
            storage: MeshClientStorage(
                pairing: pairingStore, marks: marks, deliveryURL: { storage.deliveryURL(keyId: $0) }),
            clock: services.clock,
            config: MeshClientConfig(delivery: LaunchOptions.current.receiptKnobs.applied(to: DeliveryConfig())))
        pairingStore.runtime = self
    }

    var clock: MeshClock { services.clock }
    var log: DiagnosticLog { services.log }
    var secrets: AppSecrets { services.secrets }
    var storage: AppStorage { services.storage }

    // MARK: Launch

    /// Loads what was saved and starts the client, which reconnects to a saved node.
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
        publishCrew()
        model.storageSummary = Self.storageSummary(simulated: services.mode.isSimulated)
        rebuildConversation()
        // The crew the saved texts belong to: the pairing the client is about to load from us.
        crewGate = CrewEpochGate(crewKeyId: appState.pairing.crewKeyId)
        // Subscribe before the client starts: its crew reconcile and the resumed link must not be missed.
        await startEvents()
        // Before any engine exists, so its first flush already follows the stored choice.
        await client.setSendsReads(appState.sendReadReceipts)
        let savedNode = appState.pairing.pairedPeripheralId
        if savedNode != nil { model.link = .connecting }
        #if DEBUG
        if let savedNode { services.driver?.paired(nodeID: savedNode) }
        #endif
        await client.start(crew: invite)
        // The queue the engine resumed, or the stored one while no node is paired.
        await mergeOutbound()
        if savedNode == nil {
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
        model.pairedNodeName = appState.pairing.pairedNodeName
        model.pairedNodeNum = appState.pairing.pairedNodeNum
    }

    /// The Keychain is the truth for "which crew"; the client mirrors its name and id into the
    /// pairing (and removes another crew's delivery file) when it starts.
    private func loadInvite() async {
        do {
            invite = try await secrets.loadInvite()
        } catch {
            invite = nil
            logStorage(.secrets, .load, error)
            model.report(error, id: "invite.load", kind: .error, persistent: true)
        }
        if let invite,
           CrewSwitch.staleKeyId(stored: appState.pairing.crewKeyId, inviteKeyId: invite.crewKey.keyId) != nil
        {
            // A different crew in the Keychain: the old crew's texts must not show up under the new one.
            dropCrewData()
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

    /// Adds the client's text records (the engine's, or the stored queue while unpaired) to what the
    /// conversation shows.
    func mergeOutbound() async {
        for message in await client.outbound() { outbound[message.msgId] = message }
        rebuildConversation()
    }

    // MARK: Pairing

    func pair(_ id: String, name: String?) async {
        if context != nil { await unpair() }
        reconnectOfferedFor = nil
        pairAttempt = id
        // No name and no peripheral id: only that a pairing began.
        log.record(.pairingStarted)
        stopScan()
        model.link = .connecting
        model.linkNotice = .none
        #if DEBUG
        services.driver?.paired(nodeID: id)
        #endif
        await client.pair(nodeID: id, name: name)
        await mergeOutbound()
    }

    /// Stops the session and forgets the node. The crew, its texts and the node's PIN stay.
    func unpair() async {
        pairAttempt = nil
        // The client first: once it returns, no event of the old pairing can make a context again.
        await client.unpair()
        if context != nil {
            context = nil
            linkErrorTask?.cancel()
            linkErrorTask = nil
            updateFieldTest()
        }
        reconnectOfferedFor = nil
        resetNodeDerivedState()
        model.link = .notPaired
        #if DEBUG
        services.driver?.paired(nodeID: nil)
        #endif
        await restartLocation()
        await refreshStatus()
    }

    /// Drops the link and connects again on the same session, for a fresh handshake (the Reconnect
    /// banner action). The client keeps the session: a transport has one reader of its events.
    func reconnect() async {
        guard context != nil, !model.setupBusy else { return }
        await client.reconnect()
    }

    /// The pairing ended without `unpair()` (the client stopped it, or a pair replaced it): what the
    /// node showed goes, as after an unpair.
    func dropContext() async {
        guard context != nil else { return }
        context = nil
        linkErrorTask?.cancel()
        linkErrorTask = nil
        updateFieldTest()
        resetNodeDerivedState()
        await restartLocation()
        await refreshStatus()
    }

    /// The crew switch point in the event stream (the client's `.pairingChanged` with a new epoch):
    /// every event before it was the old crew's, every one after it is the new crew's. The old
    /// crew's texts go when another crew (or none) takes over; what the node showed for it goes in
    /// any case. Then the new crew's queue, which its engine resumed without an update.
    func reachedCrewSwitch(_ change: CrewEpochGate.Switch) async {
        if change.leftCrewKeyId != nil {
            dropCrewData()
            // Field-test mode went with the data: its switch and the second phone GPS follow.
            publishCrew()
            updateFieldTest()
        }
        resetCrewNodeState()
        reconnectOfferedFor = nil
        await mergeOutbound()
    }

    /// The crew changes (created, joined, left). What the node showed for the old crew (setup
    /// state, "not configured") is dropped at the switch point, before the new crew's guard check,
    /// which the client runs as soon as it attaches the crew, can arrive.
    func resetCrewNodeState() {
        guard context != nil else { return }
        model.setup = .notStarted
        model.fixGpsApplyIds = nil
        model.setupNote = nil
        model.nodeNeedsSetup = false
        model.textsHeldReason = nil
        model.removeBanners(prefix: "node.")
        model.removeBanners(prefix: "guard.")
        model.removeBanner(id: "sos.channel")
    }

    /// After `client.setCrew`: the new crew's queue, its PIN state and the status.
    func crewSwitched() async {
        await mergeOutbound()
        await refreshPinState()
        await refreshStatus()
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
        await client.stop()
        eventTask?.cancel()
        eventTask = nil
        context = nil
        linkErrorTask?.cancel()
        linkErrorTask = nil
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

    /// The client saved its pairing (through `DemoPairingStore`): it goes into the state file with
    /// the rest of the app's state, and onto the screens.
    func pairingSaved(_ pairing: PairingState) {
        let nodeChanged = pairing.pairedNodeNum != appState.pairing.pairedNodeNum
        appState.pairing = pairing
        persistState()
        // As before the client existed: the card's node name follows a handshake, not an unpair.
        if pairing.pairedPeripheralId != nil {
            model.pairedNodeName = pairing.pairedNodeName
            model.pairedNodeNum = pairing.pairedNodeNum
        }
        publishCrew()
        publishMarks()
        if nodeChanged { Task { await self.refreshPinState() } }
    }

    /// The crew's own data (received texts, member times, our text records, field-test mode) after
    /// leaving it or switching away from it. The pairing is the client's: it saves its crew mirror
    /// itself, so it is kept as it is here.
    func dropCrewData() {
        outbound = [:]
        var next = appState.leavingCrew(clearIncoming: true)
        next.pairing = appState.pairing
        appState = next
        persistState()
    }

    /// A load or save that failed: the file kind and the code of the error, never a path or message.
    func logStorage(_ file: DiagnosticStorageFile, _ operation: DiagnosticStorageOperation, _ error: Error) {
        log.record(.storageFailure(file: file, operation: operation, code: DiagnosticCode(describing: error)))
    }

    func publishCrew() {
        model.sendReadReceipts = appState.sendReadReceipts
        model.fieldTestMode = appState.fieldTestMode
        if let name = appState.pairing.crewName, let keyId = appState.pairing.crewKeyId {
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
            marked: markedNodes, unknown: marksUnknown, pairedNodeNum: appState.pairing.pairedNodeNum,
            pairedNodeName: appState.pairing.pairedNodeName, runActive: runActive)
        model.pairedNodeMarked = MarksWarning.pairedNodeMarked(
            marked: markedNodes, unknown: marksUnknown, pairedNodeNum: appState.pairing.pairedNodeNum,
            runActive: runActive)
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
