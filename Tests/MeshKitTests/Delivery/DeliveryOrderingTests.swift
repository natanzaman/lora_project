import XCTest
@testable import MeshKit

/// A store whose `save` suspends while closed, to force the actor re-entrancy
/// interleavings (persist awaits while other engine tasks run).
actor DeliveryGatedStore: DeliveryStore {
    struct Unavailable: Error {}

    private let inner = InMemoryDeliveryStore()
    private var closed = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func close() { closed = true }

    /// Resumes the suspended saves, failing them if `failing`; later saves succeed.
    func open(failing: Bool = false) {
        closed = false
        let pending = waiters
        waiters = []
        for w in pending { w.resume(returning: failing) }
    }

    /// Saves currently suspended.
    var waiting: Int { waiters.count }

    func load() async throws -> DeliverySnapshot? { try await inner.load() }

    func save(_ snapshot: DeliverySnapshot) async throws {
        if closed, await withCheckedContinuation({ waiters.append($0) }) { throw Unavailable() }
        try await inner.save(snapshot)
    }
}

final class DeliveryOrderingTests: XCTestCase {
    private let me = DeliveryHarness.me

    /// Fails unless every msgId's `.outbound` updates never go backwards in
    /// (state rank, attempts, updatedAtMs) (these scenarios have no refunds).
    private func assertCausal(
        _ items: [DeliveryUpdate], file: StaticString = #filePath, line: UInt = #line
    ) {
        var last: [UInt64: OutboundMessage] = [:]
        for case .record(.outbound(let m)) in items where !m.isEvent {
            if let prev = last[m.msgId] {
                let rank = m.state == .failed ? Int.max : m.state.rank
                let prevRank = prev.state == .failed ? Int.max : prev.state.rank
                XCTAssertGreaterThanOrEqual(m.attempts, prev.attempts, "attempts went back for \(m.msgId)", file: file, line: line)
                XCTAssertGreaterThanOrEqual(rank, prevRank, "state went back for \(m.msgId)", file: file, line: line)
                XCTAssertGreaterThanOrEqual(m.updatedAtMs, prev.updatedAtMs, file: file, line: line)
            } else {
                XCTAssertEqual(m.state, .queued, "first update must be the queued record", file: file, line: line)
                XCTAssertEqual(m.attempts, 0, "first update must be attempts 0", file: file, line: line)
            }
            last[m.msgId] = m
        }
    }

    private func gatedHarness(state: PacketSenderState = .unavailable) -> (DeliveryHarness, DeliveryGatedStore) {
        let gate = DeliveryGatedStore()
        return (DeliveryHarness(state: state, store: DeliveryStoreBox(custom: gate)), gate)
    }

    func testSendNeverPublishesQueuedAfterTheFirstAttempt() async throws {
        let (h, gate) = gatedHarness()
        await h.startEngine()
        let collector = await h.collect()
        await gate.close()

        let engine: DeliveryEngine = h.engine
        let sending = Task { try await engine.send(text: "race me") }
        // send() has published and is suspended in its (gated) persist.
        let blocked = await eventually { await gate.waiting == 1 }
        XCTAssertTrue(blocked)

        // The node comes up while that save is stuck: the loop wakes but leaves the
        // unsaved text alone (it would be failed if the save failed).
        await h.sender.setState(.ready(myNodeNum: me))
        let id = DeliveryNonces.msgId(1)
        await h.settle()
        let early = await h.sender.sent.count
        XCTAssertEqual(early, 0)
        let notAttempted = await h.record(id)
        XCTAssertEqual(notAttempted?.attempts, 0)

        await gate.open()
        _ = try await sending.value
        let sent = await h.waitSent(1)
        XCTAssertTrue(sent)
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.outbound.map(\.msgId), [id])

        let done = await eventually { await collector.outboundCount >= 2 }
        XCTAssertTrue(done)
        await h.settle()
        let items = await collector.items
        assertCausal(items)
        let states = await collector.outboundStates
        XCTAssertEqual(states.first, .queued)
        await h.engine.stop()
    }

    func testManyConcurrentSendsWhileGatedStayCausal() async throws {
        let (h, gate) = gatedHarness()
        await h.startEngine()
        let collector = await h.collect()
        await gate.close()
        let engine: DeliveryEngine = h.engine
        let tasks = (0..<20).map { i in Task { try await engine.send(text: "m\(i)") } }
        let blocked = await eventually { await gate.waiting >= 1 }
        XCTAssertTrue(blocked)
        await h.sender.setState(.ready(myNodeNum: me))
        await h.settle()
        let early = await h.sender.sent.count
        XCTAssertEqual(early, 0, "nothing goes out before its first save")
        await gate.open()
        for t in tasks { _ = try await t.value }
        let sent = await h.waitSent(20)
        XCTAssertTrue(sent)
        await h.settle()
        let items = await collector.items
        assertCausal(items)
        let queuedFirst = Set(items.compactMap { u -> UInt64? in
            if case .record(.outbound(let m)) = u, !m.isEvent { return m.msgId } else { return nil }
        })
        XCTAssertEqual(queuedFirst.count, 20)
        await h.engine.stop()
    }

    func testResultsAndReceiptsWhileSavesAreStuckStayCausal() async throws {
        let (h, gate) = gatedHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        let collector = await h.collect()
        let m = try await h.engine.send(text: "track me")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let packetId = await h.sender.ids[0]

        await gate.close()
        await h.sender.emit(.handedToNode, packetId: packetId)
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        // Results are applied one at a time, so the second waits behind the stuck save.
        let handed = await h.waitRecord(m.msgId) { $0.state == .handedToNode }
        XCTAssertTrue(handed)
        let engine: DeliveryEngine = h.engine
        let receipt = try h.receiptsPacket(from: DeliveryHarness.peerB, [Receipt(fromNode: me, msgId: m.msgId)])
        let inbound = Task { await engine.handleInbound(receipt) }
        let delivered = await h.waitRecord(m.msgId) { $0.state == .delivered }
        XCTAssertTrue(delivered)
        await gate.open()
        await inbound.value
        // The queued results land after delivery and must not drag the state back.
        await h.sender.emit(.heardOnMesh, packetId: packetId)
        await h.settle()
        let end = await h.record(m.msgId)
        XCTAssertEqual(end?.state, .delivered)

        let ok = await eventually { await collector.outboundStates.last == .delivered }
        XCTAssertTrue(ok)
        let items = await collector.items
        assertCausal(items)
        await h.engine.stop()
    }

    func testExpiryWhileSavesAreStuckStaysCausal() async throws {
        let (h, gate) = gatedHarness()
        await h.startEngine()
        let collector = await h.collect()
        let m = try await h.engine.send(text: "waiting offline")
        await h.parked()
        await gate.close()
        let engine: DeliveryEngine = h.engine
        // Sent while the expiry's save is stuck: it must publish queued, not something older.
        await h.advance(h.config.maxOutboundAgeMs + 1)
        let expired = await h.waitRecord(m.msgId) { $0.failure == .expired }
        XCTAssertTrue(expired)
        let second = Task { try await engine.send(text: "another") }
        let seen = await eventually { await engine.outbound().count == 2 }
        XCTAssertTrue(seen)
        await gate.open()
        _ = try await second.value
        await h.settle()
        let items = await collector.items
        assertCausal(items)
        await h.engine.stop()
    }
}
