import Foundation
import XCTest
@testable import MeshKit

// MARK: - Fake sender

/// Records packets, lets a test push state and results, supports many subscribers.
actor DeliveryFakeSender: PacketSender {
    private(set) var sent: [OutgoingPacket] = []
    private(set) var ids: [UInt32] = []
    private(set) var failedSends = 0
    /// How many times the engine asked `sendRefusal(for:)`.
    private(set) var refusalQueries = 0
    /// Every `requireCrew` the engine made, in order.
    private(set) var requiredCrews: [CrewKey?] = []
    /// Every `requireGate` the engine made, in order (Draft 10).
    private(set) var requiredGates: [SendGateIdentity] = []
    private var state: PacketSenderState
    private var nextId: UInt32 = 100
    private var subscribers: [Int: AsyncStream<PacketSenderEvent>.Continuation] = [:]
    private var nextSub = 0
    private var failure: PacketSendError?
    private var gate: PacketSendError?
    private var earlyOutcomes: [PacketOutcome] = []
    private var onSend: (@Sendable (OutgoingPacket) -> Void)?
    private var holdWrites = false
    private var heldWrites: [CheckedContinuation<Void, Never>] = []
    /// Writes currently suspended by `setHold(true)`.
    private(set) var heldCount = 0
    /// Held writes whose task was cancelled while suspended (they still return their id).
    private(set) var cancelledHolds = 0
    private func noteCancelledHold() { cancelledHolds += 1 }
    /// Once this many packets were written, later sends wait for a free node slot before writing.
    private var slotWaitAfterWrites: Int?
    private var slotWaiters: [Int: CheckedContinuation<Void, Error>] = [:]
    private var nextSlotWaiter = 0
    /// Sends currently waiting for a slot (`setSlotWait(afterWrites:)`).
    var slotWaitCount: Int { slotWaiters.count }

    init(state: PacketSenderState = .unavailable) {
        self.state = state
    }

    func setState(_ new: PacketSenderState) {
        state = new
        for c in subscribers.values { c.yield(.state(new)) }
    }

    func requireCrew(_ crewKey: CrewKey?) async { requiredCrews.append(crewKey) }
    func requireGate(_ identity: SendGateIdentity) async { requiredGates.append(identity) }

    /// What the gate query answers, like `Session.sendRefusal(for:)`; `send` then throws it too.
    func sendRefusal(for packet: OutgoingPacket) async -> PacketSendError? {
        refusalQueries += 1
        if let after = holdQueriesAfter, refusalQueries > after {
            await withCheckedContinuation { heldQueries.append($0) }
        }
        return gate
    }

    /// Once this many gate queries were answered, later ones suspend until `releaseRefusalQueries()`.
    private var holdQueriesAfter: Int?
    private var heldQueries: [CheckedContinuation<Void, Never>] = []
    /// Gate queries currently suspended by `holdRefusalQueries(after:)`.
    var heldQueryCount: Int { heldQueries.count }

    /// Like a session actor busy elsewhere: the engine is free while its gate query waits.
    func holdRefusalQueries(after answered: Int) { holdQueriesAfter = answered }

    /// Answers the suspended gate queries; later ones no longer wait.
    func releaseRefusalQueries() {
        holdQueriesAfter = nil
        let waiting = heldQueries
        heldQueries = []
        for c in waiting { c.resume() }
    }

    /// Makes `send` throw `error` until cleared with `nil`, but not the gate query: a gate that
    /// closes between the query and the write.
    func setFailure(_ error: PacketSendError?) { failure = error }

    /// A gate that refuses: the query answers `error` and `send` throws it, until cleared with `nil`.
    func setGate(_ error: PacketSendError?) { gate = error }

    /// Outcomes emitted from inside `send`, before it returns the packet id.
    func setEarlyOutcomes(_ outcomes: [PacketOutcome]) { earlyOutcomes = outcomes }

    /// While on, `send` records the packet and then suspends until `setHold(false)`: the envelope is
    /// sealed and on its way, which is when a read must not convert an entry that is in it.
    func setHold(_ on: Bool) {
        holdWrites = on
        if !on {
            let waiting = heldWrites
            heldWrites = []
            for c in waiting { c.resume() }
        }
    }

    /// Like the session waiting for a free node slot: once `afterWrites` packets were written, a
    /// send waits before writing anything; a cancelled wait writes nothing and throws
    /// `CancellationError`. nil frees the slots: the waiting sends write and return.
    func setSlotWait(afterWrites: Int?) {
        slotWaitAfterWrites = afterWrites
        if afterWrites == nil {
            let waiting = slotWaiters.values
            slotWaiters = [:]
            for c in waiting { c.resume() }
        }
    }

    private func cancelSlotWait(_ id: Int) {
        slotWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    func setOnSend(_ handler: (@Sendable (OutgoingPacket) -> Void)?) { onSend = handler }

    func emit(_ outcome: PacketOutcome, packetId: UInt32) {
        for c in subscribers.values { c.yield(.result(packetId: packetId, outcome: outcome)) }
    }

    func events() -> AsyncStream<PacketSenderEvent> {
        let id = nextSub
        nextSub += 1
        let (stream, continuation) = AsyncStream<PacketSenderEvent>.makeStream()
        subscribers[id] = continuation
        continuation.yield(.state(state))
        return stream
    }

    func send(_ packet: OutgoingPacket) async throws -> UInt32 {
        if case .unavailable = state {
            failedSends += 1
            throw PacketSendError.notReady
        }
        if let failure = gate ?? failure {
            failedSends += 1
            throw failure
        }
        if let after = slotWaitAfterWrites, sent.count >= after {
            let waiter = nextSlotWaiter
            nextSlotWaiter += 1
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { return c.resume(throwing: CancellationError()) }
                    slotWaiters[waiter] = c
                }
            } onCancel: {
                Task { await self.cancelSlotWait(waiter) }
            }
        }
        let id = nextId
        nextId += 1
        sent.append(packet)
        ids.append(id)
        for outcome in earlyOutcomes { emit(outcome, packetId: id) }
        onSend?(packet)
        if holdWrites {
            heldCount += 1
            // Already written: a cancel is only counted, the write still returns its id.
            await withTaskCancellationHandler {
                await withCheckedContinuation { heldWrites.append($0) }
            } onCancel: {
                Task { await self.noteCancelledHold() }
            }
            heldCount -= 1
        }
        return id
    }
}

