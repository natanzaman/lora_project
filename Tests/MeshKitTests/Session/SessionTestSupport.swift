import Foundation
import MeshProto
import SwiftProtobuf
import XCTest
@testable import MeshKit

/// Scripted ids: first the `script` values, then `start`, `start + 1` ... The
/// handshake nonce is the first value taken, so packet ids follow it.
final class SessionIdSource: @unchecked Sendable {
    private let lock = NSLock()
    private var scripted: [UInt32]
    private var next: UInt32

    init(script: [UInt32] = [], start: UInt32 = 1000) {
        scripted = script
        next = start
    }

    func take() -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        if !scripted.isEmpty { return scripted.removeFirst() }
        defer { next += 1 }
        return next
    }
}

final class SessionRandomSource: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Double

    init(_ value: Double = 0.5) { current = value }

    var value: Double {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); defer { lock.unlock() }; current = newValue }
    }
}

/// Drains an `AsyncStream` in the background so a test can ask "what arrived".
final class SessionCollector<Element: Sendable>: @unchecked Sendable {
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

    /// Waits (real time, ~2 s max) until `predicate` holds for the items so far.
    @discardableResult
    func wait(_ predicate: @escaping @Sendable ([Element]) -> Bool) async -> Bool {
        await eventually { predicate(self.items) }
    }

    @discardableResult
    func waitForCount(_ count: Int) async -> Bool {
        await wait { $0.count >= count }
    }
}

extension SessionCollector where Element == SessionEvent {
    var logs: [String] {
        items.compactMap { if case .log(let s) = $0 { return s } else { return nil } }
    }

    var states: [SessionState] {
        items.compactMap { if case .state(let s) = $0 { return s } else { return nil } }
    }

    var positions: [NodePosition] {
        items.compactMap { if case .position(let p) = $0 { return p } else { return nil } }
    }

    var packets: [ReceivedPacket] {
        items.compactMap { if case .packet(let p) = $0 { return p } else { return nil } }
    }

    var nodeUpdates: [MeshNode] {
        items.compactMap { if case .nodeUpdated(let n) = $0 { return n } else { return nil } }
    }

    var handshakeCompletes: [MyNodeSummary] {
        items.compactMap { if case .handshakeComplete(let s) = $0 { return s } else { return nil } }
    }

    var debugTexts: [String] {
        items.compactMap { if case .debugText(let s) = $0 { return s } else { return nil } }
    }

    var queueStatuses: [(free: Int, maxlen: Int)] {
        items.compactMap { if case .queueStatus(let f, let m) = $0 { return (f, m) } else { return nil } }
    }

    /// Everything except diagnostics (`.log` and its typed twin `.note`), for order assertions.
    var nonLog: [SessionEvent] {
        items.filter {
            switch $0 {
            case .log, .note: return false
            default: return true
            }
        }
    }

    func hasLog(containing text: String) -> Bool {
        logs.contains { $0.contains(text) }
    }

    @discardableResult
    func waitForLog(_ text: String) async -> Bool {
        await eventually { self.hasLog(containing: text) }
    }

    @discardableResult
    func waitForHandshakeCompletes(_ count: Int) async -> Bool {
        await eventually { self.handshakeCompletes.count >= count }
    }

    /// Until a `.state(.ready)` event was delivered (the session's own state flips earlier).
    @discardableResult
    func waitForReadyEvent() async -> Bool {
        await eventually { self.states.contains { if case .ready = $0 { return true } else { return false } } }
    }
}

extension SessionCollector where Element == PacketSenderEvent {
    var results: [(id: UInt32, outcome: PacketOutcome)] {
        items.compactMap { if case .result(let id, let o) = $0 { return (id, o) } else { return nil } }
    }

    func outcomes(for id: UInt32) -> [PacketOutcome] {
        results.filter { $0.id == id }.map(\.outcome)
    }

    @discardableResult
    func waitForOutcome(_ id: UInt32, _ outcome: PacketOutcome) async -> Bool {
        await eventually { self.outcomes(for: id).contains(outcome) }
    }

