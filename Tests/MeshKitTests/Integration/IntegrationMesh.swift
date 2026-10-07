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

    /// A value in [0, 1) that depends only on `seed` and `parts`, not on call order,
    /// so a rule built on it stays deterministic however the tasks interleave.
    static func unit(seed: UInt64, _ parts: UInt64...) -> Double {
        var h = mix(seed)
        for p in parts { h = mix(h ^ mix(p)) }
        return Double(h >> 11) / Double(1 << 53)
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

    var incomingTexts: [IncomingText] {
        items.compactMap { if case .incomingText(let t) = $0 { return t } else { return nil } }
    }

    var dropped: [(fromNode: UInt32, reason: String)] {
        items.compactMap { if case .dropped(let n, let r) = $0 { return (n, r) } else { return nil } }
    }

    /// The states a message went through, consecutive repeats collapsed.
    func states(of msgId: UInt64) -> [DeliveryState] {
        var out: [DeliveryState] = []
        for update in items {
            guard case .outbound(let m) = update, m.msgId == msgId else { continue }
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
    case text, receipts, roster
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

    /// Independent per-packet loss, deterministic in (`seed`, packet).
    static func randomLoss(_ probability: Double, seed: UInt64) -> IntegrationRule {
        { p in
            IntegrationHash.unit(seed: seed, UInt64(p.from), UInt64(p.id), UInt64(p.to)) < probability
                ? .drop : .deliver
        }
    }

    /// Loss, duplication and delay mixed, deterministic in (`seed`, packet).
    static func chaos(loss: Double, duplicate: Double, delay: Double, maxDelayMs: Int64, seed: UInt64) -> IntegrationRule {
        { p in
            let r = IntegrationHash.unit(seed: seed, UInt64(p.from), UInt64(p.id), UInt64(p.to))
            if r < loss { return .drop }
            if r < loss + duplicate { return .duplicate(extra: 1) }
            if r < loss + duplicate + delay {
                let d = IntegrationHash.unit(seed: seed &+ 1, UInt64(p.from), UInt64(p.id), UInt64(p.to))
                return .delay(ms: Int64(d * Double(maxDelayMs)) + 1)
            }
            return .deliver
        }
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
    private let nonces: IntegrationNonceSource
    private let lock = NSLock()
    private var _engine: DeliveryEngine?
    private var _store: DeliveryStore
    private var _queueModel: IntegrationQueueModel?
    private var updatesTask: Task<Void, Never>?
    private var forwardTask: Task<Void, Never>?

    init(
        index: Int, name: String, nodeNum: UInt32, crewKey: CrewKey, clock: ManualClock,
        sessionConfig: SessionConfig, deliveryConfig: DeliveryConfig, store: DeliveryStore
    ) {
        self.index = index
        self.name = name
        self.nodeNum = nodeNum
        self.crewKey = crewKey
        self.cipher = CrewCipher(crewKey: crewKey)
        self.clock = clock
        self.deliveryConfig = deliveryConfig
        self.nonces = IntegrationNonceSource(nodeIndex: index)
        self._store = store
        // Disjoint id ranges per node: the handshake nonce is the first value taken.
        let ids = IntegrationIdSource(start: UInt32(1000 + index * 1_000_000))
        session = Session(
            transport: transport, clock: clock, config: sessionConfig,
            random: { 0.5 }, idSource: { ids.take() })
    }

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
            }
        }
    }

    private func makeEngine() -> DeliveryEngine {
        let nonces = self.nonces
        return DeliveryEngine(
            cipher: cipher, sender: session, store: store, clock: clock, config: deliveryConfig,
            channelIndex: 0, random: { 0.5 }, nonceSource: { nonces.next() })
    }

    private func attachUpdates(_ engine: DeliveryEngine) async {
        let stream = await engine.updates()
        let log = self.log
        updatesTask?.cancel()
        updatesTask = Task { for await update in stream { log.append(update) } }
    }

    func startEngine() async { await engine.start() }

    func stopEngine() async { await engine.stop() }

    /// An app restart: the old engine stops (persisting), a new one loads `newStore`
    /// (default: the same store object) and starts.
    func restartEngine(store newStore: DeliveryStore? = nil) async {
        await engine.stop()
        lock.withLock { if let newStore { _store = newStore } }
        let fresh = makeEngine()
        lock.withLock { _engine = fresh }
        await attachUpdates(fresh)
        await fresh.start()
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

    /// Defaults, except the replay window's trailing save is parked far away so it does
    /// not add a clock sleeper to every test (same trick as the delivery tests).
    static var quietDelivery: DeliveryConfig {
        var c = DeliveryConfig()
        c.replaySaveIntervalMs = 100 * 3_600_000
        return c
    }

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
                sessionConfig: sessionConfig, deliveryConfig: delivery, store: store)
            endpoint.node.myNodeNum = nodeNumbers[i]
            endpoint.node.longName = "Node \(names[i])"
            endpoint.node.shortName = "N\(names[i])"
            endpoint.node.ackPolicy = ack
            endpoint.node.crewPsk = key.psk
            nodeSetup?(i, endpoint.node)
            endpoints.append(endpoint)
        }
        let mesh = IntegrationMesh(
            endpoints: endpoints, clock: clock, tempDir: tempDir,
            classifier: CrewCipher(crewKey: keys[0] ?? sharedKey))
        mesh.install()
        for e in endpoints { await e.prepare() }
        for e in endpoints { await e.session.start() }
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
        return out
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
        if data.portnum.rawValue == MeshKit.privateAppPort,
           let opened = try? classifier.open(data.payload, fromNode: sender.nodeNum) {
            msgId = opened.msgId
            switch opened.body {
            case .text: kind = .text
            case .receipts: kind = .receipts
            case .rosterAnnounce: kind = .roster
            }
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
            timeMs: now)
        lock.lock(); _source.append(base); lock.unlock()

        let rule = self.rule
        for j in endpoints.indices where j != index {
            if packet.to != MeshKit.broadcastNode, packet.to != endpoints[j].nodeNum { continue }
            base.to = j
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

    /// Moves the shared clock forward, delivering delayed packets and queue drains at
    /// their exact due times and letting the tasks react in between.
    func advance(byMs ms: Int64) async {
        let target = clock.nowMs() + ms
        while let event = popDue(upTo: target) {
            let delta = event.due - clock.nowMs()
            if delta > 0 {
                await clock.advance(byMs: delta)
                await settle()
            }
            event.run()
            await settle()
        }
        let rest = target - clock.nowMs()
        if rest > 0 { await clock.advance(byMs: rest) }
        await settle()
    }

    /// Advances in `stepMs` steps until `condition` holds; false if `maxMs` ran out first.
    @discardableResult
    func advance(until condition: @Sendable () async -> Bool, maxMs: Int64, stepMs: Int64 = 500) async -> Bool {
        var elapsed: Int64 = 0
        while true {
            if await condition() { return true }
            if elapsed >= maxMs { return false }
            await advance(byMs: stepMs)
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
        nodeSetup: ((Int, MockNode) -> Void)? = nil
    ) async -> IntegrationMesh {
        let mesh = await IntegrationMesh.make(
            nodes: nodes, keys: keys, ack: ack, delivery: delivery, sessionConfig: sessionConfig,
            fileStoreNodes: fileStoreNodes, startEngines: startEngines, nodeSetup: nodeSetup)
        meshes.append(mesh)
        return mesh
    }
}
