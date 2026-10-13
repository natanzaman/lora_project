import XCTest
@testable import MeshKit

/// N47: `receiptsSent` / `receiptsReceived` put the receipts envelope in the log, in counts only.
final class DeliveryReceiptEventsTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB

    private func readyHarness() async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        return h
    }

    private func id(_ n: Int) -> UInt64 { 0x2200_0000_0000_0000 + UInt64(n) }

    private func sentEvents(_ c: DeliveryCollector) async -> [DeliveryUpdate] {
        await c.items.filter { if case .receiptsSent = $0 { return true } else { return false } }
    }

    private func receivedEvents(_ c: DeliveryCollector) async -> [DeliveryUpdate] {
        await c.items.filter { if case .receiptsReceived = $0 { return true } else { return false } }
    }

    func testAReceiptsOnlyEnvelopeEmitsOneSentEventWithItsCounts() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "hi", id: id(1)))
        await h.parked()
        await h.advance(3_000)
        let sent = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(sent)
        await h.settle()
        let events = await sentEvents(collector)
        XCTAssertEqual(events, [.receiptsSent(fromNode: DeliveryHarness.me, receipts: 1, reads: 0)])
        await collector.stop()
        await h.engine.stop()
    }

    func testAMixedEnvelopeCountsReceiptsAndReadsSeparately() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "one", id: id(1)))
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "two", id: id(2)))
        // Text 1 is read at once: its entry carries both a receipt and a read.
        let now = h.clock.nowMs()
        _ = await h.engine.markRead(fromNode: peerB, msgId: id(1), receivedAtMs: now, now: now)
        await h.parked()
        await h.advance(3_000)
        let sent = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(sent)
        await h.settle()
        let batch = await h.sentReceipts()[0].batch
        let events = await sentEvents(collector)
        XCTAssertEqual(events, [.receiptsSent(
            fromNode: DeliveryHarness.me, receipts: batch.receipts.count, reads: batch.reads.count)])
        XCTAssertEqual(batch.receipts.count, 2)
        XCTAssertEqual(batch.reads.count, 1)
        await collector.stop()
        await h.engine.stop()
    }

    func testNoSentEventWhenTheSendThrowsOrTheEnvelopeIsTooLarge() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        await h.sender.setFailure(.transportFailed("gatt"))
        await h.engine.handleInbound(try h.textPacket(from: peerB, text: "a", id: id(1)))
        await h.parked()
        await h.advance(3_000)
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        await h.sender.setFailure(.payloadTooLarge)
        await h.advance(h.config.sendErrorRetryDelayMs)
        let large = await eventually { await h.sender.failedSends >= 2 }
        XCTAssertTrue(large)
        await h.settle()
        let events = await sentEvents(collector)
        XCTAssertEqual(events, [])
        await collector.stop()
        await h.engine.stop()
    }

    func testOneReceivedEventForAnAuthenticBatchCountingEveryEntry() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        // Entries naming nobody of ours still count: the whole batch.
        let packet = try h.receiptsPacket(
            from: peerB, [Receipt(fromNode: 0x99, msgId: 1), Receipt(fromNode: 0x98, msgId: 2)],
            reads: [Receipt(fromNode: 0x99, msgId: 1)])
        await h.engine.handleInbound(packet)
        let got = await eventually { await self.receivedEvents(collector).count == 1 }
        XCTAssertTrue(got)
        let events = await receivedEvents(collector)
        XCTAssertEqual(events, [.receiptsReceived(fromNode: peerB, receipts: 2, reads: 1)])
        await collector.stop()
        await h.engine.stop()
    }

    func testNoReceivedEventForADuplicateOrADroppedEnvelope() async throws {
        let h = await readyHarness()
        let collector = await h.collect()
        let packet = try h.receiptsPacket(from: peerB, [Receipt(fromNode: 0x99, msgId: 1)])
        await h.engine.handleInbound(packet)
        await h.engine.handleInbound(packet)  // a replay of the same envelope
        await h.engine.handleInbound(ReceivedPacket(from: peerB, payload: Data([1, 2, 3])))
        let dropped = await eventually { await collector.dropReasons.count >= 1 }
        XCTAssertTrue(dropped)
        await h.settle()
        let events = await receivedEvents(collector)
        XCTAssertEqual(events.count, 1, "only the first, authentic copy")
        await collector.stop()
        await h.engine.stop()
    }
}