    @discardableResult
    func waitForResults(_ count: Int) async -> Bool {
        await eventually { self.results.count >= count }
    }
}

/// A Session wired to a `MockTransport`, a `MockNode`, a `ManualClock` and
/// scripted ids and jitter, with both event streams already collected.
final class SessionRig: @unchecked Sendable {
    /// Heartbeats and queue probes off, so a test counting clock sleepers or heartbeats sees only
    /// what it expects (`SessionQueueProbeTests` turns the probe on).
    static var quietConfig: SessionConfig { SessionConfig(heartbeatIntervalMs: 0, queueProbeAfterMs: nil) }

    let transport: MockTransport
    let node: MockNode
    let clock: ManualClock
    let ids: SessionIdSource
    let random: SessionRandomSource
    let session: Session
    let events: SessionCollector<SessionEvent>
    let senderEvents: SessionCollector<PacketSenderEvent>
    let received: SessionCollector<ReceivedPacket>
    let positionStream: SessionCollector<NodePosition>

    private init(
        config: SessionConfig, ids: SessionIdSource, random: SessionRandomSource,
        installNode: Bool, sendGate: SendGate?, setsRadioClock: Bool
    ) async {
        let transport = MockTransport()
        let node = MockNode()
        let clock = ManualClock()
        if installNode { node.install(on: transport) }
        node.deferReplies = { [weak transport] delayMs, replies in
            // The due time is fixed now, not when the task first runs.
            let due = clock.nowMs() + delayMs
            Task {
                let wait = due - clock.nowMs()
                if wait > 0 {
                    do { try await clock.sleep(forMs: wait) } catch { return }
                }
                transport?.emit(replies)
            }
        }
        let session = Session(
            transport: sendGate.map { GatedTransport(inner: transport, gate: $0) } ?? transport,
            clock: clock, config: config,
            random: { random.value }, idSource: { ids.take() }, setsRadioClock: setsRadioClock)
        self.transport = transport
        self.node = node
        self.clock = clock
        self.ids = ids
        self.random = random
        self.session = session
        events = SessionCollector(await session.sessionEvents())
        senderEvents = SessionCollector(await session.events())
        received = SessionCollector(await session.receivedPackets())
        positionStream = SessionCollector(await session.positions())
    }

    static func make(
        config: SessionConfig = SessionRig.quietConfig, ids: SessionIdSource = SessionIdSource(),
        random: SessionRandomSource = SessionRandomSource(0.5), installNode: Bool = true,
        sendGate: SendGate? = nil, setsRadioClock: Bool = false
    ) async -> SessionRig {
        await SessionRig(
            config: config, ids: ids, random: random, installNode: installNode, sendGate: sendGate,
            setsRadioClock: setsRadioClock)
    }

    // MARK: Driving

    func start() async { await session.start() }

    func startAndWaitReady(file: StaticString = #filePath, line: UInt = #line) async {
        await session.start()
        await waitReady(file: file, line: line)
    }

    func waitReady(file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await eventually { [session] in
            if case .ready = await session.state() { return true } else { return false }
        }
        let actual = await session.state()
        XCTAssertTrue(ok, "session never became ready; state: \(actual)", file: file, line: line)
    }

    func waitState(_ expected: SessionState, file: StaticString = #filePath, line: UInt = #line) async {
        let ok = await eventually { [session] in await session.state() == expected }
        let actual = await session.state()
        XCTAssertTrue(ok, "expected state \(expected), still \(actual)", file: file, line: line)
    }

    func advance(_ ms: Int64) async { await clock.advance(byMs: ms) }

    /// Real-time pause for asserting that something did NOT happen.
    func settle(ms: UInt64 = 40) async {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
    }

    func stop() async {
        await session.stop()
    }

    // MARK: Inspection

    var ownNum: UInt32 { Fixtures.ownNodeNum }
    var sentToRadio: [ToRadio] { transport.sentToRadio }
    var sentPackets: [MeshPacket] { Fixtures.packets(in: sentToRadio) }
    var wantConfigNonces: [UInt32] { Fixtures.wantConfigIds(in: sentToRadio) }

