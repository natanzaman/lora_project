import Foundation
import MeshProto
import XCTest
@testable import MeshKit

// Test-only wiring of the real layers (MockTransport + MockNode + Session + DeliveryEngine)
// into a small simulated mesh. Everything here is named `Integration*` on purpose.
//
// How the "air" works: each node's `MockTransport.responder` runs the scripted
// `MockNode` as usual (QueueStatus, routing acks) and additionally hands every
// phone packet the node accepts to `IntegrationMesh.carry`, which asks the
// `rule` what to do with it per destination (deliver, drop, duplicate, delay) and then
// injects it into the other nodes as a `FromRadio.packet`. Delays and queue drains
// are driven by `IntegrationMesh.advance`, never by real sleeping.

// MARK: - Deterministic randomness

enum IntegrationHash {
    /// SplitMix64 finalizer: a stable, well-mixed 64-bit hash.
    static func mix(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    static func combine(seed: UInt64, _ parts: [UInt64]) -> UInt64 {
        var h = mix(seed)
        for p in parts { h = mix(h ^ mix(p)) }
        return h
    }

    /// A value in [0, 1) that depends only on `seed` and `parts`, not on call order,
    /// so a rule built on it stays deterministic however the tasks interleave.
    static func unit(seed: UInt64, _ parts: UInt64...) -> Double {
        Double(combine(seed: seed, parts) >> 11) / Double(1 << 53)
    }

    /// FNV-1a over the bytes, then mixed.
    static func digest(_ data: Data) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in data { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        return mix(h)
    }
}

/// SplitMix64 stream. Each endpoint gets its own streams, and each stream is read by
/// one sequential caller, so the values it hands out do not depend on scheduling.
final class IntegrationRandom: @unchecked Sendable {
    private let lock = NSLock()
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// Stream `stream` of endpoint `index` under `seed`.
    convenience init(seed: UInt64, endpoint index: Int, stream: UInt64) {
        self.init(seed: IntegrationHash.combine(seed: seed, [UInt64(index), stream]))
    }

    func next() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        defer { state &+= 0x9E37_79B9_7F4A_7C15 }
        return IntegrationHash.mix(state)
    }

    func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }

    func bytes(_ count: Int) -> Data {
        var out = Data()
        while out.count < count {
            withUnsafeBytes(of: next().bigEndian) { out.append(contentsOf: $0) }
        }
        return out.prefix(count)
    }
}

// MARK: - Small helpers

/// Drains an `AsyncStream` in the background.
final class IntegrationCollector<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Element] = []
    private var task: Task<Void, Never>?

    init(_ stream: AsyncStream<Element>) {
        task = Task { [weak self] in
            for await element in stream { self?.append(element) }
        }
    }

    deinit { task?.cancel() }

    func cancel() { task?.cancel() }

    private func append(_ element: Element) {
        lock.lock(); defer { lock.unlock() }
        stored.append(element)
    }

    var items: [Element] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}

/// Everything a node's delivery engine(s) published, across engine restarts.
final class IntegrationUpdateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DeliveryUpdate] = []

    func append(_ update: DeliveryUpdate) {
        lock.lock(); defer { lock.unlock() }
        stored.append(update)
    }

    var items: [DeliveryUpdate] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return stored.count
    }

    var incomingTexts: [IncomingText] {
        items.compactMap { if case .record(.incomingText(let t)) = $0 { return t } else { return nil } }
    }

    var dropped: [(fromNode: UInt32, reason: String)] {
        items.compactMap { if case .dropped(let n, let r) = $0 { return (n, r) } else { return nil } }
    }

    /// The states a message went through, consecutive repeats collapsed.
    func states(of msgId: UInt64) -> [DeliveryState] {
        var out: [DeliveryState] = []
        for update in items {
            guard case .record(.outbound(let m)) = update, m.msgId == msgId else { continue }
            if out.last != m.state { out.append(m.state) }
        }
        return out
    }
}

/// Packet-number-independent nonces so msgIds are readable and never collide.
final class IntegrationNonceSource: @unchecked Sendable {
    private let lock = NSLock()
    private let node: UInt8
    private var counter: UInt16 = 0

    init(nodeIndex: Int) { node = UInt8(0xE0 + nodeIndex) }

    func next() -> Data {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        return Data([node, 0, 0, 0, 0, 0, UInt8(counter >> 8), UInt8(counter & 0xFF), 0, 0, 0, 0])
    }
}

/// A node-side TX queue of `capacity` slots draining one packet every `drainMs`.
/// It rewrites the node's QueueStatus replies and counts how often the phone
/// pushed a packet into a full queue (a real node would refuse it).
final class IntegrationQueueModel: @unchecked Sendable {
    let capacity: Int
    let drainMs: Int64
    private let lock = NSLock()
    private var queued = 0
    private var _overflows = 0
    private var _peak = 0
    private var _drainScheduled = false

