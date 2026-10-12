import XCTest
@testable import MeshKit

/// `DeliveryUpdate.memberHeard`: the proof that a node is a crew member who can respond now (P3-17
/// follow-up). Only an authentic, new crew envelope from another node counts.
final class DeliveryMemberHeardTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB
    private let peerC = DeliveryHarness.peerC

    private func readyHarness() async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        return h
    }

    private func heard(_ collector: DeliveryCollector, count: Int) async -> Bool {
        await eventually { await collector.memberHeard.count >= count }
    }

    func testATextAReceiptsEnvelopeAndARosterAnnounceEachEmitTheSendersNode() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let t0 = h.clock.nowMs()
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: 0x31))
        await h.advance(1_000)
        // Receipts naming nobody of ours still prove the sender is in the crew.
        await h.engine.handleInbound(try h.receiptsPacket(from: peerC, [Receipt(fromNode: 0x99, msgId: 1)]))
        await h.advance(1_000)
        await h.engine.handleInbound(try h.rosterPacket(from: peerB))
        let ok = await heard(collector, count: 3)
        XCTAssertTrue(ok)
        let events = await collector.memberHeard
        XCTAssertEqual(events, [
            .memberHeard(node: peerB, atMs: t0), .memberHeard(node: peerC, atMs: t0 + 1_000),
            .memberHeard(node: peerB, atMs: t0 + 2_000),
        ])
        // The text still surfaces as before.
        let texts = await collector.texts
        XCTAssertEqual(texts.map(\.fromNode), [peerB])
        await collector.stop()
        await h.engine.stop()
    }

    func testOurOwnNodesEchoNeverCounts() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.textPacket(from: h.me, text: "echo", id: 0x32))
        await h.engine.handleInbound(try h.receiptsPacket(from: h.me, [Receipt(fromNode: peerB, msgId: 1)]))
        await h.engine.handleInbound(try h.rosterPacket(from: h.me))
        // A marker that did count, so the absence above is not just a slow collector.
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "real", id: 0x33))
        let ok = await heard(collector, count: 1)
        XCTAssertTrue(ok)
        await h.settle()
        let events = await collector.memberHeard
        XCTAssertEqual(events.count, 1)
        guard case .memberHeard(let node, _)? = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(node, peerB)
        await collector.stop()
        await h.engine.stop()
    }

    func testADuplicateAStaleEnvelopeAndAnEnvelopeOfAnotherCrewDoNotCount() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let packet = try h.textPacket(from: peerB, text: "once", id: 0x34)
        await h.engine.handleInbound(packet)
        let first = await heard(collector, count: 1)
        XCTAssertTrue(first)
        // A relayed or replayed copy proves nothing new (an attacker could replay it for ever).
        await h.engine.handleInbound(packet)
        // Older than the 24 h replay window: dropped as stale.
        await h.engine.handleInbound(try h.textPacket(
            from: peerC, text: "old", id: 0x35, sentAtMs: h.clock.nowMs() - 25 * 3_600_000))
        // Sealed under another crew's key: it does not open.
        let other = CrewCipher(crewKey: try CrewKey(bytes: Data(repeating: 0x43, count: 32)))
        let foreign = try other.seal(.text(TextMessage(sentAtMs: h.clock.nowMs(), text: "x")), fromNode: peerC)
        await h.engine.handleInbound(ReceivedPacket(from: peerC, payload: foreign))
        await h.settle()
        let events = await collector.memberHeard
        XCTAssertEqual(events.count, 1)
        let dropped = await collector.dropReasons
        XCTAssertEqual(dropped.count, 2, "the stale and the foreign envelope were dropped")
        await collector.stop()
        await h.engine.stop()
    }
}