    /// Waits until the node saw `count` want_config requests.
    @discardableResult
    func waitForHandshakes(_ count: Int) async -> Bool {
        await eventually { [node] in node.wantConfigNonces.count >= count }
    }

    /// Sends a want-ack packet and returns its id.
    @discardableResult
    func sendPacket(
        _ payload: [UInt8] = [1, 2, 3], to: UInt32 = MeshKit.broadcastNode, wantAck: Bool = true,
        channel: UInt32 = 0
    ) async throws -> UInt32 {
        try await session.send(OutgoingPacket(payload: Data(payload), to: to, channel: channel, wantAck: wantAck))
    }

    /// Pushes a node-side reply sequence and waits until the session has handled it
    /// (the next marker log would be racy; callers wait on their own condition).
    func emit(_ replies: [MockTransport.Reply]) { transport.emit(replies) }
}

/// Runs `operation` and returns the error it throws (nil if it succeeds).
func sessionThrownError<T>(_ operation: () async throws -> T) async -> Error? {
    do {
        _ = try await operation()
        return nil
    } catch {
        return error
    }
}

/// `XCTAssertTrue` cannot take an `await` in its autoclosure.
func sessionAssertTrue(
    _ condition: @autoclosure () async -> Bool, _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath, line: UInt = #line
) async {
    let value = await condition()
    XCTAssertTrue(value, message(), file: file, line: line)
}

func sessionUnwrap<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}

/// Waits (real time, ~2 s) for `condition` and fails the test if it never holds.
func sessionWaitFor(
    _ condition: @escaping @Sendable () async -> Bool, file: StaticString = #filePath, line: UInt = #line
) async {
    let ok = await eventually(condition)
    XCTAssertTrue(ok, "timed out waiting for a condition", file: file, line: line)
}


/// Holds chosen writes on their way to the `MockTransport` (the caller keeps the session's
/// write lock meanwhile) until `releaseAll`. Used through `SessionRig.make(sendGate:)`.
final class SendGate: @unchecked Sendable {
    private let lock = NSLock()
    private var predicate: (@Sendable (ToRadio) -> Bool)?
    private var parked: [CheckedContinuation<Void, Never>] = []

    /// Holds every write for which `matching` is true, from now until `releaseAll`.
    func hold(matching: @escaping @Sendable (ToRadio) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        predicate = matching
    }

    /// Holds broadcast text writes (`TEXT_MESSAGE_APP`): packets no gate or admin logic touches.
    func holdTextPackets() {
        hold { toRadio in
            guard case .packet(let p)? = toRadio.payloadVariant, case .decoded(let d)? = p.payloadVariant else { return false }
            return d.portnum == .textMessageApp
        }
    }

    var heldCount: Int { lock.lock(); defer { lock.unlock() }; return parked.count }

    /// Lets the held writes go, in order, and stops holding.
    func releaseAll() {
        let all: [CheckedContinuation<Void, Never>] = {
            lock.lock(); defer { lock.unlock() }
            predicate = nil
            defer { parked = [] }
            return parked
        }()
        for continuation in all { continuation.resume() }
    }

    fileprivate func passThrough(_ data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            let hold = predicate.map { p in (try? ToRadio(serializedBytes: data)).map(p) ?? false } ?? false
            if hold { parked.append(continuation) }
            lock.unlock()
            if !hold { continuation.resume() }
        }
    }
}

/// A `MockTransport` seen through a `SendGate`.
final class GatedTransport: MeshTransport, @unchecked Sendable {
    private let inner: MockTransport
    private let gate: SendGate

    init(inner: MockTransport, gate: SendGate) {
        self.inner = inner
        self.gate = gate
    }

    var events: AsyncStream<TransportEvent> { inner.events }
    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }

    func send(_ toRadio: Data) async throws {
        await gate.passThrough(toRadio)
        try await inner.send(toRadio)
    }
}