    init(capacity: Int, drainMs: Int64) {
        self.capacity = capacity
        self.drainMs = drainMs
    }

    var overflows: Int { lock.lock(); defer { lock.unlock() }; return _overflows }
    var peak: Int { lock.lock(); defer { lock.unlock() }; return _peak }
    var inQueue: Int { lock.lock(); defer { lock.unlock() }; return queued }

    /// A packet entered the queue; returns the free slots to report afterwards.
    func admit() -> (free: Int, needsDrain: Bool) {
        lock.lock(); defer { lock.unlock() }
        queued += 1
        if queued > capacity { _overflows += 1 }
        _peak = max(_peak, queued)
        let needs = !_drainScheduled
        _drainScheduled = true
        return (max(0, capacity - queued), needs)
    }

    /// One packet left the radio; returns free slots and whether another drain is needed.
    func drainOne() -> (free: Int, again: Bool) {
        lock.lock(); defer { lock.unlock() }
        queued = max(0, queued - 1)
        let again = queued > 0
        _drainScheduled = again
        return (max(0, capacity - queued), again)
    }
}

// MARK: - Air

enum IntegrationKind: Sendable, Equatable {
    case text, receipts, roster, event
    /// Not a crew envelope (or sealed under another key).
    case other
}

/// One packet the phone of node `from` handed to its node, as seen by destination `to`.
struct IntegrationAirPacket: Sendable, Equatable {
    /// Index of the source packet in `IntegrationMesh.sourcePackets` (same for every destination).
    var sourceSeq: Int
    var from: Int
    var fromNum: UInt32
    /// Destination endpoint index (-1 only in `sourcePackets`).
    var to: Int
    var destAddress: UInt32
    var id: UInt32
    var channel: UInt32
    var portNum: Int
    var payload: Data
    var wantAck: Bool
    var hopLimit: UInt32
    var kind: IntegrationKind
    /// 0-based index among packets of this kind sent by this node.
    var kindSeq: Int
    /// The envelope's msgId when it opens under the mesh key.
    var msgId: UInt64?
    var timeMs: Int64
    /// Stable content key: the opened body (plus msgId for texts) for crew envelopes,
    /// the payload bytes otherwise. Not the raw envelope: receipts are sealed under a
    /// CSPRNG nonce, so their bytes differ on every run.
    var digest: UInt64
    /// How many times this `digest` from this sender was already carried to `to`
    /// (0 in `sourcePackets`). A retry repeats the content, so this tells attempts apart.
    var occurrence: Int
}

enum IntegrationFate: Sendable, Equatable {
    case deliver
    case drop
    /// Delivered once plus `extra` more times.
    case duplicate(extra: Int)
    case delay(ms: Int64)
}

typealias IntegrationRule = @Sendable (IntegrationAirPacket) -> IntegrationFate

/// Ready-made rules (predicates are pure: they depend only on the packet).
enum IntegrationRules {
    static let deliverAll: IntegrationRule = { _ in .deliver }

    static func dropFirst(_ n: Int, kind: IntegrationKind, from: Int) -> IntegrationRule {
        { p in p.from == from && p.kind == kind && p.kindSeq < n ? .drop : .deliver }
    }

    static func dropAll(kind: IntegrationKind, from: Int) -> IntegrationRule {
        { p in p.from == from && p.kind == kind ? .drop : .deliver }
    }

    static func delay(ms: Int64, kind: IntegrationKind, from: Int) -> IntegrationRule {
        { p in p.from == from && p.kind == kind ? .delay(ms: ms) : .deliver }
    }

    /// Everything dropped between `start` and `end` (mesh clock ms).
    static func blackout(from start: Int64, to end: Int64) -> IntegrationRule {
        { p in p.timeMs >= start && p.timeMs < end ? .drop : .deliver }
    }

    /// Independent per-copy loss, deterministic in (`seed`, sender, destination, content,
    /// occurrence). Packet ids are left out on purpose: they depend on which engine loop
    /// wrote first.
    static func randomLoss(_ probability: Double, seed: UInt64) -> IntegrationRule {
        { p in unit(seed, p) < probability ? .drop : .deliver }
    }

    /// Loss, duplication and delay mixed, keyed like `randomLoss`.
    static func chaos(loss: Double, duplicate: Double, delay: Double, maxDelayMs: Int64, seed: UInt64) -> IntegrationRule {
        { p in
            let r = unit(seed, p)
            if r < loss { return .drop }
            if r < loss + duplicate { return .duplicate(extra: 1) }
            if r < loss + duplicate + delay {
                return .delay(ms: Int64(unit(seed &+ 1, p) * Double(maxDelayMs)) + 1)
            }
            return .deliver
        }
    }

    private static func unit(_ seed: UInt64, _ p: IntegrationAirPacket) -> Double {
        IntegrationHash.unit(seed: seed, UInt64(p.from), UInt64(p.to), p.digest, UInt64(p.occurrence))
    }
}