// MARK: - Small thread-safe helpers

final class DeliveryBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

/// Deterministic nonces: the n-th one (n from 1) has msgId `msgId(n)`.
final class DeliveryNonces: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    /// Repeats the first nonce this many extra times (collision tests).
    private let repeatFirst: Int

    init(repeatFirst: Int = 0) { self.repeatFirst = repeatFirst }

    static func msgId(_ n: Int) -> UInt64 { 0x1100_0000_0000_0000 + UInt64(n) }

    static func nonce(forMsgId id: UInt64, tail: UInt8 = 0) -> Data {
        Data((0..<8).map { UInt8(truncatingIfNeeded: id >> UInt64(8 * (7 - $0))) } + [0, 0, 0, tail])
    }

    func next() -> Data {
        lock.lock(); defer { lock.unlock() }
        n += 1
        let k = (n <= 1 + repeatFirst) ? 1 : n - repeatFirst
        return Self.nonce(forMsgId: Self.msgId(k), tail: UInt8(truncatingIfNeeded: n))
    }
}

/// Collects every update of one subscription.
actor DeliveryCollector {
    private(set) var items: [DeliveryUpdate] = []
    private var task: Task<Void, Never>?

    func attach(_ stream: AsyncStream<DeliveryUpdate>) {
        task = Task { [self] in
            for await u in stream { add(u) }
        }
    }

    private func add(_ u: DeliveryUpdate) { items.append(u) }

    func stop() { task?.cancel() }

    var outboundStates: [DeliveryState] {
        items.compactMap { if case .record(.outbound(let m)) = $0, !m.isEvent { return m.state } else { return nil } }
    }

    var texts: [IncomingText] {
        items.compactMap { if case .record(.incomingText(let t)) = $0 { return t } else { return nil } }
    }

    var dropReasons: [String] {
        items.compactMap { if case .dropped(_, let r) = $0 { return r } else { return nil } }
    }

    /// The `.memberHeard` updates, in order.
    var memberHeard: [DeliveryUpdate] {
        items.filter { if case .memberHeard = $0 { return true } else { return false } }
    }

    var outboundCount: Int {
        items.filter { if case .record(.outbound(let m)) = $0, !m.isEvent { return true } else { return false } }.count
    }
}

