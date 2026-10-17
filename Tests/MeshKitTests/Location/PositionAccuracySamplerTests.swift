import Foundation
import XCTest
@testable import MeshKit

final class PositionAccuracySamplerTests: XCTestCase {
    private let now: Int64 = 1_000_000_000

    private func node(
        lat: Double = 10, lng: Double = 20, fix: Int64? = nil, gps: Int64? = nil, received: Int64 = 0
    ) -> NodePosition {
        NodePosition(nodeNum: 0x51A0_1001, lat: lat, lng: lng, fixTimeMs: fix ?? (now - 5_000), receivedAtMs: received, gpsTimestampMs: gps)
    }

    private func phone(lat: Double = 10, lng: Double = 20, accuracy: Double? = 5, fix: Int64? = nil) -> LocationFix {
        LocationFix(lat: lat, lng: lng, accuracyM: accuracy, fixTimeMs: fix ?? (now - 1_000), source: .phone)
    }

    func testTheDistanceIsHaversineInWholeMetres() {
        var sampler = PositionAccuracySampler()
        // 0.001 degrees of latitude is 111.19 m.
        let kind = sampler.sample(node: node(lat: 10.001), phone: phone(accuracy: 4.6), nowMs: now)
        XCTAssertEqual(kind, .positionAccuracy(node: NodeTag(0x1001), distanceM: 111, phoneAccuracyM: 5, nodeFixAgeSec: 5))
    }

    func testTheSameSpotIsZeroMetres() {
        var sampler = PositionAccuracySampler()
        let kind = sampler.sample(node: node(), phone: phone(), nowMs: now)
        XCTAssertEqual(kind, .positionAccuracy(node: NodeTag(0x1001), distanceM: 0, phoneAccuracyM: 5, nodeFixAgeSec: 5))
    }

    func testAPairAcrossLongitude180IsShortNotAroundTheWorld() {
        var sampler = PositionAccuracySampler()
        // 0.002 degrees of longitude on the equator is 222.4 m.
        let kind = sampler.sample(node: node(lat: 0, lng: 179.999), phone: phone(lat: 0, lng: -179.999), nowMs: now)
        XCTAssertEqual(kind, .positionAccuracy(node: NodeTag(0x1001), distanceM: 222, phoneAccuracyM: 5, nodeFixAgeSec: 5))
    }

    func testALongDistanceUsesTheEarthRadius() {
        var sampler = PositionAccuracySampler()
        // Pole to pole: half the circumference, pi * 6_371_000 m.
        let kind = sampler.sample(node: node(lat: 90, lng: 0), phone: phone(lat: -90, lng: 0), nowMs: now)
        guard case .positionAccuracy(_, let distance, _, _)? = kind else { return XCTFail("no sample") }
        XCTAssertEqual(Double(distance), Double.pi * 6_371_000, accuracy: 1)
    }

    func testTheNodeFixAgeLimitIs60SecondsInclusive() {
        var sampler = PositionAccuracySampler()
        XCTAssertNotNil(sampler.sample(node: node(fix: now - 60_000), phone: phone(), nowMs: now))
        var later = PositionAccuracySampler()
        XCTAssertNil(later.sample(node: node(fix: now - 60_001), phone: phone(), nowMs: now))
    }

    func testANodeFixMoreThan60SecondsInTheFutureGivesNothing() {
        var ahead = PositionAccuracySampler()
        let kind = ahead.sample(node: node(fix: now + 59_000), phone: phone(), nowMs: now)
        guard case .positionAccuracy(_, _, _, let age)? = kind else { return XCTFail("no sample") }
        XCTAssertEqual(age, 0)
        var tooFar = PositionAccuracySampler()
        XCTAssertNil(tooFar.sample(node: node(fix: now + 61_000), phone: phone(), nowMs: now))
    }

    func testThePhoneFixAgeLimitIs10SecondsInclusive() {
        var sampler = PositionAccuracySampler()
        XCTAssertNotNil(sampler.sample(node: node(), phone: phone(fix: now - 10_000), nowMs: now))
        var later = PositionAccuracySampler()
        XCTAssertNil(later.sample(node: node(), phone: phone(fix: now - 10_001), nowMs: now))
        var unknown = PositionAccuracySampler()
        XCTAssertNil(unknown.sample(node: node(), phone: phone(fix: 0), nowMs: now))
    }