struct IntegrationAirRecord: Sendable {
    var packet: IntegrationAirPacket
    var fate: IntegrationFate
    /// False when the destination link was down at delivery time (radio off).
    var arrived: Bool
}

// MARK: - Endpoint (one node + its phone)

final class IntegrationEndpoint: @unchecked Sendable {
    let index: Int
    let name: String
    let nodeNum: UInt32
    let crewKey: CrewKey
    let cipher: CrewCipher
    let transport = MockTransport()
    let node = MockNode()
    let session: Session
    let log = IntegrationUpdateLog()

    private let clock: ManualClock
    private let deliveryConfig: DeliveryConfig
    private let jitter: @Sendable () -> Double
    private let nonceSource: @Sendable () -> Data
    private let lock = NSLock()
    private var _engine: DeliveryEngine?
    private var _store: DeliveryStore
    private var _queueModel: IntegrationQueueModel?
    private var _queueStatusHold = 0
    private var _heldQueueStatus: [MockTransport.Reply] = []
    private var _injected = 0
    private var _handled = 0
    private var updatesTask: Task<Void, Never>?
    private var forwardTask: Task<Void, Never>?

    /// With a `seed`, the engine's jitter and nonces and the session's reconnect jitter
    /// come from seeded streams. Each is read by one sequential caller: nonces by
    /// `send(text:)` (the test awaits each), jitter by the attempt loop (and by refusal
    /// handling, which only a node with `rejectWith` set triggers), the session's by its
    /// supervisor. Without one: no jitter and readable counter nonces.
    init(
        index: Int, name: String, nodeNum: UInt32, crewKey: CrewKey, clock: ManualClock,
        sessionConfig: SessionConfig, deliveryConfig: DeliveryConfig, store: DeliveryStore,
        seed: UInt64? = nil
    ) {
        self.index = index
        self.name = name
        self.nodeNum = nodeNum
        self.crewKey = crewKey
        self.cipher = CrewCipher(crewKey: crewKey)
        self.clock = clock
        self.deliveryConfig = deliveryConfig
        self._store = store
        let sessionRandom: @Sendable () -> Double
        if let seed {
            let jitter = IntegrationRandom(seed: seed, endpoint: index, stream: 1)
            let nonces = IntegrationRandom(seed: seed, endpoint: index, stream: 2)
            let reconnect = IntegrationRandom(seed: seed, endpoint: index, stream: 3)
            self.jitter = { jitter.unit() }
            self.nonceSource = { nonces.bytes(CrewCipher.nonceLength) }
            sessionRandom = { reconnect.unit() }
        } else {
            let nonces = IntegrationNonceSource(nodeIndex: index)
            self.jitter = { 0.5 }
            self.nonceSource = { nonces.next() }
            sessionRandom = { 0.5 }
        }
        // Disjoint id ranges per node: the handshake nonce is the first value taken.
        let ids = IntegrationIdSource(start: UInt32(1000 + index * 1_000_000))
        session = Session(
            transport: transport, clock: clock, config: sessionConfig,
            random: sessionRandom, idSource: { ids.take() })
    }

    /// Clock tie-break for every task this endpoint's components start (see `ManualClock.rank`).
    private var rank: Int { index + 1 }

    /// Packets the mesh injected into this node / packets its engine finished handling.
    /// `handled < injected` means a packet is still on its way through the session.
    var injected: Int { lock.withLock { _injected } }
    var handled: Int { lock.withLock { _handled } }

    fileprivate func noteInjected() { lock.withLock { _injected += 1 } }
    private func noteHandled() { lock.withLock { _handled += 1 } }

    var engine: DeliveryEngine {
        lock.lock(); defer { lock.unlock() }
        return _engine!
    }

    var store: DeliveryStore {
        lock.lock(); defer { lock.unlock() }
        return _store
    }

    var queueModel: IntegrationQueueModel? {
        get { lock.lock(); defer { lock.unlock() }; return _queueModel }
        set { lock.lock(); defer { lock.unlock() }; _queueModel = newValue }
    }

    /// Installs `model` and waits until the session has handled a full-queue QueueStatus for it, so
    /// the session knows the free count before the first write. Without it the Session sends
    /// unmetered (`freeSlots == nil`) and a loaded pump can let four texts through (peak 4).
    /// Waits for the handled `.queueStatus` session event, not for time.
    func primeQueueModel(
        _ model: IntegrationQueueModel, file: StaticString = #filePath, line: UInt = #line
    ) async {
        queueModel = model
        let capacity = model.capacity
        let events = IntegrationCollector(await session.sessionEvents())
        defer { events.cancel() }
        let before = events.items.count
        transport.emit(Fixtures.queueStatus(
            res: 0, free: UInt32(capacity), maxlen: UInt32(capacity), meshPacketId: 0))
        let handled = await eventually {
            events.items.dropFirst(before).contains {
                if case .queueStatus(let free, let maxlen) = $0 { return free == capacity && maxlen == capacity }
                return false
            }
        }
        XCTAssertTrue(handled, "\(name): the session never handled the priming QueueStatus", file: file, line: line)
    }

