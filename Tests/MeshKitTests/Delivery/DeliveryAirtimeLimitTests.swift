import XCTest
@testable import MeshKit

/// `DeliveryEngine.setRetryLimits`: the app's airtime limits change only the next scheduling decision.
final class DeliveryAirtimeLimitTests: XCTestCase {
    private let id1 = DeliveryNonces.msgId(1)

    private func readyHarness() async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        h.random.value = 0.5
        await h.startEngine()
        return h
    }

    func testDefaultsChangeNothing() {
        XCTAssertEqual(DeliveryRetryLimits(), DeliveryRetryLimits(retryDelayFactor: 1, maxAttempts: nil))
    }

    func testFactorStretchesTheNextRetry() async throws {
        let h = await readyHarness()
        await h.engine.setRetryLimits(DeliveryRetryLimits(retryDelayFactor: 3))
        let m = try await h.engine.send(text: "slow down")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        let t = h.clock.nowMs()
        var rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.nextAttemptAtMs, t + 60_000)
        await h.parked()
        await h.advance(59_999)
        await h.settle()
        let early = await h.sender.sent.count
        XCTAssertEqual(early, 1)
        await h.advance(1)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        // The delay after attempt 2 is 40 s times 3.
        rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.nextAttemptAtMs, h.clock.nowMs() + 120_000)
        await h.engine.stop()
    }

    func testFactorScalesTheCapToo() async throws {
        let h = await readyHarness()
        await h.engine.setRetryLimits(DeliveryRetryLimits(retryDelayFactor: 3))
        let m = try await h.engine.send(text: "cap")
        for attempt in 1...5 {
            let ok = await h.waitSent(attempt)
            XCTAssertTrue(ok)
            if attempt < 5 {
                await h.parked()
                let rec = await h.record(m.msgId)
                await h.advance((rec?.nextAttemptAtMs ?? 0) - h.clock.nowMs())
            }
        }
        // After attempt 5 the 300 s cap becomes 900 s.
        let rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.nextAttemptAtMs, h.clock.nowMs() + 900_000)
        await h.engine.stop()
    }

    func testCapEndsATextAfterThatManyAttempts() async throws {
        let h = await readyHarness()
        await h.engine.setRetryLimits(DeliveryRetryLimits(maxAttempts: 2))
        let m = try await h.engine.send(text: "two only")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        await h.parked()
        await h.advance(20_000)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        await h.parked()
        // Still waiting for a receipt until the delay after attempt 2 has passed.
        await h.advance(39_999)
        await h.settle()
        var rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .queued)
        await h.advance(1)
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed && $0.failure == .noReceipt }
        XCTAssertTrue(failed)
        await h.advance(3_600_000)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 2)
        rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.attempts, 2)
        await h.engine.stop()
    }

    func testLoweringTheCapNeverFailsATextEarly() async throws {
        let h = await readyHarness()
        _ = try await h.engine.send(text: "three made")
        var delays: [Int64] = [20_000, 40_000]
        for attempt in 1...3 {
            let ok = await h.waitSent(attempt)
            XCTAssertTrue(ok)
            await h.parked()
            if attempt < 3 { await h.advance(delays.removeFirst()) }
        }
        // Three attempts made, the third's 80 s wait runs. A cap of 2 is below that.
        await h.engine.setRetryLimits(DeliveryRetryLimits(maxAttempts: 2))
        await h.settle()
        await h.parked()  // the loop re-parks on the verdict's deadline after the new limit woke it
        await h.advance(79_999)
        await h.settle()
        var rec = await h.record(DeliveryNonces.msgId(1))
        XCTAssertEqual(rec?.state, .queued, "the verdict waits for its due time")
        await h.advance(1)
        let failed = await h.waitRecord(DeliveryNonces.msgId(1)) { $0.failure == .noReceipt }
        XCTAssertTrue(failed)
        await h.advance(3_600_000)
        await h.settle()
        let total = await h.sender.sent.count
        XCTAssertEqual(total, 3)
        rec = await h.record(DeliveryNonces.msgId(1))
        XCTAssertEqual(rec?.attempts, 3)
        await h.engine.stop()
    }

    func testResettingRestoresTheDefaults() async throws {
        let h = await readyHarness()
        await h.engine.setRetryLimits(DeliveryRetryLimits(retryDelayFactor: 3, maxAttempts: 1))
        let m = try await h.engine.send(text: "reset")
        let first = await h.waitSent(1)
        XCTAssertTrue(first)
        // The 60 s already scheduled stands; the cap of 1 would have ended the text there.
        await h.engine.setRetryLimits(DeliveryRetryLimits())
        await h.parked()
        await h.advance(59_999)
        await h.settle()
        var rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.state, .queued)
        await h.advance(1)
        let second = await h.waitSent(2)
        XCTAssertTrue(second)
        // Back to the plain 40 s after attempt 2, and attempts beyond 1 are allowed.
        rec = await h.record(m.msgId)
        XCTAssertEqual(rec?.nextAttemptAtMs, h.clock.nowMs() + 40_000)
        await h.engine.stop()
    }

    func testReceiptsPathIsUntouched() async throws {
        let h = await readyHarness()
        await h.engine.setRetryLimits(DeliveryRetryLimits(retryDelayFactor: 3, maxAttempts: 1))
        await h.engine.handleInbound(try h.textPacket(from: h.peerB, text: "hello", id: 0x2200_0000_0000_0001))
        await h.parked()
        await h.advance(3_000)
        let flushed = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(flushed)
        // And an incoming receipt still delivers an outbound text.
        let m = try await h.engine.send(text: "mine")
        let sent = await h.waitSent(2)
        XCTAssertTrue(sent)
        await h.engine.handleInbound(try h.receiptsPacket(
            from: h.peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        let delivered = await h.waitRecord(m.msgId) { $0.state == .delivered && $0.deliveredTo == [h.peerB] }
        XCTAssertTrue(delivered)
        await h.engine.stop()
    }
}

private extension DeliveryHarness {
    var peerB: UInt32 { Self.peerB }
}