// MARK: - Harness

/// One engine under test with a manual clock, fake sender and in-memory store.
final class DeliveryHarness: @unchecked Sendable {
    static let me: UInt32 = 0xAAAA_0001
    static let peerB: UInt32 = 0xBBBB_0002
    static let peerC: UInt32 = 0xCCCC_0003

    let clock: ManualClock
    let sender: DeliveryFakeSender
    let store: DeliveryStoreBox
    let cipher: CrewCipher
    let random = DeliveryBox<Double>(0.5)
    let nonces: DeliveryNonces
    let config: DeliveryConfig
    let channel: UInt32
    private(set) var engine: DeliveryEngine!

    /// The node number this harness's engine runs as (from its initial ready state).
    let me: UInt32

    init(
        state: PacketSenderState = .unavailable, config: DeliveryConfig = DeliveryHarness.quietConfig,
        clock: ManualClock = ManualClock(), store: DeliveryStoreBox = DeliveryStoreBox(InMemoryDeliveryStore()),
        key: CrewKey = DeliveryHarness.testKey, channel: UInt32 = 0,
        nonces: DeliveryNonces = DeliveryNonces()
    ) {
        if case .ready(let node) = state { me = node } else { me = Self.me }
        self.clock = clock
        self.sender = DeliveryFakeSender(state: state)
        self.store = store
        self.cipher = CrewCipher(crewKey: key)
        self.config = config
        self.channel = channel
        self.nonces = nonces
        self.engine = makeEngine(sender: sender)
    }

    static var quietConfig: DeliveryConfig { DeliveryConfig() }

    static let testKey = try! CrewKey(bytes: Data(repeating: 0x42, count: 32))

    func makeEngine(sender: PacketSender) -> DeliveryEngine {
        let random = self.random
        let nonces = self.nonces
        return DeliveryEngine(
            cipher: cipher, sender: sender, store: store.store, clock: clock, config: config,
            channelIndex: channel, random: { random.value }, nonceSource: { nonces.next() })
    }

    func startEngine() async { await engine.start() }

    /// Replaces the engine with a fresh one on the same store (an app restart).
    func restart(sender newSender: DeliveryFakeSender) async -> DeliveryEngine {
        await engine.stop()
        engine = makeEngine(sender: newSender)
        return engine
    }

    // Waiting helpers

    /// Lets queued tasks run so a "nothing happened" assertion has teeth.
    func settle() async {
        for _ in 0..<150 { await Task.yield() }
    }

    func waitSent(_ n: Int) async -> Bool {
        await eventually { await self.sender.sent.count >= n }
    }