    /// Test hook (`IntegrationSessionRaceTests`): the QueueStatus replies of the next `count` phone packets are
    /// withheld and released, in order, with the last of them. It stands for the session's pump
    /// not having handled any of those replies before the next write (seen under load).
    var queueStatusHoldCount: Int {
        get { lock.withLock { _queueStatusHold } }
        set { lock.withLock { _queueStatusHold = newValue } }
    }

    /// What goes out now for a phone packet's `replies` under `queueStatusHoldCount`.
    fileprivate func applyQueueStatusHold(_ replies: [MockTransport.Reply]) -> [MockTransport.Reply] {
        lock.withLock {
            guard _queueStatusHold > 0 else { return replies }
            _queueStatusHold -= 1
            let isStatus: (MockTransport.Reply) -> Bool = {
                guard case .fromRadio(let m) = $0, case .queueStatus? = m.payloadVariant else { return false }
                return true
            }
            _heldQueueStatus += replies.filter(isStatus)
            let rest = replies.filter { !isStatus($0) }
            guard _queueStatusHold == 0 else { return rest }
            defer { _heldQueueStatus.removeAll() }
            return _heldQueueStatus + rest
        }
    }

    /// Wires the engine and the packet forwarding; call before `session.start()`.
    func prepare() async {
        let engine = makeEngine()
        lock.withLock { _engine = engine }
        await attachUpdates(engine)
        let packets = await session.receivedPackets()
        // Looks the engine up per packet so an engine restart is picked up.
        forwardTask = Task { [weak self] in
            for await packet in packets {
                guard let self else { return }
                await self.engine.handleInbound(packet)
                self.noteHandled()
            }
        }
    }

    func startSession() async {
        await ManualClock.$rank.withValue(rank) { await session.start() }
    }

    private func makeEngine() -> DeliveryEngine {
        DeliveryEngine(
            cipher: cipher, sender: session, store: store, clock: clock, config: deliveryConfig,
            channelIndex: 0, random: jitter, nonceSource: nonceSource)
    }

    private func attachUpdates(_ engine: DeliveryEngine) async {
        let stream = await engine.updates()
        let log = self.log
        updatesTask?.cancel()
        updatesTask = Task { for await update in stream { log.append(update) } }
    }

    func startEngine() async {
        let engine = self.engine
        await ManualClock.$rank.withValue(rank) { await engine.start() }
    }

    func stopEngine() async { await engine.stop() }

    /// An app restart: the old engine stops (persisting), a new one loads `newStore`
    /// (default: the same store object) and starts.
    func restartEngine(store newStore: DeliveryStore? = nil) async {
        await engine.stop()
        lock.withLock { if let newStore { _store = newStore } }
        let fresh = makeEngine()
        lock.withLock { _engine = fresh }
        await attachUpdates(fresh)
        await ManualClock.$rank.withValue(rank) { await fresh.start() }
    }

    func shutdown() async {
        await engine.stop()
        await session.stop()
        updatesTask?.cancel()
        forwardTask?.cancel()
    }

    // MARK: Convenience

    func send(_ text: String) async throws -> OutboundMessage {
        try await engine.send(text: text)
    }

    func record(_ msgId: UInt64) async -> OutboundMessage? {
        await engine.message(msgId: msgId)
    }

    func state(_ msgId: UInt64) async -> DeliveryState? {
        await engine.message(msgId: msgId)?.state
    }

    func requireRecord(_ msgId: UInt64, file: StaticString = #filePath, line: UInt = #line) async throws -> OutboundMessage {
        let record = await engine.message(msgId: msgId)
        return try XCTUnwrap(record, "\(name) has no record \(msgId)", file: file, line: line)
    }

    func fileStoreURL(file: StaticString = #filePath, line: UInt = #line) async throws -> URL {
        guard let file = store as? FileDeliveryStore else {
            throw XCTSkip("node \(name) does not use a FileDeliveryStore")
        }
        return await file.url
    }

    func isReady() async -> Bool {
        if case .ready = await session.state() { return true }
        return false
    }

    /// Packets (any port) this node's phone has written, decoded.
    var phonePackets: [MeshPacket] { Fixtures.packets(in: transport.sentToRadio) }
}

final class IntegrationIdSource: @unchecked Sendable {
    private let lock = NSLock()
    private var next: UInt32
    init(start: UInt32) { next = start }
    func take() -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        defer { next += 1 }
        return next
    }
}

// MARK: - Mesh

final class IntegrationMesh: @unchecked Sendable {
    static let nodeNumbers: [UInt32] = [0x1111_0001, 0x2222_0002, 0x3333_0003, 0x4444_0004]
    static let names = ["A", "B", "C", "D"]
    static let sharedKey = try! CrewKey(bytes: Data(repeating: 0x5A, count: 32))
    static let otherKey = try! CrewKey(bytes: Data(repeating: 0xA5, count: 32))

