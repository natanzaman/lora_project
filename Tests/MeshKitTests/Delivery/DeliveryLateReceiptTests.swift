import XCTest
@testable import MeshKit

/// Brief 4c-C, B6 (N61): a receipt that comes after the `noReceipt` verdict still delivers the
/// text or event and clears its failure (spec 11), also after a relaunch from the store.
final class DeliveryLateReceiptTests: XCTestCase {
    private let peerB = DeliveryHarness.peerB

    private func oneAttemptConfig() -> DeliveryConfig {
        var config = DeliveryHarness.quietConfig
        config.maxAttempts = 1
        config.eventMaxAttempts = 1
        return config
    }

    /// Sends one record (text or event) and lets its only attempt run out to `failed(noReceipt)`.
    private func failedRecord(
        _ h: DeliveryHarness, send: (DeliveryEngine) async throws -> OutboundMessage
    ) async throws -> UInt64 {
        let message = try await send(h.engine)
        let sent = await h.waitSent(1)
        XCTAssertTrue(sent)
        await h.parked()
        await h.advance(h.config.baseRetryDelayMs)  // the final wait at random 0.5
        let failed = await h.waitRecord(message.msgId) { $0.state == .failed && $0.failure == .noReceipt }
        XCTAssertTrue(failed)
        return message.msgId
    }

    private func deliverLate(_ h: DeliveryHarness, _ msgId: UInt64) async throws {
        await h.engine.handleInbound(try h.receiptsPacket(from: peerB, [Receipt(fromNode: h.me, msgId: msgId)]))
        let delivered = await h.waitRecord(msgId) { $0.state == .delivered }
        XCTAssertTrue(delivered)
        let record = await h.record(msgId)
        XCTAssertNil(record?.failure)
        XCTAssertEqual(record?.deliveredTo, [peerB])
        XCTAssertNil(record?.nextAttemptAtMs)
    }

    func testALateReceiptDeliversATextThatFailedWithNoReceipt() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: oneAttemptConfig())
        await h.startEngine()
        let msgId = try await failedRecord(h) { try await $0.send(text: "late") }
        try await deliverLate(h, msgId)
        let stored = await h.store.snapshot()?.outbound.first { $0.msgId == msgId }
        XCTAssertEqual(stored?.state, .delivered)
        await h.engine.stop()
    }

    func testALateReceiptDeliversAFailedTextAfterARelaunch() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: oneAttemptConfig())
        await h.startEngine()
        let msgId = try await failedRecord(h) { try await $0.send(text: "late") }
        _ = await h.restart(sender: DeliveryFakeSender(state: .ready(myNodeNum: h.me)))
        await h.startEngine()
        let reloaded = await h.record(msgId)
        XCTAssertEqual(reloaded?.failure, .noReceipt)
        try await deliverLate(h, msgId)
        await h.engine.stop()
    }

    func testALateReceiptDeliversAnEventThatFailedWithNoReceipt() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me), config: oneAttemptConfig())
        await h.startEngine()
        let msgId = try await failedRecord(h) { try await $0.send(event: .here, ref: "poi:stage") }
        try await deliverLate(h, msgId)
        let event = await h.engine.outboundEvents().first { $0.msgId == msgId }
        XCTAssertEqual(event?.state, .delivered)
        await h.engine.stop()
    }
}