    /// Waits until a loop is sleeping on the clock, then lets the dust settle. The sleeper must also
    /// have outlived a few real milliseconds without a new registration: a wake-up signal stored
    /// while the loop was busy ends its next park at once, so the first sleeper seen can be one
    /// that is about to be cancelled and replaced, against a clock an `advance` has moved by then.
    func parked(_ sleepers: Int = 1, file: StaticString = #filePath, line: UInt = #line) async {
        var ok = await clock.waitForSleepers(sleepers)
        var quiet = 0
        var seen = clock.registrations
        var tries = 0
        while ok && quiet < 3 && tries < 500 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            tries += 1
            let now = clock.registrations
            quiet = now == seen && clock.sleeperCount >= sleepers ? quiet + 1 : 0
            seen = now
            if clock.sleeperCount < sleepers { ok = await clock.waitForSleepers(sleepers) }
        }
        XCTAssertTrue(ok, "no task parked on the clock", file: file, line: line)
        await settle()
    }

    /// Waits until a loop is parked with exactly `deadline`, from a `sleep` made after
    /// `clock.registrations` read `after`. Stronger than `parked()`, which a stale park about to be
    /// cancelled can satisfy: a loop still running may be between reading the clock and parking,
    /// and an `advance` then registers its timer late.
    func parked(at deadline: Int64, after mark: Int = 0, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await clock.waitForSleeper(at: deadline, after: mark)
        XCTAssertTrue(ok, "no task parked at now + \(deadline - clock.nowMs()) ms", file: file, line: line)
    }

    /// Moves the clock like `ManualClock.advance`, but wakes one sleeper at a time and waits for the
    /// woken loop to park again before the next wake. `ManualClock.advance` sets the final time
    /// after only a few yields, so a loop that re-parks late (a loaded host) registers its sleeper
    /// against a clock that already moved, and the timer ends up late by the overshoot.
    func advance(_ ms: Int64) async {
        let target = clock.nowMs() + ms
        while await wakeNextAndWait(upTo: target) {}
        clock.jump(toMs: target)
        await settle()
    }

    /// Wakes the earliest sleeper due by `limit`, if any, and waits for its task to park again (a new
    /// registration) or to find nothing to wait for (up to 10 ms).
    func wakeNextAndWait(upTo limit: Int64) async -> Bool {
        let before = clock.registrations
        guard clock.wakeNext(upTo: limit) else { return false }
        var waited = 0
        while clock.registrations == before && waited < 10 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
        await settle()
        return true
    }

    func waitRecord(_ msgId: UInt64, _ predicate: @escaping @Sendable (OutboundMessage) -> Bool) async -> Bool {
        await eventually {
            guard let m = await self.engine.message(msgId: msgId) else { return false }
            return predicate(m)
        }
    }

    func record(_ msgId: UInt64) async -> OutboundMessage? { await engine.message(msgId: msgId) }

    // Packet builders (a peer is "node X" sealing under the same crew key)

    func textPacket(
        from node: UInt32, text: String, id: UInt64, sentAtMs: Int64? = nil,
        hopStart: UInt32 = 0, hopLimit: UInt32 = 0
    ) throws -> ReceivedPacket {
        let payload = try cipher.seal(
            .text(TextMessage(sentAtMs: sentAtMs ?? clock.nowMs(), text: text)),
            fromNode: node, nonce: DeliveryNonces.nonce(forMsgId: id))
        return ReceivedPacket(
            from: node, payload: payload, hopLimit: hopLimit, hopStart: hopStart)
    }

    func receiptsPacket(from node: UInt32, _ receipts: [Receipt], reads: [Receipt] = []) throws -> ReceivedPacket {
        let payload = try cipher.seal(
            .receipts(ReceiptBatch(sentAtMs: clock.nowMs(), receipts: receipts, reads: reads)), fromNode: node)
        return ReceivedPacket(from: node, payload: payload)
    }

    func rosterPacket(from node: UInt32, uid: String = "u", name: String = "n") throws -> ReceivedPacket {
        let payload = try cipher.seal(
            .rosterAnnounce(RosterAnnounce(sentAtMs: clock.nowMs(), uid: uid, displayName: name, nodeNum: node)),
            fromNode: node)
        return ReceivedPacket(from: node, payload: payload)
    }

    /// Opens a packet our engine sent (sealed as `node`).
    func open(_ packet: OutgoingPacket, from node: UInt32? = nil) throws -> OpenedEnvelope {
        try cipher.open(packet.payload, fromNode: node ?? me)
    }

    func sentTexts() async -> [(msgId: UInt64, body: TextMessage)] {
        let packets = await sender.sent
        var out: [(msgId: UInt64, body: TextMessage)] = []
        for p in packets {
            if let o = try? open(p), case .text(let b) = o.body { out.append((o.msgId, b)) }
        }
        return out
    }

    func sentReceipts() async -> [(packet: OutgoingPacket, batch: ReceiptBatch)] {
        let packets = await sender.sent
        var out: [(packet: OutgoingPacket, batch: ReceiptBatch)] = []
        for p in packets {
            if let o = try? open(p), case .receipts(let b) = o.body { out.append((p, b)) }
        }
        return out
    }

    func collect() async -> DeliveryCollector {
        let collector = DeliveryCollector()
        await collector.attach(await engine.updates())
        return collector
    }
}