    static var quietDelivery: DeliveryConfig { DeliveryConfig() }

    /// Heartbeats off: they would add a periodic sleeper and a write to every node.
    static var quietSession: SessionConfig { SessionConfig(heartbeatIntervalMs: 0) }

    let clock: ManualClock
    let endpoints: [IntegrationEndpoint]
    let tempDir: URL

    var a: IntegrationEndpoint { endpoints[0] }
    var b: IntegrationEndpoint { endpoints[1] }
    var c: IntegrationEndpoint { endpoints[2] }

    private let classifier: CrewCipher
    private let lock = NSLock()
    private var _rule: IntegrationRule = IntegrationRules.deliverAll
    private var _source: [IntegrationAirPacket] = []
    private var _records: [IntegrationAirRecord] = []
    private var kindCounters: [String: Int] = [:]
    private var occurrences: [OccurrenceKey: Int] = [:]
    private var _quiesceTimeouts = 0

    private struct OccurrenceKey: Hashable {
        var from: Int
        var to: Int
        var digest: UInt64
    }

    private struct Scheduled {
        var due: Int64
        var order: Int
        var run: @Sendable () -> Void
    }
    private var scheduled: [Scheduled] = []
    private var nextOrder = 0

    private init(endpoints: [IntegrationEndpoint], clock: ManualClock, tempDir: URL, classifier: CrewCipher) {
        self.endpoints = endpoints
        self.clock = clock
        self.tempDir = tempDir
        self.classifier = classifier
    }

    /// Builds the mesh, starts every session, waits for `.ready`, then starts the engines.
    static func make(
        nodes count: Int = 2,
        keys: [Int: CrewKey] = [:],
        ack: MockNode.AckPolicy = .ackAll,
        delivery: DeliveryConfig = IntegrationMesh.quietDelivery,
        sessionConfig: SessionConfig = IntegrationMesh.quietSession,
        fileStoreNodes: Set<Int> = [],
        startEngines: Bool = true,
        seed: UInt64? = nil,
        nodeSetup: ((Int, MockNode) -> Void)? = nil
    ) async -> IntegrationMesh {
        let clock = ManualClock()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("integration-\(UUID().uuidString)", isDirectory: true)
        var endpoints: [IntegrationEndpoint] = []
        for i in 0..<count {
            let key = keys[i] ?? sharedKey
            let store: DeliveryStore
            if fileStoreNodes.contains(i) {
                store = FileDeliveryStore(url: tempDir.appendingPathComponent("node\(i).json"), clock: clock)
            } else {
                store = InMemoryDeliveryStore()
            }
            let endpoint = IntegrationEndpoint(
                index: i, name: names[i], nodeNum: nodeNumbers[i], crewKey: key, clock: clock,
                sessionConfig: sessionConfig, deliveryConfig: delivery, store: store, seed: seed)
            endpoint.node.myNodeNum = nodeNumbers[i]
            endpoint.node.longName = "Node \(names[i])"
            endpoint.node.shortName = "N\(names[i])"
            endpoint.node.ackPolicy = ack
            endpoint.node.useCrew(key)
            nodeSetup?(i, endpoint.node)
            endpoints.append(endpoint)
        }
        let mesh = IntegrationMesh(
            endpoints: endpoints, clock: clock, tempDir: tempDir,
            classifier: CrewCipher(crewKey: keys[0] ?? sharedKey))
        mesh.install()
        for e in endpoints { await e.prepare() }
        for e in endpoints { await e.startSession() }
        for e in endpoints {
            let ok = await eventually { await e.isReady() }
            XCTAssertTrue(ok, "node \(e.name) never became ready")
        }
        if startEngines {
            for e in endpoints { await e.startEngine() }
        }
        return mesh
    }

