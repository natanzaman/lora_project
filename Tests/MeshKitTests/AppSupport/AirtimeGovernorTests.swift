import XCTest
@testable import MeshKit

final class AirtimeGovernorTests: XCTestCase {
    private func governor() -> AirtimeGovernor { AirtimeGovernor() }

    func testDefaults() {
        let p = AirtimePolicy()
        XCTAssertEqual(p.raiseAbovePercent, 25)
        XCTAssertEqual(p.relaxAtOrBelowPercent, 20)
        XCTAssertEqual(p.minDwellMs, 120_000)
        XCTAssertEqual(p.normalPositionBroadcastSecs, 120)
        XCTAssertEqual(p.raisedPositionBroadcastSecs, 1_800)
        XCTAssertEqual(p.normalPingMinIntervalMs, 30_000)
        XCTAssertEqual(p.raisedPingMinIntervalMs, 180_000)
        XCTAssertEqual(p.raisedRetryDelayFactor, 3)
        XCTAssertEqual(p.raisedMaxAttempts, 2)
    }

    func testNormalDecisionChangesNothing() {
        var g = governor()
        let d = g.update(channelUtilizationPercent: 5, nowMs: 0)
        XCTAssertEqual(d.level, .normal)
        XCTAssertEqual(d.positionBroadcastSecs, 120)
        XCTAssertEqual(d.pingMinIntervalMs, 30_000)
        XCTAssertEqual(d.retryLimits, DeliveryRetryLimits())
    }

    func testRaisesStrictlyAboveTheThreshold() {
        var g = governor()
        for t in 0..<5 { XCTAssertEqual(g.update(channelUtilizationPercent: 25, nowMs: Int64(t)).level, .normal) }
        var h = governor()
        let d = h.update(channelUtilizationPercent: 25.5, nowMs: 0)
        XCTAssertEqual(d.level, .raised)
        XCTAssertEqual(d.positionBroadcastSecs, 1_800)
        XCTAssertEqual(d.pingMinIntervalMs, 180_000)
        XCTAssertEqual(d.retryLimits, DeliveryRetryLimits(retryDelayFactor: 3, maxAttempts: 2))
    }

    func testSmoothsOverTheLastThreeSamples() {
        var g = governor()
        _ = g.update(channelUtilizationPercent: 10, nowMs: 0)
        _ = g.update(channelUtilizationPercent: 10, nowMs: 1)
        // One spike: the mean of 10, 10, 60 is 26.7, above 25.
        XCTAssertEqual(g.update(channelUtilizationPercent: 60, nowMs: 2).level, .raised)
        var h = governor()
        _ = h.update(channelUtilizationPercent: 10, nowMs: 0)
        _ = h.update(channelUtilizationPercent: 10, nowMs: 1)
        _ = h.update(channelUtilizationPercent: 10, nowMs: 2)
        // The mean of 10, 10, 50 is 23.3: the spike alone does not raise it.
        XCTAssertEqual(h.update(channelUtilizationPercent: 50, nowMs: 3).level, .normal)
        // Only three samples count: 10, 50, 50 is 36.7.
        XCTAssertEqual(h.update(channelUtilizationPercent: 50, nowMs: 4).level, .raised)
    }

    func testHysteresisAndDwell() {
        var g = governor()
        XCTAssertEqual(g.update(channelUtilizationPercent: 40, nowMs: 1_000).level, .raised)
        // Low readings inside the dwell time change nothing.
        for i in 0..<3 { XCTAssertEqual(g.update(channelUtilizationPercent: 5, nowMs: 2_000 + Int64(i)).level, .raised) }
        XCTAssertEqual(g.update(channelUtilizationPercent: 5, nowMs: 1_000 + 119_999).level, .raised)
        // After the dwell time the mean (5) relaxes it.
        XCTAssertEqual(g.update(channelUtilizationPercent: 5, nowMs: 1_000 + 120_000).level, .normal)
        // And now the dwell holds it normal even for a high mean.
        for i in 0..<3 { _ = g.update(channelUtilizationPercent: 90, nowMs: 1_000 + 120_001 + Int64(i)) }
        XCTAssertEqual(g.level, .normal)
        XCTAssertEqual(g.update(channelUtilizationPercent: 90, nowMs: 1_000 + 240_000).level, .raised)
    }

    func testBetweenTheThresholdsKeepsTheLevel() {
        var g = governor()
        _ = g.update(channelUtilizationPercent: 30, nowMs: 0)
        XCTAssertEqual(g.level, .raised)
        for i in 1...3 { XCTAssertEqual(g.update(channelUtilizationPercent: 22, nowMs: 500_000 + Int64(i)).level, .raised) }
        // 20 exactly relaxes (at or below).
        for i in 4...6 { _ = g.update(channelUtilizationPercent: 20, nowMs: 500_000 + Int64(i)) }
        XCTAssertEqual(g.level, .normal)
    }

    func testMissingAndInvalidSamplesAreIgnored() {
        var g = governor()
        _ = g.update(channelUtilizationPercent: 30, nowMs: 0)
        XCTAssertEqual(g.level, .raised)
        for bad: Float? in [nil, .nan, -1, 100.5, .infinity, -.infinity] {
            XCTAssertEqual(g.update(channelUtilizationPercent: bad, nowMs: 1_000_000).level, .raised, "\(String(describing: bad))")
        }
        // Invalid samples did not enter the average: two 5 s give mean 17.5 after the 30 (3 samples: 30, 5, 5 is 13.3).
        _ = g.update(channelUtilizationPercent: 5, nowMs: 1_000_001)
        XCTAssertEqual(g.update(channelUtilizationPercent: 5, nowMs: 1_000_002).level, .normal)
        var h = governor()
        XCTAssertEqual(h.update(channelUtilizationPercent: nil, nowMs: 0).level, .normal)
        XCTAssertEqual(h.update(channelUtilizationPercent: 100, nowMs: 1).level, .raised)
    }

    // MARK: PingGate

    func testPingGateAllowsOnceThenWaits() {
        var gate = PingGate()
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 1_000, minIntervalMs: 30_000), .allowed)
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 5_000, minIntervalMs: 30_000), .wait(untilMs: 31_000))
        // A refused ping does not restart the interval.
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 30_999, minIntervalMs: 30_000), .wait(untilMs: 31_000))
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 31_000, minIntervalMs: 30_000), .allowed)
        // The interval is per node.
        XCTAssertEqual(gate.allow(nodeNum: 2, nowMs: 31_001, minIntervalMs: 30_000), .allowed)
    }

    func testPingGateUsesTheIntervalOfTheCallAndSurvivesABackwardsClock() {
        var gate = PingGate()
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 0, minIntervalMs: 30_000), .allowed)
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 60_000, minIntervalMs: 180_000), .wait(untilMs: 180_000))
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 60_000, minIntervalMs: 30_000), .allowed)
        XCTAssertEqual(gate.allow(nodeNum: 1, nowMs: 10, minIntervalMs: 30_000), .allowed)
    }
}
