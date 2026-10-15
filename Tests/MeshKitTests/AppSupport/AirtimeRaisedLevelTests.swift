import XCTest
@testable import MeshKit

/// B13 (bench 2026-10-14): raising the airtime level must not fail a text that arrived while its
/// receipt can still be repaired, so the raised limits allow 4 attempts at twice the delay.
final class AirtimeRaisedLevelTests: XCTestCase {
    private func raisedLimits() -> DeliveryRetryLimits {
        var governor = AirtimeGovernor()
        for i in 0..<3 { _ = governor.update(channelUtilizationPercent: 60, nowMs: Int64(i)) }
        XCTAssertEqual(governor.level, .raised)
        return governor.decision.retryLimits
    }

    func testTheRaisedDecisionCarriesFourAttemptsAndDelayFactorTwo() {
        XCTAssertEqual(raisedLimits(), DeliveryRetryLimits(retryDelayFactor: 2, maxAttempts: 4))
    }

    func testATextWithThreeAttemptsIsRetriedNotFailedWhenTheLevelRises() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        h.random.value = 0.5
        await h.startEngine()
        let m = try await h.engine.send(text: "three made")
        var delays: [Int64] = [20_000, 40_000]
        for attempt in 1...3 {
            let ok = await h.waitSent(attempt)
            XCTAssertTrue(ok)
            await h.parked()
            if attempt < 3 { await h.advance(delays.removeFirst()) }
        }
        await h.engine.setRetryLimits(raisedLimits())
        await h.settle()
        // The 80 s already scheduled after attempt 3 stands; the old cap of 2 would fail it there.
        await h.advance(80_000)
        let fourth = await h.waitSent(4)
        XCTAssertTrue(fourth)
        let rec = await h.record(m.msgId)
        XCTAssertNotEqual(rec?.state, .failed)
        XCTAssertNil(rec?.failure)
        await h.engine.stop()
    }

    func testAttemptXOfYFollowsTheRaisedMax() {
        let message = OutboundMessage(
            msgId: 1, text: "m", sentAtMs: 1_000_000, state: .heardOnMesh, attempts: 3, nextAttemptAtMs: 10_040_000)
        let p = DeliveryPresentation(message, nowMs: 10_000_000, retryLimits: raisedLimits())
        XCTAssertEqual(p.retry, "attempt 3 of 4, next in 40 s")
        let last = OutboundMessage(
            msgId: 1, text: "m", sentAtMs: 1_000_000, state: .heardOnMesh, attempts: 4, nextAttemptAtMs: 10_040_000)
        XCTAssertEqual(
            DeliveryPresentation(last, nowMs: 10_000_000, retryLimits: raisedLimits()).retry,
            "attempt 4 of 4, waiting for a receipt, verdict in 40 s")
    }
}