    func shutdown() async {
        for e in endpoints { await e.shutdown() }
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Rule and logs

    var rule: IntegrationRule {
        get { lock.lock(); defer { lock.unlock() }; return _rule }
        set { lock.lock(); defer { lock.unlock() }; _rule = newValue }
    }

    /// Every phone packet a node accepted, in order (one entry per packet, not per destination).
    var sourcePackets: [IntegrationAirPacket] {
        lock.lock(); defer { lock.unlock() }
        return _source
    }

    /// Every (packet, destination) decision, in order.
    var records: [IntegrationAirRecord] {
        lock.lock(); defer { lock.unlock() }
        return _records
    }

    func source(from node: Int, kind: IntegrationKind) -> [IntegrationAirPacket] {
        sourcePackets.filter { $0.from == node && $0.kind == kind }
    }

    /// Crew packets of `kind` from `node`, first transmissions only (retries repeat the payload).
    func uniqueSource(from node: Int, kind: IntegrationKind) -> [IntegrationAirPacket] {
        var seen = Set<Data>()
        return source(from: node, kind: kind).filter { seen.insert($0.payload).inserted }
    }

    // MARK: Air

    private func install() {
        for endpoint in endpoints {
            let index = endpoint.index
            endpoint.transport.responder = { [weak self, weak endpoint] toRadio in
                guard let endpoint else { return [] }
                let replies = endpoint.node.respond(to: toRadio)
                guard let self, case .packet(let packet)? = toRadio.payloadVariant else { return replies }
                return self.onPhonePacket(from: index, packet, replies: replies)
            }
        }
    }

    private func onPhonePacket(from index: Int, _ packet: MeshPacket, replies: [MockTransport.Reply]) -> [MockTransport.Reply] {
        let endpoint = endpoints[index]
        // A refused packet never reaches the radio.
        guard endpoint.node.rejectWith == nil else { return replies }
        var out = replies
        if let model = endpoint.queueModel {
            let (free, needsDrain) = model.admit()
            out = Self.rewriteQueueStatus(replies, free: UInt32(free), maxlen: UInt32(model.capacity))
            if needsDrain { scheduleDrain(endpoint, model) }
        }
        carry(packet, from: index)
        return endpoint.applyQueueStatusHold(out)
    }

    private static func rewriteQueueStatus(_ replies: [MockTransport.Reply], free: UInt32, maxlen: UInt32) -> [MockTransport.Reply] {
        replies.map { reply in
            guard case .fromRadio(var message) = reply, case .queueStatus(var q)? = message.payloadVariant else { return reply }
            q.free = free
            q.maxlen = maxlen
            message.queueStatus = q
            return .fromRadio(message)
        }
    }

    private func scheduleDrain(_ endpoint: IntegrationEndpoint, _ model: IntegrationQueueModel) {
        schedule(afterMs: model.drainMs) { [weak self, weak endpoint] in
            guard let self, let endpoint else { return }
            let (free, again) = model.drainOne()
            endpoint.transport.emit(Fixtures.queueStatus(res: 0, free: UInt32(free), maxlen: UInt32(model.capacity), meshPacketId: 0))
            if again { self.scheduleDrain(endpoint, model) }
        }
    }

    private func carry(_ packet: MeshPacket, from index: Int) {
        guard case .decoded(let data)? = packet.payloadVariant else { return }
        let sender = endpoints[index]
        let now = clock.nowMs()
        var kind = IntegrationKind.other
        var msgId: UInt64?
        var digest = IntegrationHash.combine(
            seed: UInt64(data.portnum.rawValue), [IntegrationHash.digest(data.payload)])
        if data.portnum.rawValue == MeshKit.privateAppPort,
           let opened = try? classifier.open(data.payload, fromNode: sender.nodeNum) {
            msgId = opened.msgId
            switch opened.body {
            case .text: kind = .text
            case .receipts: kind = .receipts
            case .rosterAnnounce: kind = .roster
            case .event: kind = .event
            }
            digest = Self.contentDigest(opened)
        }
        let (sourceSeq, kindSeq): (Int, Int) = {
            lock.lock(); defer { lock.unlock() }
            let key = "\(index)/\(kind)"
            let k = kindCounters[key, default: 0]
            kindCounters[key] = k + 1
            return (_source.count, k)
        }()
        var base = IntegrationAirPacket(
            sourceSeq: sourceSeq, from: index, fromNum: sender.nodeNum, to: -1, destAddress: packet.to,
            id: packet.id, channel: packet.channel, portNum: data.portnum.rawValue, payload: data.payload,
            wantAck: packet.wantAck, hopLimit: packet.hopLimit, kind: kind, kindSeq: kindSeq, msgId: msgId,
            timeMs: now, digest: digest, occurrence: 0)
        lock.lock(); _source.append(base); lock.unlock()

        let rule = self.rule
        for j in endpoints.indices where j != index {
            if packet.to != MeshKit.broadcastNode, packet.to != endpoints[j].nodeNum { continue }
            base.to = j
            base.occurrence = {
                lock.lock(); defer { lock.unlock() }
                let key = OccurrenceKey(from: index, to: j, digest: digest)
                let k = occurrences[key, default: 0]
                occurrences[key] = k + 1
                return k
            }()
            let fate = rule(base)
            let delivery = base
            switch fate {
            case .drop:
                record(delivery, fate, arrived: false)
            case .deliver:
                record(delivery, fate, arrived: deliver(delivery))
            case .duplicate(let extra):
                var arrived = false
                for _ in 0...max(0, extra) { arrived = deliver(delivery) || arrived }
                record(delivery, fate, arrived: arrived)
            case .delay(let ms):
                record(delivery, fate, arrived: true)
                schedule(afterMs: ms) { [weak self] in _ = self?.deliver(delivery) }
            }
        }
    }

    /// The plaintext, not the sealed bytes. The msgId comes from the injected nonce source
    /// for texts but from the cipher's own CSPRNG for receipts, so only texts include it.
    private static func contentDigest(_ opened: OpenedEnvelope) -> UInt64 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let body = IntegrationHash.digest((try? encoder.encode(opened.body)) ?? Data())
        if case .text = opened.body {
            return IntegrationHash.combine(seed: 1, [body, opened.msgId])
        }
        return IntegrationHash.combine(seed: 2, [body])
    }