/// An in-memory store whose loads and saves can be made to fail.
actor DeliveryFlakyStore: DeliveryStore {
    struct Unavailable: Error {}

    private(set) var snapshot: DeliverySnapshot?
    private(set) var saveCount = 0
    private(set) var failedLoads = 0
    private var loadsFail: Bool
    private var savesFail = false
    private var loadsHeld = false
    private var heldLoads: [CheckedContinuation<Void, Never>] = []

    init(snapshot: DeliverySnapshot? = nil, loadsFail: Bool = false) {
        self.snapshot = snapshot
        self.loadsFail = loadsFail
    }

    func setLoadsFail(_ fail: Bool) { loadsFail = fail }
    func setSavesFail(_ fail: Bool) { savesFail = fail }

    /// Later loads suspend until `releaseLoads()`, so a caller can join one in flight.
    func holdLoads() { loadsHeld = true }

    /// Resumes the suspended loads; later loads no longer wait.
    func releaseLoads() {
        loadsHeld = false
        let pending = heldLoads
        heldLoads = []
        for c in pending { c.resume() }
    }

    /// Loads currently suspended.
    var waitingLoads: Int { heldLoads.count }

    func load() async throws -> DeliverySnapshot? {
        if loadsHeld { await withCheckedContinuation { heldLoads.append($0) } }
        if loadsFail {
            failedLoads += 1
            throw Unavailable()
        }
        return snapshot
    }

    func save(_ snapshot: DeliverySnapshot) async throws {
        if savesFail { throw Unavailable() }
        self.snapshot = snapshot
        saveCount += 1
    }
}

/// `any DeliveryStore` plus typed access to the in-memory one for assertions.
struct DeliveryStoreBox: Sendable {
    let store: DeliveryStore
    let memory: InMemoryDeliveryStore?

    init(_ memory: InMemoryDeliveryStore) {
        self.store = memory
        self.memory = memory
    }

    /// Any other store; `snapshot()` reads it back through `load()`.
    init(custom: DeliveryStore) {
        self.store = custom
        self.memory = nil
    }

    init(file: FileDeliveryStore) {
        self.store = file
        self.memory = nil
    }

    func snapshot() async -> DeliverySnapshot? {
        if let memory { return await memory.snapshot }
        return try? await store.load()
    }
}

// MARK: - Draft 10 harness

/// One Draft 10 engine (keyring + registry) under test, beside the Draft 9 `DeliveryHarness`. The
/// client is "uid-me" on node `me`; friend P ("uid-p") has node `friendNode`; Q ("uid-q") `friend2Node`.
/// Every key is an obviously fake repeated byte.
final class Draft10Harness: @unchecked Sendable {
    static let me: UInt32 = 0xAAAA_0001
    static let friendNode: UInt32 = 0xBBBB_0002
    static let friend2Node: UInt32 = 0xCCCC_0003
    static let ownUid = "uid-me"
    static let pUid = "uid-p"
    static let qUid = "uid-q"

