import Foundation
import MeshProto
import SwiftProtobuf

/// The one object that talks Meshtastic to a node: handshake, NodeDB, packet send
/// with ack tracking, queue pacing and reconnect. Transport-agnostic: it gets whole
/// `FromRadio` messages from a `MeshTransport` and writes whole `ToRadio` messages.
///
/// A started Session keeps itself alive (its supervisor task holds it): call
/// `stop()` when done.
///
/// One Session per transport: the transport's event stream has a single consumer,
/// and the Session's pump task never cancels it (cancelling an `AsyncStream`
/// consumer ends the stream for good, which would make `start()` after `stop()`
/// impossible).
///
/// Actor re-entrancy: every `await` below is a point where `send`, a timer or
/// another caller can run, so state is re-checked after each one that matters.
public actor Session: PacketSender {
    // MARK: Dependencies

    private let transport: MeshTransport
    private let clock: MeshClock
    private let config: SessionConfig
    private let random: @Sendable () -> Double
    private let idSource: @Sendable () -> UInt32

    // MARK: Lifecycle state

    /// Bumped by `start` and `stop` so a superseded supervisor can tell it is stale.
    private var generation = 0
    /// Connects and backs off; never reads transport events.
    private var supervisor: Task<Void, Never>?
    /// The only reader of `transport.events`; started once, never cancelled.
    private var pump: Task<Void, Never>?
    private var backoffTask: Task<Void, Error>?
    /// Between `start()` and `stop()` (or an `autoReconnect == false` end).
    private var running = false
    /// A connect is in flight or done for the current run: only then is a
    /// `.connected` event believed (anything else is left over from an older link).
    private var connectAttempt = false
    private var linkEnded = false
    private var nextReconnectAtMs: Int64?
    private var linkEndWaiter: CheckedContinuation<Void, Never>?
    /// See `lastConnectError()`.
    private var lastConnectFailure: Error?
    private var sessionState: SessionState = .stopped
    /// The node-restarting hold (spec 13.4): while it is on, every packet to that node is
    /// refused with `nodeRestarting` except the discard reboot. `untilMs` nil: until released;
    /// set: also until then, and dropped when the session leaves `.ready`.
    private struct SendHold: Equatable {
        var node: UInt32
        var untilMs: Int64?
    }
    /// Every change (set, released, dropped at its time or with the link) goes to `holdFanout`, so
    /// `NodeConfigExecutor` can tell the app without polling.
    private var sendHold: SendHold? {
        didSet {
            if sendHold != oldValue {
                holdFanout.yield(())
                resumeOwedRadioClock()
            }
        }
    }
    private var lastSenderState: PacketSenderState = .unavailable
    /// The transport reported `.connected` for the current link.
    private var linkUp = false
    /// Consecutive failures since the last completed handshake.
    private var failureCount = 0
    /// Bumped whenever a link (or its handshake) ends, to retire heartbeat timers.
    private var linkEpoch = 0
    /// The `linkEpoch` the radio's clock was last sent on (rule 17): once per link or in-place
    /// reboot, not again for a config re-read (`refreshConfig`) on the same link.
    private var radioClockEpoch: Int?
    private let setsRadioClock: Bool
    /// The `linkEpoch` whose clock write the restart hold refused: sent once the hold ends on that link.
    private var radioClockOwedEpoch: Int?
    /// Wakes `resumeOwedRadioClock` at a timed hold's end (nothing else marks it).
    private var radioClockTimer: Task<Void, Never>?

    // MARK: Handshake state

    private struct Handshake {
        var nonce: UInt32
        var myInfo: MyNodeInfo?
        var metadata: DeviceMetadata?
        var nodes: [UInt32: MeshNode] = [:]
        var channels: [Int: ChannelSummary] = [:]
        var config = NodeConfigState()
        /// A `position` config section arrived in this dump (else `config.position` is a default).
        var positionSeen = false
    }

    private var handshake: Handshake?
    private var handshakeToken = 0
    private var handshakeTimer: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var lastHeartbeatNonce: UInt32 = 1

    // MARK: Node database

    private var nodeTable: [UInt32: MeshNode] = [:]
    /// The last position attributed to a person from a node, kept apart from `nodeTable` so the
    /// stale-position rule (spec 12 Draft 10) never compares against the NodeDB dump or a packet the
    /// attribution rules refused (PKI, other channels). Dropped with the table at each handshake.
    private var attributedPositions: [AttributedPositionKey: NodePosition] = [:]
    private var mySummary: MyNodeSummary?
    private var channelTable: [ChannelSummary] = []
    /// From the last config dump, plus our own channel writes. Holds PSKs and the
    /// BLE PIN in memory only; never logged or persisted. Nil before a handshake.
    private var configState: NodeConfigState?
    /// The dump behind `configState` carried a `position` section, so its `gps_mode` is real and not
    /// the DISABLED default of an absent section.
    private var positionSectionSeen = false
    /// Admin `set_channel` writes waiting for their QueueStatus, by packet id.
    private var channelWrites: [UInt32: Channel] = [:]
    /// The keys this session acts for (send gate, spec 13.5, Draft 10); `.none`: no gate.
    private var gate: ResolvedSendGate = .none
    /// Draft 10 receive path (spec 15.4, 16.3); nil until the client sets it: Draft 9 behaviour.
    private var receiveContext: ReceiveContext?
    private var keySelector = KeySelector()
    private var recentNative = RecentPacketCache()
    private var counters = ReceiveCounters()

    // MARK: Sending state

    private struct PendingPacket {
        var id: UInt32
        var wantAck: Bool
        var sentAtMs: Int64
        var handedToNode = false
        /// A `Routing` failure came before the node took it: its result was `.failed`, and it waits
        /// only for its QueueStatus, whose outcome still reaches the sender (spec 11; N69): a refusal as
        /// `.rejectedByNode`, res 7 as `.tooLarge` (permanent, spec 6.3); res 0 adds nothing.
        var routingFailed = false
    }

    /// Oldest first, so the cap can drop from the front.
    private var pending: [PendingPacket] = []
    /// Free slots in the node's TX queue from its last QueueStatus; nil = unknown.
    private var freeSlots: Int?
    /// The node's queue length from its last QueueStatus; caps slots given back.
    private var queueMaxlen: Int?

    /// A write whose QueueStatus has not arrived yet. The node's `free` in a later
    /// status does not yet count the writes sent after the one it answers.
    private struct UnansweredWrite {
        var id: UInt32
        var seq: Int
        var sentAtMs: Int64
    }

    /// Oldest first.
    private var unanswered: [UnansweredWrite] = []
    private var nextWriteSeq = 0
    /// Highest `seq` a QueueStatus has answered; an older answer is stale.
    private var highestAnsweredSeq = -1
    private var unansweredExpiryTask: Task<Void, Never>?

    private struct SlotWaiter {
        var id: Int
        /// The packet's `slotReserve`: it may go only while `freeSlots` is above it, capped as in
        /// `isEligible` (or unknown).
        var reserve: Int
        var continuation: CheckedContinuation<Void, Error>
        var timer: Task<Void, Never>?
    }

    /// Oldest first. See `acquireQueueSlot` for the invariants.
    private var slotWaiters: [SlotWaiter] = []
    private var wakeInFlight = false
    private var nextWaiterId = 0

    // Stale-zero probe (see `updateQueueProbe`).
    private var probeTimer: Task<Void, Never>?
    /// Bumped whenever the probe timer is armed or cancelled, so a timer that already fired is ignored.
    private var probeTimerToken = 0
    /// Probes written in the current stall; picks the next wait (`queueProbeDelayMs`). A stall ends
    /// only when a waiter is written or a QueueStatus leaves room above every waiter's reserve
    /// (`restartProbeBackoff`), not when the line empties: with the 30 s wait for a slot every waiter
    /// of a long stall times out and its sender queues again, and the backoff must still reach 60 s.
    private var probeStep = 0
    /// When the next probe of the current stall is due, kept while the line is empty between two
    /// waiters; nil: computed from `probeStep` when the queue next looks stuck.
    private var probeDueAtMs: Int64?
    /// The highest reserve of the waiters seen stuck in the current stall (what "room" means for a
    /// QueueStatus that arrives while nobody waits).
    private var probeStallReserve = 0
    /// The probe written and not answered yet by a QueueStatus of any id, nor expired. At most one.
    private var probeAwaitingAnswer: Int?
    private var probeAnswerTimer: Task<Void, Never>?
    private var probeSerial = 0

    /// FIFO mutex around `transport.send`: the transport call hops off the actor, so
    /// without it two writes could reach the wire in the wrong order.
    private var writeBusy = false

    /// A sender queued for the write lock. Only packet sends can be cancelled while they
    /// wait (`writeControl` keeps its place in line whatever happens).
    private struct WriteWaiter {
        var id: Int
        var continuation: CheckedContinuation<Void, Error>
    }

    private var writeWaiters: [WriteWaiter] = []

    // MARK: Subscribers

    private enum SubscriberKind { case session, sender, packets, positions, holds }

    private struct Fanout<Element: Sendable> {
        private var continuations: [Int: AsyncStream<Element>.Continuation] = [:]
        private var nextId = 0

        mutating func subscribe(
            initial: Element? = nil, onTerminate: @escaping @Sendable (Int) -> Void
        ) -> AsyncStream<Element> {
            subscribe(replaying: initial.map { [$0] } ?? [], onTerminate: onTerminate)
        }

        /// `replaying` goes to the new subscriber only, ahead of anything yielded after this call.
        mutating func subscribe(
            replaying initial: [Element], onTerminate: @escaping @Sendable (Int) -> Void
        ) -> AsyncStream<Element> {
            // Unbounded: a slow consumer must not make us drop a result or a position.
            let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: .unbounded)
            let id = nextId
            nextId += 1
            continuations[id] = continuation
            continuation.onTermination = { _ in onTerminate(id) }
            for element in initial { continuation.yield(element) }
            return stream
        }

        mutating func remove(_ id: Int) { continuations[id] = nil }

        func yield(_ element: Element) {
            for continuation in continuations.values { continuation.yield(element) }
        }

        mutating func finishAll() {
            for continuation in continuations.values { continuation.finish() }
            continuations.removeAll()
        }
    }

    private var sessionFanout = Fanout<SessionEvent>()
    private var senderFanout = Fanout<PacketSenderEvent>()
    private var packetFanout = Fanout<ReceivedPacket>()
    private var positionFanout = Fanout<NodePosition>()
    /// Posts a unit when the restart hold changes or the session state does while one is set.
    private var holdFanout = Fanout<Void>()

    // MARK: Init

    /// `random` feeds the reconnect jitter ([0,1)); `idSource` feeds packet ids and
    /// handshake nonces, so a test can script both. `setsRadioClock`: after each new link, send
    /// the node `clock`'s time (location policy rule 17).
    public init(
        transport: MeshTransport, clock: MeshClock, config: SessionConfig = .init(),
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        idSource: @escaping @Sendable () -> UInt32 = { UInt32.random(in: 1...UInt32.max) },
        setsRadioClock: Bool = false
    ) {
        self.transport = transport
        self.clock = clock
        self.config = config
        self.setsRadioClock = setsRadioClock
        self.random = random
        self.idSource = idSource
    }

    deinit {
        // The pump is left alone on purpose: see the type comment.
        handshakeTimer?.cancel()
        radioClockTimer?.cancel()
        heartbeatTask?.cancel()
        probeTimer?.cancel()
        probeAnswerTimer?.cancel()
        sessionFanout.finishAll()
        senderFanout.finishAll()
        packetFanout.finishAll()
        positionFanout.finishAll()
        holdFanout.finishAll()
    }

    // MARK: Public: lifecycle

    /// Starts connecting and keeps the link up (with backoff) until `stop()`. Idempotent.
    public func start() async {
        guard supervisor == nil else { return }
        generation += 1
        let gen = generation
        running = true
        failureCount = 0
        startPump()
        setState(.connecting)
        supervisor = Task { await self.supervise(generation: gen) }
    }

    /// Disconnects and cancels everything. Pending packets get `.linkLost`.
    /// `start()` works again afterwards.
    public func stop() async {
        generation += 1
        running = false
        connectAttempt = false
        let task = supervisor
        supervisor = nil
        backoffTask?.cancel()
        backoffTask = nil
        resetLinkState()
        linkUp = false
        setState(.stopped)
        failPending(.linkLost)
        linkEndWaiter?.resume()
        linkEndWaiter = nil
        await transport.disconnect()
        // Let the old supervisor finish so it cannot overlap the next `start()`.
        await task?.value
    }

    // MARK: Public: queries

    public func state() -> SessionState { sessionState }

    public func myNode() -> MyNodeSummary? { mySummary }

    /// The current NodeDB, sorted by node number.
    public func nodes() -> [MeshNode] {
        nodeTable.values.sorted { $0.num < $1.num }
    }

    public func channels() -> [ChannelSummary] { channelTable }

    /// The node's configuration as last read (for `NodeConfigExecutor`).
    func nodeConfigState() -> NodeConfigState? { configState }

    /// The node's raw `position.gps_mode` (0 disabled, 1 enabled, 2 not present, other: a value we do
    /// not know) for `NodeGpsState`. Nil unless the session is `.ready` and the last dump carried a
    /// position section: an absent section is not "off". Nothing else of the configuration is public.
    public func nodeGpsModeRaw() -> Int? {
        guard case .ready = sessionState, positionSectionSeen, let configState else { return nil }
        return configState.position.gpsMode.rawValue
    }

    /// The node's `position.position_broadcast_secs` from the last dump, gated like `nodeGpsModeRaw()`
    /// (a node set up before P3-18 may still hold 600, not the plan's 120).
    public func nodePositionBroadcastSecsRaw() -> UInt32? {
        guard case .ready = sessionState, positionSectionSeen, let configState else { return nil }
        return configState.position.positionBroadcastSecs
    }

    /// Re-reads the node's configuration on the live link with a fresh `want_config`
    /// (the firmware restarts its dump without a reboot). Pending packets are kept.
    /// Returns once the request is written; `.handshakeComplete` follows.
    func refreshConfig() async throws {
        guard case .ready = sessionState, linkUp else { throw PacketSendError.notReady }
        await beginHandshake()
    }

    // MARK: Public: streams

    /// Independent per call; the first element is `.state(current)`.
    public func sessionEvents() async -> AsyncStream<SessionEvent> {
        sessionFanout.subscribe(initial: .state(sessionState)) { [weak self] id in
            Task { await self?.removeSubscriber(.session, id) }
        }
    }

    /// Every decoded data packet except routing results.
    public func receivedPackets() async -> AsyncStream<ReceivedPacket> {
        packetFanout.subscribe { [weak self] id in
            Task { await self?.removeSubscriber(.packets, id) }
        }
    }

    /// Every position we learn, mine and friends' (for `NodeLocationSource`), tagged with its
    /// `PositionOrigin`. Independent per call. `replayCurrent`: first every position the current
    /// NodeDB holds (our own node first, then by node number), as `.replayed`, then the live ones.
    /// The replay is taken in the same actor turn as the subscription, so a position is never lost
    /// or seen twice between the two.
    public func positions(replayCurrent: Bool = false) async -> AsyncStream<NodePosition> {
        var replay: [NodePosition] = []
        if replayCurrent {
            let ordered = nodeTable.values.sorted { a, b in a.isMe != b.isMe ? a.isMe : a.num < b.num }
            replay = ordered.compactMap { node in
                guard var position = node.position else { return nil }
                // A live packet's receive time was "now"; `.replayed` has no such fallback, so a
                // packet keeps the rule 10 time it had when it arrived as its fix time: a stamp
                // clamped to the arrival then (none, or implausible) must not read "last seen" now.
                if position.origin == .packet, let checked = position.checkedFixTimeMs(nowMs: position.receivedAtMs),
                   checked > 0 {
                    position.fixTimeMs = checked
                }
                position.origin = .replayed
                return position
            }
        }
        return positionFanout.subscribe(replaying: replay) { [weak self] id in
            Task { await self?.removeSubscriber(.positions, id) }
        }
    }

    /// The error the last connect attempt threw; nil once a connect succeeds. Nothing else touches
    /// it, so a host can still read why pairing failed after the session gave up or was stopped.
    /// A connect superseded by `stop()` (or a new `start()`), or one that threw `CancellationError`,
    /// is not recorded: it is not a reason the node could not be reached.
    public func lastConnectError() -> Error? { lastConnectFailure }

    /// A unit whenever the restart hold may have changed (internal, for `NodeConfigExecutor`'s
    /// status). Independent per call; no initial element.
    func holdChanges() -> AsyncStream<Void> {
        holdFanout.subscribe { [weak self] id in
            Task { await self?.removeSubscriber(.holds, id) }
        }
    }

    // MARK: PacketSender

    public func events() async -> AsyncStream<PacketSenderEvent> {
        senderFanout.subscribe(initial: .state(senderState())) { [weak self] id in
            Task { await self?.removeSubscriber(.sender, id) }
        }
    }

    /// Acts for `crewKey`'s crew from now on (nil: for none). Draft 9 form of `requireGate`: a key is
    /// the client's own personal key (the match is computed with it), nil is no key. Only the channel
    /// name and PSK are kept. Spec 13.5: while channel 0 of the node is not that channel's PRIMARY
    /// channel, `send` refuses PRIVATE_APP and direct packets with `notConfiguredForCrew`; while
    /// it is, a PRIVATE_APP packet on a channel other than 0 with `notCrewChannel`.
    /// A session with no key is not gated (a development tool sending plain text).
    /// Declared `async` like the requirement it witnesses. `PacketSender` has no default for it:
    /// with one, a direct call on a `Session` could resolve to the extension's no-op instead.
    public func requireCrew(_ crewKey: CrewKey?) async {
        await requireGate(crewKey.map { .ownPersonal($0) } ?? .none)
    }

    /// Spec 13.5 (Draft 10): the match is computed with the client's own personal key
    /// (`.ownPersonal`), whichever key sealed a packet; `.crewKeysOnly` (a crew key but no personal
    /// key) never matches; `.none` is not gated. Only the channel name and PSK are kept.
    public func requireGate(_ identity: SendGateIdentity) async {
        gate = ResolvedSendGate(identity)
    }

    /// Whether the personal-channel match holds on the current view of channel 0; nil if the session
    /// holds no key (ungated), false for a crew-keys-only client.
    /// False unless the session is `.ready`: before the first dump, and while a link is down
    /// or restarting, `configState` still holds the previous connection's channels.
    public func crewMatchHolds() -> Bool? {
        switch gate {
        case .none: return nil
        case .crewKeysOnly: return false
        case .ownPersonal(let identity):
            guard case .ready = sessionState, let configState else { return false }
            return configState.matchesCrew(identity)
        }
    }

    /// The gate, the crew-channel rule, the direct-packet rule and the restart hold for `packet` on the
    /// current node state, without writing (the engine's pre-seal check). `send` runs the same rules at
    /// the write, after the size limits.
    public func sendRefusal(for packet: OutgoingPacket) async -> PacketSendError? {
        sendRefusal(packet)
    }

    /// Refuses every packet to `node` with `nodeRestarting` until `releaseSendHold()`, or until
    /// `untilMs` (this session's clock) when given; a timed hold also ends when the session
    /// leaves `.ready`, and is not set at all while it is not ready or `untilMs` has passed
    /// (spec 13.4 "Node restarting"). `NodeConfigExecutor` owns the hold; one executor per session is
    /// assumed (a run of another executor would release an untimed hold as stale). Replaces any hold.
    func holdSends(node: UInt32, untilMs: Int64? = nil) {
        if let untilMs {
            guard case .ready = sessionState, untilMs > clock.nowMs() else {
                sendHold = nil
                return
            }
        }
        sendHold = SendHold(node: node, untilMs: untilMs)
    }

    func releaseSendHold() {
        sendHold = nil
    }

    /// The hold that is on now, if any: a timed one past its time is dropped here.
    func activeSendHold() -> (node: UInt32, untilMs: Int64?)? {
        if let hold = sendHold, let until = hold.untilMs, clock.nowMs() >= until { sendHold = nil }
        return sendHold.map { ($0.node, $0.untilMs) }
    }

    /// Whether our own node is held as restarting now, and until when (nil: until released).
    func nodeRestartInfo() -> (restarting: Bool, untilMs: Int64?) {
        guard let hold = activeSendHold(), hold.node == currentMyNodeNum else { return (false, nil) }
        return (true, hold.untilMs)
    }

    /// Whether a packet written now to our own node is held back (the hold is for that node).
    private var nodeIsRestarting: Bool {
        guard let hold = activeSendHold() else { return false }
        return hold.node == currentMyNodeNum
    }

    public func send(_ packet: OutgoingPacket) async throws -> UInt32 {
        guard case .ready(let myNum) = sessionState else { throw PacketSendError.notReady }
        guard fits(packet, myNodeNum: myNum) else { throw PacketSendError.payloadTooLarge }
        if let refusal = sendRefusal(packet) { throw refusal }
        return try await sendQueued(packet, pinnedNode: nil)
    }

    private func sendQueued(
        _ packet: OutgoingPacket, pinnedNode: UInt32?, exemptFromRestartHold: Bool = false,
        holdsNodeOnWrite: Bool = false
    ) async throws -> UInt32 {
        let woken = try await acquireQueueSlot(reserve: packet.slotReserve)
        return try await write(
            packet, afterSlotWake: woken, pinnedNode: pinnedNode, exemptFromRestartHold: exemptFromRestartHold,
            holdsNodeOnWrite: holdsNodeOnWrite)
    }

    /// `send`, but only while the session is ready on `node` (its `my_node_num`): a packet
    /// meant for our own node must never go out through another node as a remote admin
    /// packet. Checked here and again at the write, after the waits for a queue slot and
    /// the write lock, which is where a link that came back to another node would show.
    ///
    /// `isDiscardReboot`: the one packet the restart hold lets through (spec 13.5). `holdsNodeOnWrite`:
    /// the commit, which starts the restarting period in the same turn as its write, so no packet
    /// queued behind it on the write lock gets out (spec 13.4).
    func send(
        _ packet: OutgoingPacket, expectingNode node: UInt32, isDiscardReboot: Bool = false,
        holdsNodeOnWrite: Bool = false
    ) async throws -> UInt32 {
        guard case .ready(let myNum) = sessionState, myNum == node else { throw PacketSendError.notReady }
        guard fits(packet, myNodeNum: myNum) else { throw PacketSendError.payloadTooLarge }
        if let refusal = sendRefusal(packet, exemptFromRestartHold: isDiscardReboot) { throw refusal }
        return try await sendQueued(
            packet, pinnedNode: node, exemptFromRestartHold: isDiscardReboot, holdsNodeOnWrite: holdsNodeOnWrite)
    }

    /// Spec 6.3, for every port: the node answers `TOO_LARGE` above its broadcast
    /// or direct (PKI) ceiling, and drops a payload above 233 without any answer.
    static func payloadLimit(to: UInt32, myNodeNum: UInt32) -> Int {
        if to == MeshKit.broadcastNode { return MeshKit.maxBroadcastPayloadBytes }
        if to == myNodeNum { return MeshKit.maxToRadioPayloadBytes }
        return MeshKit.maxDirectPayloadBytes
    }

    private func fits(_ packet: OutgoingPacket, myNodeNum: UInt32) -> Bool {
        packet.payload.count <= Self.payloadLimit(to: packet.to, myNodeNum: myNodeNum)
    }

    // MARK: Subscribers and events

    private func removeSubscriber(_ kind: SubscriberKind, _ id: Int) {
        switch kind {
        case .session: sessionFanout.remove(id)
        case .sender: senderFanout.remove(id)
        case .packets: packetFanout.remove(id)
        case .positions: positionFanout.remove(id)
        case .holds: holdFanout.remove(id)
        }
    }

    private func emit(_ event: SessionEvent) {
        sessionFanout.yield(event)
        switch event {
        case .position(let position): positionFanout.yield(position)
        case .packet(let packet): packetFanout.yield(packet)
        default: break
        }
    }

    private func log(_ message: String) {
        emit(.log(message))
    }

    /// The typed twin of `log` for the phone's diagnostic log: a code, a node and an error
    /// code, never the free text (it holds full node ids and the firmware's own log text).
    private func note(_ code: SessionNote.Code, node: UInt32? = nil, error: Error? = nil) {
        emit(.note(SessionNote(code: code, node: node, error: error.map { DiagnosticCode(describing: $0) })))
    }

    private func emitResult(_ id: UInt32, _ outcome: PacketOutcome) {
        senderFanout.yield(.result(packetId: id, outcome: outcome))
    }

    private func senderState() -> PacketSenderState {
        if case .ready(let num) = sessionState { return .ready(myNodeNum: num) }
        return .unavailable
    }

    private func setState(_ new: SessionState) {
        guard new != sessionState else { return }
        // A timed hold ends with the next link loss (spec 13.4): the session leaves `.ready`.
        if case .ready = sessionState, sendHold?.untilMs != nil { sendHold = nil }
        sessionState = new
        emit(.state(new))
        let sender = senderState()
        if sender != lastSenderState {
            lastSenderState = sender
            senderFanout.yield(.state(sender))
        }
        // The hold applies to "our own node": a state change can change what that means.
        if sendHold != nil { holdFanout.yield(()) }
    }

    // MARK: Transport events

    /// The single reader of `transport.events`. Detached so it does not inherit the
    /// actor, and weak so a dropped Session does not stay alive through it.
    private func startPump() {
        guard pump == nil else { return }
        let stream = transport.events
        pump = Task.detached { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.receive(event)
            }
        }
    }

    private func receive(_ event: TransportEvent) async {
        switch event {
        case .state(.connected):
            // Only believed while a connect of the current run is in flight or done.
            guard running, connectAttempt, !linkUp else { return }
            linkUp = true
            await beginHandshake()
        case .state(.disconnected(let reason)):
            // Without a live link it is the echo of an earlier failure or of `stop()`.
            guard linkUp else { return }
            log("link down: \(reason ?? "disconnected")")
            note(.linkDown)
            let reconnectAt = endOfLink()
            linkEnded = true
            nextReconnectAtMs = reconnectAt
            linkEndWaiter?.resume()
            linkEndWaiter = nil
        case .state(.connecting):
            break
        case .fromRadio(let data):
            if linkUp {
                await handleFromRadio(data)
            } else if running {
                log("ignored \(data.count) bytes received before the link was up")
                note(.ignoredBeforeLink)
            }
        case .debugText(let text):
            if linkUp { emit(.debugText(text)) }
        }
    }

    // MARK: Supervisor

    /// Connect, wait for the link to end, back off, repeat. The pump does the
    /// link-end bookkeeping (in `receive`); this only decides when to try again.
    private func supervise(generation gen: Int) async {
        while generation == gen {
            linkEnded = false
            nextReconnectAtMs = nil
            setState(.connecting)
            connectAttempt = true
            var reconnectAt: Int64?
            do {
                try await transport.connect()
                // Cleared even when superseded: the node was reachable.
                lastConnectFailure = nil
                guard generation == gen else { return }
                while !linkEnded, generation == gen {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        linkEndWaiter = continuation
                    }
                }
                guard generation == gen else { return }
                reconnectAt = nextReconnectAtMs
            } catch {
                guard generation == gen else { return }
                if !(error is CancellationError) { lastConnectFailure = error }
                log("connect failed: \(Self.describe(error))")
                note(.connectFailed, error: error)
                connectAttempt = false
                reconnectAt = endOfLink()
            }
            connectAttempt = false
            guard let reconnectAt else {
                // `autoReconnect` is off: the session already read `.stopped`.
                running = false
                supervisor = nil
                return
            }
            let sleeper = Task { [clock] in try await clock.sleep(untilMs: reconnectAt) }
            backoffTask = sleeper
            let slept = await sleeper.result
            guard generation == gen else { return }
            backoffTask = nil
            if case .failure = slept { return }
        }
    }

    /// Cleans up after a drop or failed connect. Returns when to reconnect (absolute clock ms,
    /// read in the same actor turn as `.waitingToReconnect`, so whoever sees that state and moves
    /// the clock by the backoff wakes the timer), or nil when `autoReconnect` is off (the session
    /// is then `.stopped`).
    private func endOfLink() -> Int64? {
        resetLinkState()
        linkUp = false
        guard config.autoReconnect else {
            setState(.stopped)
            failPending(.linkLost)
            return nil
        }
        failureCount += 1
        // State first: PacketSender must read `.unavailable` before any `.linkLost`.
        setState(.waitingToReconnect(attempt: failureCount))
        failPending(.linkLost)
        return clock.nowMs() + config.reconnectDelayMs(attempt: failureCount, random: random())
    }

    /// Forgets everything tied to the current link or handshake. Leaves `linkUp`
    /// alone: an in-place node restart keeps the link.
    private func resetLinkState() {
        linkEpoch += 1
        radioClockOwedEpoch = nil
        radioClockTimer?.cancel()
        radioClockTimer = nil
        handshakeTimer?.cancel()
        handshakeTimer = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        handshake = nil
        freeSlots = nil
        queueMaxlen = nil
        // `configState` stays: the guard must keep assuming an SOS channel until a dump says otherwise.
        channelWrites.removeAll()
        unanswered.removeAll()
        highestAnsweredSeq = -1
        unansweredExpiryTask?.cancel()
        unansweredExpiryTask = nil
        wakeInFlight = false
        let waiters = slotWaiters
        slotWaiters.removeAll()
        for waiter in waiters {
            waiter.timer?.cancel()
            waiter.continuation.resume(throwing: PacketSendError.notReady)
        }
        stopQueueProbe()
    }

    // MARK: Handshake

    private func beginHandshake() async {
        guard linkUp else { return }
        // A new handshake starts the probe over (it also needs a known free count again).
        stopQueueProbe()
        let nonce = makeNonce()
        handshake = Handshake(nonce: nonce)
        handshakeToken += 1
        let token = handshakeToken
        handshakeTimer?.cancel()
        handshakeTimer = Task { [weak self, clock, ms = config.handshakeTimeoutMs] in
            do { try await clock.sleep(forMs: ms) } catch { return }
            await self?.handshakeTimedOut(token: token)
        }
        setState(.handshaking)
        var toRadio = ToRadio()
        toRadio.wantConfigID = nonce
        do {
            try await writeControl(toRadio)
        } catch {
            guard token == handshakeToken, linkUp else { return }
            log("want_config write failed: \(Self.describe(error))")
            note(.wantConfigWriteFailed, error: error)
            await failLink()
        }
    }

    private func handshakeTimedOut(token: Int) async {
        guard token == handshakeToken, handshake != nil, linkUp else { return }
        log("handshake timed out after \(config.handshakeTimeoutMs) ms")
        note(.handshakeTimeout)
        await failLink()
    }

    /// Drops the link on purpose; the transport's `.disconnected` then drives the
    /// normal reconnect path.
    private func failLink() async {
        handshake = nil
        await transport.disconnect()
    }

    /// 69420 and 69421 mean "config only" and "nodes only" to the firmware.
    private func makeNonce() -> UInt32 {
        func usable(_ n: UInt32) -> Bool { n != 0 && n != 69420 && n != 69421 }
        for _ in 0..<64 {
            let n = idSource()
            if usable(n) { return n }
        }
        return 1
    }

    private func handleConfigComplete(_ nonce: UInt32) async {
        guard let hs = handshake else {
            log("ignored config_complete \(nonce): no handshake in progress")
            note(.unexpectedConfigComplete)
            return
        }
        guard nonce == hs.nonce else {
            log("ignored config_complete with nonce \(nonce) (waiting for \(hs.nonce))")
            note(.staleConfigComplete)
            return
        }
        guard let myInfo = hs.myInfo else {
            log("handshake finished without my_info; dropping the link")
            note(.handshakeWithoutMyInfo)
            await failLink()
            return
        }

        let myNum = myInfo.myNodeNum
        var table = hs.nodes
        for key in table.keys { table[key]?.isMe = false }
        var me = table[myNum] ?? MeshNode(num: myNum)
        me.isMe = true
        table[myNum] = me

        nodeTable = table
        attributedPositions = [:]  // a rebooted node's clock may restart; one connection at most
        channelTable = hs.channels.values.sorted { $0.index < $1.index }
        configState = hs.config
        positionSectionSeen = hs.positionSeen
        var hwModel: String?
        if let md = hs.metadata, md.hwModel != .unset {
            hwModel = SessionProtoNames.hardwareModel(md.hwModel)
        } else if let own = me.user?.hwModel, own != "UNSET" {
            hwModel = own
        }
        let firmware = hs.metadata?.firmwareVersion
        let summary = MyNodeSummary(
            nodeNum: myNum, rebootCount: myInfo.rebootCount,
            firmwareVersion: (firmware?.isEmpty == false) ? firmware : nil, hwModel: hwModel)
        mySummary = summary

        handshake = nil
        handshakeTimer?.cancel()
        handshakeTimer = nil
        failureCount = 0
        freeSlots = nil

        emit(.nodesReloaded(nodes()))
        if let position = me.position { emit(.position(position)) }
        emit(.handshakeComplete(summary))
        setState(.ready(myNodeNum: myNum))
        startHeartbeat()
        // An unknown count lets every sender go: waiters parked before a re-read (`refreshConfig`)
        // must not sit until the next QueueStatus or their timeout.
        wakeSlotWaiters()
        scheduleRadioClock(myNodeNum: myNum)
        // A write owed on this link (refused while a re-read ran) goes now, unless a hold still keeps it.
        resumeOwedRadioClock()
    }

    /// The node restarted but the link stayed up: everything we knew about its
    /// queue and our pending packets is gone, so start over on the same link.
    private func handleRebooted() async {
        log("node rebooted in place; restarting the handshake")
        note(.rebootedInPlace)
        resetLinkState()
        // State first: PacketSender must read `.unavailable` before any `.linkLost`.
        setState(.handshaking)
        failPending(.linkLost)
        await beginHandshake()
    }

    // MARK: Radio clock (location policy rule 17)

    /// A radio without a GPS lock has no correct time and stamps its fixes with it, so every new
    /// link sets it from the phone's clock (works offline). In its own task after the handshake:
    /// it queues like any packet, and must neither hold up the pump nor jump the senders woken above.
    private func scheduleRadioClock(myNodeNum: UInt32) {
        guard setsRadioClock, radioClockEpoch != linkEpoch else { return }
        radioClockEpoch = linkEpoch
        let epoch = linkEpoch
        Task { [weak self] in await self?.sendRadioClock(epoch: epoch, node: myNodeNum) }
    }

    /// `set_time_only` to our own node, like `NodeConfigExecutor`'s admin writes (spec 13.4: a local
    /// client needs no session passkey). Best effort: a failure is logged and the link carries on.
    /// The restart hold (a commit's reboot) is usually still on when the link comes back: then the
    /// write waits for the hold to end on this link and is tried again, also when the retry itself
    /// meets a new hold (a commit written while it queued). It cannot spin: each try waits for the
    /// hold's end, and only on this link. Refused `notReady` on the same link (a config re-read is
    /// running), it waits for the re-read to complete.
    ///
    /// It does not wait for an open `NodeConfigExecutor` transaction (between its begin and commit
    /// edit): the session does not know one is open, only the restart hold after the commit. The
    /// write is its own admin message and changes no setting. UNVERIFIED on hardware whether the
    /// firmware applies it inside an open edit.
    private func sendRadioClock(epoch: Int, node: UInt32) async {
        guard epoch == linkEpoch else { return }
        var admin = AdminMessage()
        admin.setTimeOnly = UInt32(clamping: clock.nowMs() / 1000)
        do {
            let packet = OutgoingPacket(
                portNum: Int(PortNum.adminApp.rawValue), payload: try admin.serializedData(), to: node, channel: 0,
                wantAck: false)
            _ = try await send(packet, expectingNode: node)
        } catch {
            if epoch == linkEpoch, case PacketSendError.nodeRestarting? = error as? PacketSendError {
                log("radio clock waits for the restart hold")
                radioClockOwedEpoch = epoch
                resumeOwedRadioClock()
                return
            }
            // Same link, not ready: a config re-read (`refreshConfig`) is running, or leaving `.ready`
            // for it dropped a timed hold just as this was tried. Its completion sends it.
            if epoch == linkEpoch, case PacketSendError.notReady? = error as? PacketSendError {
                log("radio clock waits for the config re-read")
                radioClockOwedEpoch = epoch
                resumeOwedRadioClock()
                return
            }
            log("radio clock not set: \(Self.describe(error))")
        }
    }

    /// Sends an owed clock write once the restart hold on our node is gone, else waits for its end:
    /// a hold change calls this again, and a timed hold arms a timer for its time. Reads `sendHold`
    /// directly: `activeSendHold()` writes it, and its `didSet` comes back here.
    private func resumeOwedRadioClock() {
        guard let owed = radioClockOwedEpoch, owed == linkEpoch, case .ready(let myNum) = sessionState else { return }
        radioClockTimer?.cancel()
        radioClockTimer = nil
        if let hold = sendHold, hold.node == myNum, hold.untilMs.map({ clock.nowMs() < $0 }) ?? true {
            guard let until = hold.untilMs else { return }  // until released: the release calls back
            radioClockTimer = Task { [weak self, clock] in
                do { try await clock.sleep(untilMs: until) } catch { return }
                await self?.resumeOwedRadioClock()
            }
            return
        }
        radioClockOwedEpoch = nil
        Task { [weak self] in await self?.sendRadioClock(epoch: owed, node: myNum) }
    }

    // MARK: Heartbeat

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard config.heartbeatIntervalMs > 0 else { return }
        let epoch = linkEpoch
        heartbeatTask = Task { [weak self, clock, interval = config.heartbeatIntervalMs] in
            while !Task.isCancelled {
                do { try await clock.sleep(forMs: interval) } catch { return }
                guard let self else { return }
                await self.sendHeartbeat(epoch: epoch)
            }
        }
    }

    private func sendHeartbeat(epoch: Int) async {
        guard epoch == linkEpoch, case .ready = sessionState else { return }
        // Due while the queue looks stuck and nothing awaits an answer: this heartbeat is the probe
        // (it takes the next backoff step, and the probe timer restarts from its answer).
        if queueLooksStuck, unanswered.isEmpty, probeAwaitingAnswer == nil {
            cancelProbeTimer()
            await writeQueueProbe()
            return
        }
        var toRadio = ToRadio()
        var heartbeat = Heartbeat()
        heartbeat.nonce = nextHeartbeatNonce()
        toRadio.heartbeat = heartbeat
        do {
            try await writeControl(toRadio)
        } catch {
            log("heartbeat failed: \(Self.describe(error))")
            note(.heartbeatFailed, error: error)
        }
    }

    /// Never 0 or 1, and never the previous one. Firmware 2.7.26 reads nonce 1 as
    /// "broadcast my NodeInfo now", and its nRF52 BLE code drops a ToRadio identical
    /// to the previous write, so a fixed heartbeat would reach the node only once.
    private func nextHeartbeatNonce() -> UInt32 {
        lastHeartbeatNonce = lastHeartbeatNonce >= UInt32.max ? 2 : max(2, lastHeartbeatNonce + 1)
        return lastHeartbeatNonce
    }

    // MARK: Stale-zero probe

    /// Senders wait for a slot, the node's last free count leaves none of them room, and the link
    /// is ready. Firmware 2.7.26 pushes the QueueStatus that would end this only to a phone that is
    /// reading at that moment, so it can be lost (a reconnect, a phone away); and the periodic
    /// heartbeat comes every 5 min. Unknown `freeSlots` is never stuck: every sender may write then.
    private var queueLooksStuck: Bool {
        guard config.queueProbeAfterMs != nil, case .ready = sessionState, linkUp, freeSlots != nil,
              !wakeInFlight, !slotWaiters.isEmpty else { return false }
        return !slotWaiters.contains { isEligible($0.reserve) }
    }

    /// Re-checks the probe after anything that changes the waiters, `freeSlots`, the unanswered
    /// writes or the link. Stuck and nothing awaits a QueueStatus: the probe timer runs, from now
    /// (the condition has held for the whole wait), or for the time kept from earlier in this stall.
    /// Stuck while an answer is due (a write's or the probe's): paused, and the answer or its expiry
    /// re-checks with a fresh wait. Not stuck (a waiter got room, none is left, a wake is in flight):
    /// the timer stops but the stall's backoff stays; a new link or handshake starts it over
    /// (`stopQueueProbe`), and so does the end of the stall (`restartProbeBackoff`). Never writes;
    /// only the timer does.
    private func updateQueueProbe() {
        guard queueLooksStuck else {
            cancelProbeTimer()
            return
        }
        probeStallReserve = max(probeStallReserve, slotWaiters.map(\.reserve).max() ?? 0)
        guard unanswered.isEmpty, probeAwaitingAnswer == nil else {
            cancelProbeTimer()
            probeDueAtMs = nil
            armUnansweredExpiry()  // the writes we wait on must expire even if no waiter armed it
            return
        }
        guard probeTimer == nil else { return }
        if probeDueAtMs == nil {
            guard let delay = config.queueProbeDelayMs(step: probeStep) else { return }
            probeDueAtMs = clock.nowMs() + delay
        }
        guard let due = probeDueAtMs else { return }  // fixed now, not when the task first runs
        probeTimerToken += 1
        let token = probeTimerToken
        probeTimer = Task { [weak self, clock] in
            do { try await clock.sleep(untilMs: due) } catch { return }
            await self?.queueProbeDue(token: token)
        }
    }

    private func cancelProbeTimer() {
        guard let timer = probeTimer else { return }
        timer.cancel()
        probeTimer = nil
        probeTimerToken += 1
    }

    private func queueProbeDue(token: Int) async {
        guard token == probeTimerToken else { return }
        probeTimer = nil
        guard queueLooksStuck, unanswered.isEmpty, probeAwaitingAnswer == nil else {
            updateQueueProbe()
            return
        }
        await writeQueueProbe()
    }

    /// One heartbeat through the periodic heartbeat's path, with a fresh nonce (never 0 or 1: 1
    /// makes the firmware broadcast NodeInfo). Firmware 2.7.26 answers it with one QueueStatus from
    /// its live queue (id 0), with no airtime and no TX slot (firmware notes Q5). Never a slot user:
    /// it waits for no slot and is not in `unanswered`. It awaits its answer until the next
    /// QueueStatus of any id or `unansweredWriteExpiryMs`, and no other probe goes out meanwhile.
    private func writeQueueProbe() async {
        probeSerial += 1
        let serial = probeSerial
        probeStep += 1
        probeDueAtMs = nil
        // Before the write: its answer can be handled while `transport.send` is still returning.
        probeAwaitingAnswer = serial
        let due = clock.nowMs() + config.unansweredWriteExpiryMs
        probeAnswerTimer = Task { [weak self, clock] in
            do { try await clock.sleep(untilMs: due) } catch { return }
            await self?.queueProbeUnanswered(serial: serial)
        }
        let line = "queue probe at free \(freeSlots ?? 0) with \(slotWaiters.count) sender(s) waiting"
        var toRadio = ToRadio()
        var heartbeat = Heartbeat()
        heartbeat.nonce = nextHeartbeatNonce()
        toRadio.heartbeat = heartbeat
        do {
            try await writeControl(toRadio)
            // Only a probe that was written is one: a failed write logs `heartbeat_failed` alone.
            log(line)
            note(.queueProbe)
        } catch {
            log("queue probe failed: \(Self.describe(error))")
            note(.heartbeatFailed, error: error)
            // Not written, so nothing to wait for; the next one follows the backoff.
            guard probeAwaitingAnswer == serial else { return }
            clearProbeAnswer()
            updateQueueProbe()
        }
    }

    private func queueProbeUnanswered(serial: Int) {
        guard probeAwaitingAnswer == serial else { return }
        probeAnswerTimer = nil
        probeAwaitingAnswer = nil
        updateQueueProbe()
    }

    private func clearProbeAnswer() {
        probeAwaitingAnswer = nil
        probeAnswerTimer?.cancel()
        probeAnswerTimer = nil
    }

    /// Link down, `stop()` or a new handshake: the probe starts over from scratch.
    private func stopQueueProbe() {
        restartProbeBackoff()
        clearProbeAnswer()
    }

    /// The stall is over (or the link is new): the next stall probes after `queueProbeAfterMs` again.
    /// A probe still awaiting its answer is left alone. The caller re-checks (`updateQueueProbe`).
    private func restartProbeBackoff() {
        probeStep = 0
        probeDueAtMs = nil
        probeStallReserve = 0
        cancelProbeTimer()
    }

    // MARK: Inbound

    private func handleFromRadio(_ data: Data) async {
        let message: FromRadio
        do {
            message = try FromRadio(serializedBytes: data)
        } catch {
            log("malformed FromRadio (\(data.count) bytes): \(error)")
            note(.malformedFromRadio, error: error)
            return
        }
        switch message.payloadVariant {
        case .packet(let packet)?:
            handle(packet: packet)
        case .myInfo(let info)?:
            if handshake != nil {
                handshake?.myInfo = info
            } else {
                log("ignored my_info outside a handshake")
                note(.ignoredMyInfo)
            }
        case .nodeInfo(let info)?:
            handle(nodeInfo: info)
        case .channel(let channel)?:
            handle(channel: channel)
        case .metadata(let metadata)?:
            if handshake != nil { handshake?.metadata = metadata }
        case .configCompleteID(let nonce)?:
            await handleConfigComplete(nonce)
        case .rebooted(let flag)?:
            if flag { await handleRebooted() }
        case .queueStatus(let status)?:
            handle(queueStatus: status)
        case .logRecord(let record)?:
            log("node log [\(record.level)] \(record.source): \(record.message)")
            note(.nodeLogRecord)
        case .config(let config)?:
            handle(config: config)
        case .moduleConfig(let module)?:
            if case .telemetry(let telemetry)? = module.payloadVariant {
                updateConfigState { $0.telemetry = telemetry }
            }
        case .fileInfo?:
            break
        case nil:
            log("empty FromRadio")
            note(.emptyFromRadio)
        default:
            break
        }
    }

    private var currentMyNodeNum: UInt32? {
        handshake?.myInfo?.myNodeNum ?? mySummary?.nodeNum
    }

    /// A NodeDB record from the node: staged during a handshake, live otherwise.
    private func handle(nodeInfo info: NodeInfo) {
        guard info.num != 0 else { return }
        let now = clock.nowMs()
        if info.hasUser, info.num == currentMyNodeNum {
            updateConfigState {
                $0.owner = info.user
                $0.hasOwner = true
            }
        }
        if handshake != nil {
            var node = handshake?.nodes[info.num] ?? MeshNode(num: info.num)
            node.apply(nodeInfo: info, receivedAtMs: now, origin: .nodeInfo)
            handshake?.nodes[info.num] = node
            return
        }
        var node = nodeTable[info.num] ?? MeshNode(num: info.num, isMe: info.num == currentMyNodeNum)
        let fix = node.apply(nodeInfo: info, receivedAtMs: now, origin: .nodeInfo)
        nodeTable[info.num] = node
        emit(.nodeUpdated(node))
        if let fix { emit(.position(fix)) }
    }

    /// Only the sections NodeConfig checks are kept: `security` carries the node's
    /// private key and `network` the Wi-Fi password, and neither is ever stored.
    private func handle(config: Config) {
        switch config.payloadVariant {
        case .device(let c)?: updateConfigState { $0.device = c }
        case .lora(let c)?: updateConfigState { $0.lora = c }
        case .position(let c)?:
            updateConfigState { $0.position = c }
            if handshake != nil { handshake?.positionSeen = true } else if configState != nil { positionSectionSeen = true }
        case .bluetooth(let c)?: updateConfigState { $0.bluetooth = c }
        default: break
        }
    }

    /// Staged during a handshake (the dump replaces the live copy), live otherwise.
    private func updateConfigState(_ change: (inout NodeConfigState) -> Void) {
        if handshake != nil {
            change(&handshake!.config)
        } else if configState != nil {
            change(&configState!)
        }
    }

    private func handle(channel: Channel) {
        let summary = ChannelSummary(
            index: Int(channel.index), role: SessionProtoNames.channelRole(channel.role),
            name: channel.hasSettings ? channel.settings.name : "",
            hasPsk: channel.hasSettings && !channel.settings.psk.isEmpty)
        if (0...7).contains(summary.index) { updateConfigState { $0.channels[summary.index] = channel } }
        if handshake != nil {
            handshake?.channels[summary.index] = summary
        } else if let i = channelTable.firstIndex(where: { $0.index == summary.index }) {
            channelTable[i] = summary
        } else {
            channelTable.append(summary)
            channelTable.sort { $0.index < $1.index }
        }
    }

    /// Applies `change` to the live entry, and to the staged one during a handshake
    /// (which will replace the live table), creating either if needed.
    private func updateNode(_ num: UInt32, _ change: (inout MeshNode) -> Void) -> MeshNode? {
        guard num != 0 else { return nil }
        var live = nodeTable[num] ?? MeshNode(num: num, isMe: num == currentMyNodeNum)
        change(&live)
        nodeTable[num] = live
        if handshake != nil {
            var staged = handshake?.nodes[num] ?? MeshNode(num: num)
            change(&staged)
            handshake?.nodes[num] = staged
        }
        return live
    }

    // MARK: Receive context (Draft 10)

    /// Replaces the keys, registry and own uid used to attribute received packets (spec 15.4,
    /// 16.3); effective from the next packet. Before the first call a packet the node did not
    /// decode is ignored and nothing is attributed (Draft 9). A roster announce never reaches here:
    /// only the host sets the registry.
    public func setReceiveContext(_ context: ReceiveContext) {
        receiveContext = context
        keySelector = KeySelector(keys: context.keys, registry: context.registry)
    }

    /// What the receive path dropped so far; for tests and diagnostics.
    public func receiveCounters() -> ReceiveCounters { counters }

    /// Spec 15.4 and 16.3: key selection for an encrypted packet, attribution for the rest, then the
    /// native-port policy of spec 12 (Draft 10). Without a receive context it is the Draft 9 path.
    private func handle(packet p: MeshPacket) {
        guard let context = receiveContext else {
            guard case .decoded(let data)? = p.payloadVariant else {
                ignoreUndecoded(p)
                return
            }
            process(p, data: data, attribution: nil, attributedTo: nil, nativePolicy: false)
            return
        }
        let ownNode = context.ownUid.flatMap { uid in currentMyNodeNum.map { OwnNode(nodeNum: $0, uid: uid) } }
        switch p.payloadVariant {
        case .decoded(let data)?:
            // Routing results only resolve our own pending packets by request id; they carry no
            // person's data, so they stay outside attribution (an ack from a friend's node is not
            // "from a registered node").
            if data.portnum == .routingApp, !p.pkiEncrypted {
                process(p, data: data, attribution: nil, attributedTo: nil, nativePolicy: false)
                return
            }
            let header = ReceivedPacketHeader(
                from: p.from, decoded: true, channel: p.channel, pkiEncrypted: p.pkiEncrypted)
            let result: AttributionResult
            if p.pkiEncrypted || p.channel != 0 {
                result = Attribution.attribute(
                    header, own: ownNode ?? OwnNode(nodeNum: 0, uid: ""), registry: context.registry, personalMatch: false)
            } else if let ownNode {
                result = Attribution.attribute(
                    header, own: ownNode, registry: context.registry, personalMatch: crewMatchHolds() == true)
            } else {
                result = .unboundNode  // no own person, so no personal channel (16.3)
            }
            switch result {
            case .owner(let uid):
                process(p, data: data, attribution: .person(uid: uid, viaChannelKey: false), attributedTo: uid, nativePolicy: true)
            case .notAttributed, .needsKeySelection:
                process(p, data: data, attribution: .notAttributed, attributedTo: nil, nativePolicy: false)
            case .unboundNode:
                dropUnbound(p, warnable: false)
            }
        case .encrypted(let bytes)? where !p.pkiEncrypted && !bytes.isEmpty:
            keySelector.own = ownNode
            let selected = keySelector.select(
                EncryptedChannelPacket(from: p.from, id: p.id, channel: p.channel, encrypted: bytes))
            switch selected {
            case .noKey:
                counters.noKey += 1
            case .unboundNode(let info):
                dropUnbound(p, warnable: !info.warnableOwners.isEmpty)
            case .ok(let found):
                guard found.portnum <= UInt64(Int32.max) else { return }  // no such port: dropped
                var data = DataMessage()
                data.portnum = PortNum(rawValue: Int(found.portnum)) ?? .UNRECOGNIZED(Int(found.portnum))
                data.payload = found.payload
                process(
                    p, data: data, attribution: .person(uid: found.owner, viaChannelKey: true),
                    attributedTo: found.owner, nativePolicy: true)
            }
        default:
            ignoreUndecoded(p)
        }
    }

    private func ignoreUndecoded(_ p: MeshPacket) {
        log("ignored packet \(p.id) from \(SessionProtoNames.hex(p.from)): not decoded by the node")
        note(.ignoredPacket, node: p.from)
    }

    /// Dropped before anything else (spec 16.3): no NodeDB entry, no event, no window.
    private func dropUnbound(_ p: MeshPacket, warnable: Bool) {
        counters.unboundNode += 1
        log("dropped packet from \(SessionProtoNames.hex(p.from)): node not registered to the key's owner")
        note(.unboundNode, node: p.from)
        if warnable { note(.unboundNodeWarnable, node: p.from) }
    }

    /// `nativePolicy`: the packet is attributed to a person, so only the ports of spec 12 (Draft 10)
    /// act (POSITION_APP, NODEINFO_APP, TELEMETRY_APP, and PRIVATE_APP for the engine), a decrypted
    /// repeat and a position older than the stored one are dropped, and the NodeDB position records
    /// whose it is.
    private func process(
        _ p: MeshPacket, data: DataMessage, attribution: PacketAttribution?, attributedTo: String?, nativePolicy: Bool
    ) {
        let now = clock.nowMs()
        if nativePolicy {
            switch data.portnum {
            case .positionApp, .nodeinfoApp, .telemetryApp, .privateApp: break
            default: return
            }
            if case .person(_, true)? = attribution, recentNative.isRepeat(from: p.from, id: p.id, nowMs: now) {
                counters.repeated += 1
                return
            }
        }
        let received = ReceivedPacket(
            from: p.from, to: p.to, id: p.id, channel: p.channel, portNum: data.portnum.rawValue,
            payload: data.payload, hopLimit: p.hopLimit, hopStart: p.hopStart, rxSnr: p.rxSnr,
            rxRssi: p.rxRssi, receivedAtMs: now, isFromMe: p.from != 0 && p.from == currentMyNodeNum,
            attribution: attribution)

        var position: NodePosition?
        var user: MeshUser?
        var metrics: DeviceMetrics?
        switch data.portnum {
        case .positionApp:
            do {
                let decoded = try Position(serializedBytes: data.payload)
                position = NodePosition(nodeNum: p.from, position: decoded, receivedAtMs: now, origin: .packet)
                position?.attributedTo = attributedTo
                if nativePolicy, let fresh = position, let owner = attributedTo {
                    let key = AttributedPositionKey(node: p.from, owner: owner)
                    if let stored = attributedPositions[key], Self.isOlder(fresh, than: stored) {
                        counters.stalePosition += 1
                        return
                    }
                    // A stamp far ahead of the clock (a malleable replay, a jumped node clock) would
                    // freeze every genuine position after it, so it is never the baseline; one
                    // inside the tolerance is, but `isOlder` caps it at its arrival time.
                    if !Self.stampsAhead(fresh, nowMs: now) { attributedPositions[key] = fresh }
                }
                if position == nil {
                    log("ignored position without a fix from \(SessionProtoNames.hex(p.from))")
                    note(.positionWithoutFix, node: p.from)
                }
            } catch {
                log("undecodable POSITION_APP from \(SessionProtoNames.hex(p.from)): \(error)")
                note(.undecodablePosition, node: p.from, error: error)
            }
        case .nodeinfoApp:
            do {
                user = MeshUser(try User(serializedBytes: data.payload))
            } catch {
                log("undecodable NODEINFO_APP from \(SessionProtoNames.hex(p.from)): \(error)")
                note(.undecodableNodeInfo, node: p.from, error: error)
            }
        case .telemetryApp:
            do {
                let telemetry = try Telemetry(serializedBytes: data.payload)
                if case .deviceMetrics(let m)? = telemetry.variant { metrics = m }
            } catch {
                log("undecodable TELEMETRY_APP from \(SessionProtoNames.hex(p.from)): \(error)")
                note(.undecodableTelemetry, node: p.from, error: error)
            }
        default:
            break
        }

        let updated = updateNode(p.from) { node in
            node.lastHeardMs = p.rxTime != 0 ? Int64(p.rxTime) * 1000 : now
            // Locally generated packets carry no radio metrics: do not record 0 dB.
            if p.rxSnr != 0 || p.rxRssi != 0 { node.snr = p.rxSnr }
            if let hops = received.hopsAway { node.hopsAway = hops }
            if let position { node.position = position }
            if let user { node.user = user }
            if let metrics { node.apply(deviceMetrics: metrics) }
        }
        if let updated { emit(.nodeUpdated(updated)) }

        if data.portnum == .routingApp {
            handleRouting(from: p, data: data)
            return
        }
        if let position { emit(.position(position)) }
        emit(.packet(received))
    }

    private struct AttributedPositionKey: Hashable {
        let node: UInt32
        let owner: String
    }

    /// True when a stamp inside the position is later than the position clock tolerance ahead of now.
    /// Not the envelope's 10-minute skew bound: AES-CTR is malleable, so an outsider can move a
    /// recorded position's stamp a few minutes ahead, and as a baseline it would drop every genuine
    /// position until the clock caught up.
    private static func stampsAhead(_ position: NodePosition, nowMs: Int64) -> Bool {
        let limit = nowMs + NodePosition.stampFutureToleranceMs
        return (position.gpsTimestampMs ?? 0) > limit || position.fixTimeMs > limit
    }

    /// Spec 12 (Draft 10): prefer the newest timestamp carried inside the payload, so a replayed
    /// older position does not move a marker. Compares the GPS stamps if both have one, else the
    /// fix times; with nothing to compare it is not older. A stored stamp counts only up to the
    /// moment it arrived (`receivedAtMs`): a baseline stamped ahead (within the 60 s tolerance,
    /// e.g. a recorded packet with a bit-flipped time) must not block genuine positions stamped
    /// after it arrived, or one such packet a minute would freeze the person's marker for good.
    private static func isOlder(_ new: NodePosition, than stored: NodePosition) -> Bool {
        if let a = new.gpsTimestampMs, let b = stored.gpsTimestampMs { return a < min(b, stored.receivedAtMs) }
        if new.fixTimeMs > 0, stored.fixTimeMs > 0 { return new.fixTimeMs < min(stored.fixTimeMs, stored.receivedAtMs) }
        return false
    }

    // MARK: Routing results and queue status

    private func handleRouting(from p: MeshPacket, data: DataMessage) {
        let routing: Routing
        do {
            routing = try Routing(serializedBytes: data.payload)
        } catch {
            log("undecodable ROUTING_APP from \(SessionProtoNames.hex(p.from)): \(error)")
            note(.undecodableRouting, node: p.from, error: error)
            return
        }
        switch routing.variant {
        case .routeRequest?, .routeReply?:
            log("ignored route discovery message from \(SessionProtoNames.hex(p.from))")
            note(.ignoredRouteDiscovery, node: p.from)
            return
        default:
            break
        }
        let id = data.requestID
        prunePending()
        // Known and already failed, waiting only for its QueueStatus (N69): not "unknown" in diagnostics.
        if id != 0, pending.contains(where: { $0.id == id && $0.routingFailed }) {
            log("routing result for packet \(id) from \(SessionProtoNames.hex(p.from)) ignored: already failed")
            return
        }
        guard id != 0, let index = pending.firstIndex(where: { $0.id == id }) else {
            log("routing result for unknown packet \(id) from \(SessionProtoNames.hex(p.from))")
            note(.unknownRoutingResult, node: p.from)
            return
        }
        let reason = routing.errorReason
        if reason == .none {
            let entry = pending[index]
            if entry.wantAck { pending.remove(at: index) }
            emitResult(id, .heardOnMesh)
        } else if reason == .tooLarge, p.from != 0, p.from == currentMyNodeNum {
            // Our own node will never take this payload: permanent (spec 6.3). Whichever of
            // this and `QueueStatus.res` 7 comes second finds nothing pending and is ignored.
            pending.remove(at: index)
            emitResult(id, .tooLarge)
        } else {
            // Not taken by the node yet: its QueueStatus may still refuse it, which restores a receipts
            // envelope and refunds a text's attempt (spec 11), so it is kept until then (N69).
            if pending[index].handedToNode {
                pending.remove(at: index)
            } else {
                pending[index].routingFailed = true
            }
            emitResult(id, .failed(code: reason.rawValue, name: SessionProtoNames.routingError(reason)))
        }
    }

    private func handle(queueStatus q: QueueStatus) {
        // Any status answers the probe: it is built from the node's live queue.
        clearProbeAnswer()
        expireUnanswered()
        queueMaxlen = Int(q.maxlen)
        // The node's `free` was true when the packet it answers arrived; writes
        // sent after that one are already on the wire but not counted in it.
        // An answer older than one already seen is stale and says nothing new.
        if let answered = unanswered.first(where: { $0.id == q.meshPacketID }), q.meshPacketID != 0 {
            unanswered.removeAll { $0.id == answered.id }
            if answered.seq > highestAnsweredSeq {
                highestAnsweredSeq = answered.seq
                let later = unanswered.filter { $0.seq > answered.seq }.count
                freeSlots = max(0, Int(q.free) - later)
            }
        } else {
            freeSlots = max(0, Int(q.free) - unanswered.count)
        }
        if unanswered.isEmpty {
            unansweredExpiryTask?.cancel()
            unansweredExpiryTask = nil
        }
        // Room above every reserve of the stall, waiting now or earlier in it: the stall ended.
        if isEligible(max(probeStallReserve, slotWaiters.map(\.reserve).max() ?? 0)) { restartProbeBackoff() }
        emit(.queueStatus(free: Int(q.free), maxlen: Int(q.maxlen)))
        if q.meshPacketID != 0, let channel = channelWrites.removeValue(forKey: q.meshPacketID), q.res == 0 {
            applyChannelWrite(channel)
        }
        prunePending()
        if q.meshPacketID != 0, let index = pending.firstIndex(where: { $0.id == q.meshPacketID }) {
            let id = q.meshPacketID
            if q.res == 0 {
                if pending[index].routingFailed {
                    pending.remove(at: index)  // taken after all: its result was the routing failure
                } else if !pending[index].handedToNode {
                    pending[index].handedToNode = true
                    if !pending[index].wantAck { pending.remove(at: index) }
                    emitResult(id, .handedToNode)
                }
            } else if q.res == Int32(Routing.Error.tooLarge.rawValue) {
                // `Router::send`'s TOO_LARGE, usually before the routing packet: not a refusal (spec 6.3).
                pending.remove(at: index)
                emitResult(id, .tooLarge)
            } else {
                pending.remove(at: index)
                emitResult(id, .rejectedByNode(code: Int(q.res)))
            }
        }
        wakeSlotWaiters()  // also re-checks the probe
    }

    /// Writes the node never answered stop counting, and give their slot back.
    private func expireUnanswered() {
        let cutoff = clock.nowMs() - config.unansweredWriteExpiryMs
        let expired = unanswered.filter { $0.sentAtMs <= cutoff }
        guard !expired.isEmpty else { return }
        unanswered.removeAll { $0.sentAtMs <= cutoff }
        // Older than an answer already seen: that status's `free` counted it, and
        // our estimate was rebuilt from it, so there is nothing to give back.
        for entry in expired where entry.seq > highestAnsweredSeq { releaseSlot() }
        wakeSlotWaiters()
    }

    /// While senders wait on a full queue, the unanswered writes that may be the
    /// reason need a timer: nothing else would ever re-check them.
    private func armUnansweredExpiry() {
        guard unansweredExpiryTask == nil, !slotWaiters.isEmpty, let oldest = unanswered.first else { return }
        // Absolute, fixed in this turn: a clock move before the task first runs cannot delay it.
        let deadline = oldest.sentAtMs + config.unansweredWriteExpiryMs
        let epoch = linkEpoch
        unansweredExpiryTask = Task { [weak self, clock] in
            do { try await clock.sleep(untilMs: deadline) } catch { return }
            await self?.unansweredExpiryFired(epoch: epoch)
        }
    }

    private func unansweredExpiryFired(epoch: Int) {
        guard epoch == linkEpoch else { return }
        unansweredExpiryTask = nil
        expireUnanswered()
        armUnansweredExpiry()
    }

    /// Drops entries nobody will ever answer, so `pending` cannot grow forever.
    private func prunePending() {
        let cutoff = clock.nowMs() - config.pendingResultExpiryMs
        pending.removeAll { $0.sentAtMs < cutoff }
    }

    // MARK: Channel writes and the direct-packet guard (spec 13.5)

    /// The send gate, the crew-channel rule, then the direct-packet rule (spec 13.5), on the
    /// node state as it is now. The first covers every PRIVATE_APP and direct packet while
    /// channel 0 is not the crew's; the second a PRIVATE_APP packet on a channel other than 0
    /// once it is (the SOS channel is public); the third direct packets, which the firmware
    /// may re-route to the channel their destination was last heard on, which can be the
    /// public SOS channel. Last, every packet while the node is restarting (the restart hold),
    /// except the discard reboot.
    private func sendRefusal(_ packet: OutgoingPacket, exemptFromRestartHold: Bool = false) -> PacketSendError? {
        let target: SendGateTarget
        if packet.to == MeshKit.broadcastNode {
            target = .broadcast
        } else if packet.to == currentMyNodeNum {
            target = .own
        } else {
            target = .other
        }
        let restarting = !exemptFromRestartHold && nodeIsRestarting
        // No dump yet: no slot 0, so no match; the direct rule never fired without a state.
        guard let state = configState ?? (gate == .none ? nil : NodeConfigState()) else {
            return restarting ? .nodeRestarting : nil
        }
        return state.sendRefusal(
            gate: gate, portNum: packet.portNum, target: target, channel: packet.channel,
            nodeRestarting: restarting)
    }

    /// The channel an admin `set_channel` to our own node writes, if that is what this is.
    private func adminChannelWrite(_ packet: OutgoingPacket) -> Channel? {
        guard packet.portNum == PortNum.adminApp.rawValue, packet.to == currentMyNodeNum,
              let admin = try? AdminMessage(serializedBytes: packet.payload),
              case .setChannel(let channel)? = admin.payloadVariant,
              (0...7).contains(channel.index) else { return nil }
        return channel
    }

    private func applyChannelWrite(_ channel: Channel) {
        guard configState != nil else { return }
        let index = Int(channel.index)
        configState?.channels[index] = channel
        let summary = ChannelSummary(
            index: index, role: SessionProtoNames.channelRole(channel.role),
            name: channel.hasSettings ? channel.settings.name : "",
            hasPsk: channel.hasSettings && !channel.settings.psk.isEmpty)
        if let i = channelTable.firstIndex(where: { $0.index == index }) {
            channelTable[i] = summary
        } else {
            channelTable.append(summary)
            channelTable.sort { $0.index < $1.index }
        }
    }

    /// `OutgoingPacket.priority` when set, else `.reliable` with `want_ack` and `.default` without.
    static func meshPriority(_ packet: OutgoingPacket) -> MeshPacket.Priority {
        switch packet.priority {
        case .default?: return .default
        case .reliable?: return .reliable
        case .high?: return .high
        case nil: return packet.wantAck ? .reliable : .default
        }
    }

    private func failPending(_ outcome: PacketOutcome) {
        // A packet that already failed on routing keeps that result (it only waited for a refusal).
        let entries = pending.filter { !$0.routingFailed }
        pending.removeAll()
        for entry in entries { emitResult(entry.id, outcome) }
    }

    // MARK: Outbound

    /// Waits until the node's queue has room for a packet with `reserve` (`isEligible`), then
    /// reserves one slot. Returns true if it had to wait, in which case the caller must pass that
    /// on to `acquireWriteLock(settlesWake:)`.
    ///
    /// Invariants of the slot line (`slotWaiters`, `wakeInFlight`):
    /// - a waiter is resumed exactly once, in the actor turn that removes it from the line
    ///   (`wakeSlotWaiters`, `expireSlotWaiter`, `cancelSlotWaiter`, `resetLinkState`);
    /// - at most one woken waiter has not yet queued for the write lock (`wakeInFlight`), and
    ///   that one always settles it (queued, refused or cancelled), or the chain would stall;
    /// - every change that can give room calls `wakeSlotWaiters`, so while no wake is in flight
    ///   no waiter in the line is eligible (a completed handshake makes the count unknown and
    ///   wakes them too);
    /// - a newcomer skips the line only if it is eligible, no waiter is, and no wake is in flight:
    ///   it never passes an eligible waiter, so the line is FIFO among the senders that have room.
    private func acquireQueueSlot(reserve: Int) async throws -> Bool {
        expireUnanswered()
        if !wakeInFlight, isEligible(reserve), !slotWaiters.contains(where: { isEligible($0.reserve) }) {
            reserveSlot()
            return false
        }
        let waiterId = nextWaiterId
        nextWaiterId += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let timer = Task { [weak self, clock, ms = config.queueWaitTimeoutMs] in
                    do { try await clock.sleep(forMs: ms) } catch { return }
                    await self?.expireSlotWaiter(waiterId)
                }
                slotWaiters.append(SlotWaiter(id: waiterId, reserve: reserve, continuation: continuation, timer: timer))
                armUnansweredExpiry()
                updateQueueProbe()
            }
        } onCancel: {
            Task { await self.cancelSlotWaiter(waiterId) }
        }
        return true
    }

    /// Taken before the write, not after: a concurrent `send` must see this slot as
    /// gone, and the node's own QueueStatus then overrides the estimate.
    private func reserveSlot() {
        if let free = freeSlots { freeSlots = max(0, free - 1) }
    }

    /// Gives a reserved slot back and offers it to the next waiter: a write that exits early
    /// (gate refusal, not ready, too large, transport error) must not strand the waiters
    /// behind it until the next QueueStatus.
    private func releaseSlot() {
        if let free = freeSlots { freeSlots = min(free + 1, queueMaxlen ?? Int.max) }
        wakeSlotWaiters()
    }

    /// Whether a packet with `reserve` may take a slot now: the free count is unknown (as before
    /// reserves existed), or above the reserve (reserve 0: any free slot). The reserve is capped at
    /// a quarter of the node's queue length, so a node with a short queue (4 slots or fewer) still
    /// takes tracked sends instead of blocking them for good; a 16-slot node keeps the full 4.
    private func isEligible(_ reserve: Int) -> Bool {
        guard let free = freeSlots else { return true }
        let cap = queueMaxlen.flatMap { $0 > 0 ? $0 / 4 : nil } ?? reserve  // maxlen 0: unknown, no cap
        return free > max(0, min(reserve, cap))
    }

    /// Wakes the oldest waiter that has room (an eligible waiter passes one whose reserve is not
    /// met), one at a time. Resumed tasks are not guaranteed to run in the order they were resumed,
    /// so the next waiter is only woken once this one has taken its place in the write queue
    /// (`slotWakeSettled`), and is then judged against the count less the slot this one took.
    private func wakeSlotWaiters() {
        defer { updateQueueProbe() }
        guard !wakeInFlight, let index = slotWaiters.firstIndex(where: { isEligible($0.reserve) }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.timer?.cancel()
        reserveSlot()
        wakeInFlight = true
        waiter.continuation.resume()
    }

    private func slotWakeSettled() {
        guard wakeInFlight else { return }
        wakeInFlight = false
        wakeSlotWaiters()
    }

    private func expireSlotWaiter(_ id: Int) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.continuation.resume(throwing: PacketSendError.transportFailed("node queue full"))
        updateQueueProbe()
    }

    private func cancelSlotWaiter(_ id: Int) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.timer?.cancel()
        waiter.continuation.resume(throwing: CancellationError())
        updateQueueProbe()
    }

    /// `settlesWake`: the caller was just woken from the slot queue, and its place in
    /// line is fixed as soon as this call has queued, so the next waiter may go (also when
    /// it is cancelled instead of queued, or the chain would stall).
    /// `cancellable`: a packet send that is cancelled while it waits leaves the line and
    /// throws; the caller then gives its slot back. Control writes are never cancelled.
    private func acquireWriteLock(settlesWake: Bool = false, cancellable: Bool = false) async throws {
        if !writeBusy {
            writeBusy = true
            if settlesWake { slotWakeSettled() }
            return
        }
        let waiterId = nextWaiterId
        nextWaiterId += 1
        guard cancellable else {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                writeWaiters.append(WriteWaiter(id: waiterId, continuation: continuation))
                if settlesWake { slotWakeSettled() }
            }
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if settlesWake { slotWakeSettled() }
                // Cancelled before the handler's hop could find us in the line.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                writeWaiters.append(WriteWaiter(id: waiterId, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWriteWaiter(waiterId) }
        }
    }

    private func cancelWriteWaiter(_ id: Int) {
        guard let index = writeWaiters.firstIndex(where: { $0.id == id }) else { return }
        writeWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func releaseWriteLock() {
        if writeWaiters.isEmpty {
            writeBusy = false
        } else {
            writeWaiters.removeFirst().continuation.resume()  // ownership passes straight on
        }
    }

    /// Writes a handshake or heartbeat message, in order with packet writes.
    private func writeControl(_ toRadio: ToRadio) async throws {
        let bytes = try toRadio.serializedData()
        try await acquireWriteLock()
        defer { releaseWriteLock() }
        try await transport.send(bytes)
    }

    /// `pinnedNode`: the write is for our own node and must not go out through another one.
    private func write(
        _ packet: OutgoingPacket, afterSlotWake: Bool, pinnedNode: UInt32?, exemptFromRestartHold: Bool = false,
        holdsNodeOnWrite: Bool = false
    ) async throws -> UInt32 {
        do {
            try await acquireWriteLock(settlesWake: afterSlotWake, cancellable: true)
        } catch {
            releaseSlot()
            throw error
        }
        defer { releaseWriteLock() }
        // Time passed while we queued: the link may be gone, or now lead to another node.
        guard case .ready(let myNum) = sessionState, pinnedNode == nil || pinnedNode == myNum else {
            releaseSlot()
            throw PacketSendError.notReady
        }
        guard fits(packet, myNodeNum: myNum) else {
            releaseSlot()
            throw PacketSendError.payloadTooLarge
        }
        // An SOS channel may have appeared, or channel 0 changed, while this packet waited.
        if let refusal = sendRefusal(packet, exemptFromRestartHold: exemptFromRestartHold) {
            releaseSlot()
            throw refusal
        }
        prunePending()
        let id = makeUniquePacketId()
        guard id != 0 else {
            releaseSlot()
            throw PacketSendError.transportFailed("no free packet id")
        }

        var data = DataMessage()
        data.portnum = PortNum(rawValue: packet.portNum) ?? .unknownApp
        data.payload = packet.payload
        data.wantResponse = packet.wantResponse
        var mesh = MeshPacket()
        mesh.id = id
        mesh.to = packet.to
        mesh.channel = packet.channel
        mesh.hopLimit = packet.hopLimit
        mesh.wantAck = packet.wantAck
        mesh.priority = Self.meshPriority(packet)
        mesh.decoded = data
        var toRadio = ToRadio()
        toRadio.packet = mesh
        let bytes: Data
        do {
            bytes = try toRadio.serializedData()
        } catch {
            releaseSlot()
            throw PacketSendError.transportFailed("could not encode packet: \(error)")
        }

        // The last look before the bytes go out, with no suspension up to `transport.send`:
        // a caller that gave up while we queued (a deadline) must not see its packet written.
        if Task.isCancelled {
            releaseSlot()
            throw CancellationError()
        }

        // Registered before the write: the node's QueueStatus can be handled while
        // `transport.send` is still returning.
        pending.append(PendingPacket(id: id, wantAck: packet.wantAck, sentAtMs: clock.nowMs()))
        while pending.count > max(1, config.maxPendingResults) { pending.removeFirst() }
        expireUnanswered()
        unanswered.append(UnansweredWrite(id: id, seq: nextWriteSeq, sentAtMs: clock.nowMs()))
        nextWriteSeq += 1
        updateQueueProbe()  // paused until this write's answer
        if let channel = adminChannelWrite(packet) {
            channelWrites[id] = channel
            // Enabling counts at once (the guard errs towards blocking); disabling
            // only once the node has taken the write.
            if channel.index > 0, channel.role != .disabled { applyChannelWrite(channel) }
        }
        do {
            try await transport.send(bytes)
        } catch {
            pending.removeAll { $0.id == id }
            unanswered.removeAll { $0.id == id }
            channelWrites[id] = nil
            releaseSlot()
            throw PacketSendError.transportFailed(Self.describe(error))
        }
        // Before the write lock is released: the next packet in line sees the hold.
        if holdsNodeOnWrite { sendHold = SendHold(node: myNum, untilMs: nil) }
        // A waiter that got room and was written ends the stall: the next one probes from scratch.
        if afterSlotWake {
            restartProbeBackoff()
            updateQueueProbe()
        }
        return id
    }

    /// Non-zero and not in `pending`. Returns 0 only if the source keeps colliding.
    private func makeUniquePacketId() -> UInt32 {
        for _ in 0..<64 {
            let id = idSource()
            if id != 0, !pending.contains(where: { $0.id == id }) { return id }
        }
        return 0
    }

    private static func describe(_ error: Error) -> String {
        switch error as? TransportError {
        case .notConnected?: return "not connected"
        case .connectFailed(let message)?: return message
        case .writeFailed(let message)?: return message
        case nil: return String(describing: error)
        }
    }
}