    private func record(_ packet: IntegrationAirPacket, _ fate: IntegrationFate, arrived: Bool) {
        lock.lock(); defer { lock.unlock() }
        _records.append(IntegrationAirRecord(packet: packet, fate: fate, arrived: arrived))
    }

    /// Injects the packet into the destination as the node would hand it to its phone.
    /// Returns false (and drops it) if the destination's link is down.
    @discardableResult
    func deliver(_ packet: IntegrationAirPacket) -> Bool {
        let dest = endpoints[packet.to]
        guard dest.transport.isConnected else { return false }
        dest.noteInjected()
        // One relay hop used: hop_start is what the sender set, hop_limit what is left.
        dest.transport.emit(dest.node.inject(
            from: packet.fromNum, to: packet.destAddress, id: packet.id, channel: packet.channel,
            portNum: PortNum(rawValue: packet.portNum) ?? .privateApp, payload: packet.payload,
            hopLimit: packet.hopLimit > 0 ? packet.hopLimit - 1 : 0, hopStart: packet.hopLimit,
            wantAck: packet.wantAck))
        return true
    }

    /// Re-injects a source packet (a late or replayed copy) at `destination`, bypassing the rule.
    @discardableResult
    func replay(_ source: IntegrationAirPacket, to destination: Int) -> Bool {
        var p = source
        p.to = destination
        return deliver(p)
    }

    // MARK: Time

    private func schedule(afterMs ms: Int64, _ run: @escaping @Sendable () -> Void) {
        lock.lock(); defer { lock.unlock() }
        nextOrder += 1
        scheduled.append(Scheduled(due: clock.nowMs() + ms, order: nextOrder, run: run))
    }

    private var nextScheduledDue: Int64? {
        lock.lock(); defer { lock.unlock() }
        return scheduled.map(\.due).min()
    }

    private func popDue(upTo limit: Int64) -> Scheduled? {
        lock.lock(); defer { lock.unlock() }
        guard let i = scheduled.indices.min(by: {
            (scheduled[$0].due, scheduled[$0].order) < (scheduled[$1].due, scheduled[$1].order)
        }), scheduled[i].due <= limit else { return nil }
        return scheduled.remove(at: i)
    }

    /// Lets queued tasks run. A real 1 ms pause is the same kind of polling `eventually` does.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }

    /// How often `quiesce` gave up. A run with timeouts may have let time move while a
    /// task was still reacting, so it is not deterministic.
    var quiesceTimeouts: Int { lock.withLock { _quiesceTimeouts } }

    struct Fingerprint: Equatable {
        var registrations: Int
        var sleepers: Int
        var scheduled: Int
        var source: Int
        var records: Int
        /// Per endpoint: writes, published updates, injected and handled packets.
        var endpoints: [[Int]]
        /// No injected packet is still on its way to an engine.
        var drained: Bool
    }

    private func fingerprint() -> Fingerprint {
        let (scheduledCount, sourceCount, recordCount) = lock.withLock { (scheduled.count, _source.count, _records.count) }
        let perEndpoint = endpoints.map { [$0.transport.sent.count, $0.log.count, $0.injected, $0.handled] }
        return Fingerprint(
            registrations: clock.registrations, sleepers: clock.sleeperCount, scheduled: scheduledCount,
            source: sourceCount, records: recordCount, endpoints: perEndpoint,
            drained: endpoints.allSatisfy { $0.handled >= $0.injected })
    }

    /// Waits (real time) until nothing in the mesh moves: the fingerprint is unchanged for
    /// `stableRounds` rounds in a row (a round is ~1 ms: `Task.sleep` overshoots) and no
    /// packet is in flight. `since`: the fingerprint taken just before an event was fired;
    /// until the first visible effect of that event shows (briefly bounded), the mesh does
    /// not count as quiet, so a slow-to-start task cannot look idle. Gives up after
    /// `maxRounds` (a broken test must not hang) and counts that in `quiesceTimeouts`.
    ///
    /// Under `IntegrationSerialExecutor` (the soak runs) none of that guessing is needed:
    /// it waits until no task is runnable, which no amount of thread contention can fake.
    @discardableResult
    func quiesce(since baseline: Fingerprint? = nil) async -> Bool {
        if IntegrationSerialExecutor.shared.isInstalled {
            if await IntegrationSerialExecutor.shared.waitUntilIdle(), fingerprint().drained { return true }
            lock.withLock { _quiesceTimeouts += 1 }
            return false
        }
        let stableRounds = 3, changeRounds = 20, maxRounds = 3_000, idleUndrainedRounds = 200
        var last = fingerprint()
        var waitingForChange = baseline == last
        var stable = 0
        for round in 1...maxRounds {
            for _ in 0..<8 { await Task.yield() }
            try? await Task.sleep(nanoseconds: 50_000)
            let now = fingerprint()
            if now != last {
                last = now
                stable = 0
                waitingForChange = false
                continue
            }
            if waitingForChange {
                if round < changeRounds { continue }
                waitingForChange = false
            }
            stable += 1
            if now.drained, stable >= stableRounds { return true }
            // A session that swallowed a packet (stopped mid-flight) would never drain.
            if stable >= idleUndrainedRounds { break }
        }
        lock.withLock { _quiesceTimeouts += 1 }
        return false
    }