    static let ownKey = try! CrewKey(bytes: Data(repeating: 0x0E, count: 32))
    static let pKey = try! CrewKey(bytes: Data(repeating: 0xF1, count: 32))
    static let qKey = try! CrewKey(bytes: Data(repeating: 0xF2, count: 32))
    static let crewKey = try! CrewKey(bytes: Data(repeating: 0xC1, count: 32))
    static let crewKey2 = try! CrewKey(bytes: Data(repeating: 0xC2, count: 32))

    /// Own key (unless `ownKey` is false), P and Q as friends, and the crew keys given.
    static func keyring(ownKey hasOwn: Bool = true, crews: [CrewKey] = [crewKey]) -> Keyring {
        var ring = Keyring(ownUid: ownUid, ownKey: hasOwn ? ownKey : nil)
        try! ring.setFriendKeyFromHost(uid: pUid, key: pKey)
        try! ring.setFriendKeyFromHost(uid: qUid, key: qKey)
        for k in crews { try! ring.addCrewKey(k) }
        return ring
    }

    static var registry: NodeRegistry {
        NodeRegistry([(me, ownUid), (friendNode, pUid), (friend2Node, qUid)])
    }

    let clock: ManualClock
    let sender: DeliveryFakeSender
    let store: DeliveryStoreBox
    let nonces: DeliveryNonces
    let random = DeliveryBox<Double>(0.5)
    let config: DeliveryConfig
    private(set) var engine: DeliveryEngine!
    private let legacyCrewKeyId: UInt32?
    private let initialKeyring: Keyring

    init(
        state: PacketSenderState = .ready(myNodeNum: Draft10Harness.me), keyring: Keyring = Draft10Harness.keyring(),
        config: DeliveryConfig = DeliveryConfig(), clock: ManualClock = ManualClock(),
        store: DeliveryStoreBox = DeliveryStoreBox(InMemoryDeliveryStore()), legacyCrewKeyId: UInt32? = nil
    ) {
        self.clock = clock
        self.sender = DeliveryFakeSender(state: state)
        self.store = store
        self.nonces = DeliveryNonces()
        self.config = config
        self.legacyCrewKeyId = legacyCrewKeyId
        self.initialKeyring = keyring
        self.engine = makeEngine(sender: sender, keyring: keyring)
    }

    func makeEngine(sender: PacketSender, keyring: Keyring? = nil) -> DeliveryEngine {
        let random = self.random
        let nonces = self.nonces
        return DeliveryEngine(
            keyring: keyring ?? initialKeyring, registry: Self.registry, sender: sender, store: store.store,
            clock: clock, config: config, random: { random.value }, nonceSource: { nonces.next() },
            legacyCrewKeyId: legacyCrewKeyId)
    }

    func startEngine() async { await engine.start() }

    /// Replaces the engine with a fresh one on the same store (an app restart).
    func restart(sender newSender: DeliveryFakeSender, keyring: Keyring? = nil) async -> DeliveryEngine {
        await engine.stop()
        engine = makeEngine(sender: newSender, keyring: keyring)
        return engine
    }

    func settle() async {
        for _ in 0..<150 { await Task.yield() }
    }

    /// Moves the clock one sleeper at a time (as `DeliveryHarness.advance`).
    func advance(_ ms: Int64) async {
        let target = clock.nowMs() + ms
        while await wakeNextAndWait(upTo: target) {}
        clock.jump(toMs: target)
        await settle()
    }

    private func wakeNextAndWait(upTo limit: Int64) async -> Bool {
        let before = clock.registrations
        guard clock.wakeNext(upTo: limit) else { return false }
        var waited = 0
        while clock.registrations == before && waited < 10 {
            try? await Task.sleep(nanoseconds: 1_000_000)
            waited += 1
        }
        await settle()
        return true
    }

    func collect() async -> DeliveryCollector {
        let collector = DeliveryCollector()
        await collector.attach(await engine.updates())
        return collector
    }