    func testTheNodeFixTimeIsTheGpsTimestampThenTheFixTimeThenTheReceiveTime() {
        // The GPS timestamp wins over a fresh send time.
        var gps = PositionAccuracySampler()
        XCTAssertNil(gps.sample(node: node(fix: now - 1_000, gps: now - 90_000), phone: phone(), nowMs: now))
        var gpsFresh = PositionAccuracySampler()
        let kind = gpsFresh.sample(node: node(fix: now - 90_000, gps: now - 7_000), phone: phone(), nowMs: now)
        guard case .positionAccuracy(_, _, _, let age)? = kind else { return XCTFail("no sample") }
        XCTAssertEqual(age, 7)
        // No fix time at all: the receive time.
        var received = PositionAccuracySampler()
        XCTAssertNotNil(received.sample(node: node(fix: 0, received: now - 59_000), phone: phone(), nowMs: now))
        var none = PositionAccuracySampler()
        XCTAssertNil(none.sample(node: node(fix: 0, received: 0), phone: phone(), nowMs: now))
        var staleReceived = PositionAccuracySampler()
        XCTAssertNil(staleReceived.sample(node: node(fix: 0, received: now - 61_000), phone: phone(), nowMs: now))
    }

    func testANodeDBPositionWithoutANodeTimeIsSkipped() {
        // Its receive time is when the dump arrived, not when the fix was taken (R3).
        for origin in [PositionOrigin.nodeInfo, .replayed] {
            var position = node(fix: 0, received: now - 1_000)
            position.origin = origin
            var sampler = PositionAccuracySampler()
            XCTAssertNil(sampler.sample(node: position, phone: phone(), nowMs: now), "\(origin)")
            position.gpsTimestampMs = now - 2_000
            let kind = sampler.sample(node: position, phone: phone(), nowMs: now)
            guard case .positionAccuracy(_, _, _, let age)? = kind else { return XCTFail("no sample for \(origin)") }
            XCTAssertEqual(age, 2)
        }
    }

    func testAMissingOrZeroPhoneAccuracyGivesNothing() {
        var sampler = PositionAccuracySampler()
        XCTAssertNil(sampler.sample(node: node(), phone: phone(accuracy: nil), nowMs: now))
        XCTAssertNil(sampler.sample(node: node(), phone: phone(accuracy: 0), nowMs: now))
        XCTAssertNil(sampler.sample(node: node(), phone: phone(accuracy: -1), nowMs: now))
        XCTAssertNil(sampler.sample(node: nil, phone: phone(), nowMs: now))
        XCTAssertNil(sampler.sample(node: node(), phone: nil, nowMs: now))
        // None of those used up the spacing.
        XCTAssertNotNil(sampler.sample(node: node(), phone: phone(), nowMs: now))
    }

    func testSamplesAreAtLeast10SecondsApart() {
        var sampler = PositionAccuracySampler()
        XCTAssertNotNil(sampler.sample(node: node(), phone: phone(), nowMs: now))
        XCTAssertNil(sampler.sample(node: node(fix: now + 9_999 - 5_000), phone: phone(fix: now + 9_999 - 1_000), nowMs: now + 9_999))
        XCTAssertNotNil(sampler.sample(node: node(fix: now + 10_000 - 5_000), phone: phone(fix: now + 10_000 - 1_000), nowMs: now + 10_000))
        // The spacing counts from the last sample returned, not from a refused attempt.
        XCTAssertNil(sampler.sample(node: node(), phone: phone(), nowMs: now + 19_999))
    }

    func testACoordinateOutsideTheGlobeGivesNothing() {
        var sampler = PositionAccuracySampler()
        XCTAssertNil(sampler.sample(node: node(lat: 91), phone: phone(), nowMs: now))
        XCTAssertNil(sampler.sample(node: node(), phone: phone(lng: .nan), nowMs: now))
    }

    func testAHugeAccuracyDoesNotTrap() {
        var sampler = PositionAccuracySampler()
        let kind = sampler.sample(node: node(), phone: phone(accuracy: 1e300), nowMs: now)
        guard case .positionAccuracy(_, _, let accuracy, _)? = kind else { return XCTFail("no sample") }
        XCTAssertEqual(accuracy, 1_000_000_000)
    }
}