    /// Moves the shared clock forward one due event at a time (the earliest clock
    /// sleeper or mesh delivery/drain; on a tie the mesh event first, then sleepers by
    /// `ManualClock.rank`), and lets the mesh go quiet after each one. With one event in
    /// flight at a time, the order things happen in, and so the times every packet is
    /// written and read at, do not depend on how the tasks get scheduled.
    func advance(byMs ms: Int64) async {
        await advance(byMs: ms, settleFirst: true)
    }

    /// `settleFirst: false` only when nothing ran since the last `advance` ended quiet.
    private func advance(byMs ms: Int64, settleFirst: Bool) async {
        let target = clock.nowMs() + ms
        if settleFirst { await quiesce() }
        while true {
            let sleeperDue = clock.nextDeadline
            if let meshDue = nextScheduledDue, meshDue <= target, meshDue <= (sleeperDue ?? .max),
               let event = popDue(upTo: meshDue) {
                let before = fingerprint()
                clock.jump(toMs: event.due)
                event.run()
                await quiesce(since: before)
            } else if let sleeperDue, sleeperDue <= target {
                let before = fingerprint()
                clock.wakeNext(upTo: sleeperDue)
                await quiesce(since: before)
            } else {
                break
            }
        }
        clock.jump(toMs: target)
    }

    /// Advances in `stepMs` steps until `condition` holds; false if `maxMs` ran out first.
    /// `condition` must only read state: it is the only thing that runs between steps.
    @discardableResult
    func advance(until condition: @Sendable () async -> Bool, maxMs: Int64, stepMs: Int64 = 500) async -> Bool {
        var elapsed: Int64 = 0
        while true {
            if await condition() { return true }
            if elapsed >= maxMs { return false }
            await advance(byMs: stepMs, settleFirst: elapsed == 0)
            elapsed += stepMs
        }
    }

    // MARK: Waiting without moving time

    func waitFor(
        _ what: String, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @escaping @Sendable () async -> Bool
    ) async {
        let ok = await eventually(condition)
        XCTAssertTrue(ok, "timed out waiting for: \(what)", file: file, line: line)
    }

    func waitForState(
        _ endpoint: IntegrationEndpoint, _ msgId: UInt64, _ state: DeliveryState,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        await waitFor("\(endpoint.name) message \(msgId) -> \(state)", file: file, line: line) {
            await endpoint.state(msgId) == state
        }
    }

    func waitForIncoming(
        _ endpoint: IntegrationEndpoint, count: Int, file: StaticString = #filePath, line: UInt = #line
    ) async {
        await waitFor("\(endpoint.name) incoming texts >= \(count)", file: file, line: line) {
            endpoint.log.incomingTexts.count >= count
        }
    }

    func waitReady(_ endpoint: IntegrationEndpoint, file: StaticString = #filePath, line: UInt = #line) async {
        await waitFor("\(endpoint.name) session ready", file: file, line: line) { await endpoint.isReady() }
    }

    /// Writes of crew packets of `kind` from `endpoint`'s phone to its node (all attempts).
    func sentCount(_ endpoint: IntegrationEndpoint, kind: IntegrationKind) -> Int {
        source(from: endpoint.index, kind: kind).count
    }
}

// MARK: - Base test case

class IntegrationTestCase: XCTestCase {
    private var meshes: [IntegrationMesh] = []

    override func tearDown() async throws {
        for mesh in meshes { await mesh.shutdown() }
        meshes = []
    }

    func makeMesh(
        nodes: Int = 2,
        keys: [Int: CrewKey] = [:],
        ack: MockNode.AckPolicy = .ackAll,
        delivery: DeliveryConfig = IntegrationMesh.quietDelivery,
        sessionConfig: SessionConfig = IntegrationMesh.quietSession,
        fileStoreNodes: Set<Int> = [],
        startEngines: Bool = true,
        seed: UInt64? = nil,
        nodeSetup: ((Int, MockNode) -> Void)? = nil
    ) async -> IntegrationMesh {
        let mesh = await IntegrationMesh.make(
            nodes: nodes, keys: keys, ack: ack, delivery: delivery, sessionConfig: sessionConfig,
            fileStoreNodes: fileStoreNodes, startEngines: startEngines, seed: seed, nodeSetup: nodeSetup)
        meshes.append(mesh)
        return mesh
    }
}