    // Packet builders: a peer node sealing under `key`, as the session would hand it over.

    /// A packet from `node` carrying `body` sealed with `key`, attributed to `uid` (the person the
    /// session's binding rule accepted it for) unless `attribution` says otherwise.
    func packet(
        from node: UInt32 = Draft10Harness.friendNode, uid: String = Draft10Harness.pUid, key: CrewKey,
        body: EnvelopeBody, id: UInt64, attribution: PacketAttribution?? = nil
    ) throws -> ReceivedPacket {
        let payload = try CrewCipher(crewKey: key).seal(body, fromNode: node, nonce: DeliveryNonces.nonce(forMsgId: id))
        return ReceivedPacket(
            from: node, payload: payload,
            attribution: attribution ?? .some(.person(uid: uid, viaChannelKey: true)))
    }

    func eventBody(ref: String = "set-1", sentAtMs: Int64? = nil) -> EnvelopeBody {
        .event(EventMessage(sentAtMs: sentAtMs ?? clock.nowMs(), kind: .going, ref: ref))
    }

    func textBody(_ text: String = "hi", sentAtMs: Int64? = nil) -> EnvelopeBody {
        .text(TextMessage(sentAtMs: sentAtMs ?? clock.nowMs(), text: text))
    }

    /// The receipts batches the engine wrote, opened with `key` (a pair listed is acknowledged under it).
    func sentReceipts(openedWith key: CrewKey = Draft10Harness.crewKey) async -> [ReceiptBatch] {
        let cipher = CrewCipher(crewKey: key)
        var out: [ReceiptBatch] = []
        for p in await sender.sent {
            if let o = try? cipher.open(p.payload, fromNode: Self.me), case .receipts(let b) = o.body { out.append(b) }
        }
        return out
    }

    /// The snapshot after stopping the engine (stop persists everything).
    func snapshotAfterStop() async -> DeliverySnapshot? {
        await engine.stop()
        return await store.snapshot()
    }
}

extension DeliveryCollector {
    var incomingEvents: [IncomingEvent] {
        items.compactMap { if case .record(.incomingEvent(let e)) = $0 { return e } else { return nil } }
    }

    var friendProfiles: [DeliveryUpdate] {
        items.filter { if case .friendProfile = $0 { return true } else { return false } }
    }
}

// MARK: - Draft 10 outbound helpers (Part E3)

extension Draft10Harness {
    /// The envelopes the engine wrote, in write order, that open with `key` (own node `me`).
    func written(openedWith key: CrewKey) async -> [(payload: Data, opened: OpenedEnvelope)] {
        let cipher = CrewCipher(crewKey: key)
        var out: [(payload: Data, opened: OpenedEnvelope)] = []
        for p in await sender.sent {
            if let o = try? cipher.open(p.payload, fromNode: Self.me) { out.append((p.payload, o)) }
        }
        return out
    }

    /// How many packets the engine has written, whatever key they are sealed with.
    func writeCount() async -> Int { await sender.sent.count }

    /// The record as the engine holds it.
    func record(_ msgId: UInt64) async -> OutboundMessage? { await engine.message(msgId: msgId) }

    /// The node took the packet written as `packetId` (`QueueStatus` res 0).
    func handed(_ packetId: UInt32) async {
        await sender.emit(.handedToNode, packetId: packetId)
        await quiet()
    }

    /// The node refused the packet written as `packetId` (`QueueStatus` res not 0).
    func refused(_ packetId: UInt32) async {
        await sender.emit(.rejectedByNode(code: 1), packetId: packetId)
        await quiet()
    }

    /// Lets the loops take a sender event and park again before the clock moves (as `parked` does, with
    /// a few real milliseconds so a loaded host cannot register its timer against a moved clock).
    func quiet() async {
        try? await Task.sleep(nanoseconds: 3_000_000)
        await settle()
    }
}
