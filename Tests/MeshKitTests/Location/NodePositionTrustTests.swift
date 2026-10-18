import XCTest
@testable import MeshKit

/// Rule 10 of the location policy: `NodePosition.checkedFixTimeMs(nowMs:)` (any node) and `myFixTimeMs(nowMs:)` (my own).
final class NodePositionTrustTests: XCTestCase {
    private let now: Int64 = 1_700_000_000_000
    private let past = NodePosition.stampPastToleranceMs
    private let future = NodePosition.stampFutureToleranceMs
    private let stored = NodePosition.storedFixMaxAgeMs
    /// 2023-01-01T00:00:00Z, `NodePosition.stampSanityEpochMs`.
    private let epoch: Int64 = 1_672_531_200_000
    /// 2000-01-01T00:00:00Z: a radio clock that was never set.
    private let y2000: Int64 = 946_684_800_000
    private let twoHours: Int64 = 2 * 3_600_000

    private func position(
        fix: Int64 = 0, gps: Int64? = nil, arrival: Int64? = nil, origin: PositionOrigin = .packet
    ) -> NodePosition {
        locationPosition(1, fixTimeMs: fix, receivedAtMs: arrival ?? now, gpsTimestampMs: gps, origin: origin)
    }

    func testRule10Tolerances() {
        XCTAssertEqual(past, 15 * 60_000)
        XCTAssertEqual(future, 60_000)
        XCTAssertEqual(stored, 10 * 60_000)
        XCTAssertEqual(NodePosition.stampSanityEpochMs, epoch)
    }

    func testRule10PacketTakesTheGpsStampFirst() {
        let p = position(fix: now - 1_000, gps: now - 2_000)
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - 2_000)
        XCTAssertEqual(p.trustedFixTimeMs, now - 1_000, "trustedFixTimeMs keeps its 0.4.0 meaning")
    }

    func testRule10PacketFallsBackToTheNodeTimeThenTheArrival() {
        let badGps = position(fix: now - 1_000, gps: now + future + 1)
        XCTAssertEqual(badGps.checkedFixTimeMs(nowMs: now), now - 1_000)
        let bothBad = position(fix: now + future + 1, gps: y2000)
        XCTAssertEqual(bothBad.checkedFixTimeMs(nowMs: now), now, "the arrival of a live packet is now")
        let none = position(fix: 0, gps: nil, arrival: now - 5)
        XCTAssertEqual(none.checkedFixTimeMs(nowMs: now), now - 5)
    }

    func testRule10AStampAheadOfTheArrivalByMoreThanAMinuteIsNotTrusted() {
        // A node clock running ahead must not make an old fix look fresh.
        XCTAssertEqual(position(fix: now + future).checkedFixTimeMs(nowMs: now), now + future)
        XCTAssertEqual(position(fix: now + future + 1).checkedFixTimeMs(nowMs: now), now)
    }

    func testRule10ASendTimeMoreThanFifteenMinutesBeforeTheArrivalIsNotTrusted() {
        // The send time can be a slow node clock: without a usable GPS stamp it keeps the 15 min bound.
        XCTAssertEqual(position(fix: now - past).checkedFixTimeMs(nowMs: now), now - past)
        XCTAssertEqual(position(fix: now - past - 1).checkedFixTimeMs(nowMs: now), now)
        XCTAssertEqual(position(fix: now - past - 1, gps: y2000).checkedFixTimeMs(nowMs: now), now)
    }

    // RV-3: a crew radio that lost lock two hours ago keeps sending that fix with a fresh send time.
    func testRule10CrewPacketTrustsAnOldGpsStampHoweverOld() {
        let p = position(fix: now - 1_000, gps: now - twoHours)
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - twoHours, "the marker shows its real age")
        XCTAssertEqual(position(fix: 0, gps: now - twoHours).checkedFixTimeMs(nowMs: now), now - twoHours)
    }

    func testRule10CrewPacketSkipsAGpsStampBeforeTheSanityEpoch() {
        // An earlier stamp is an unset clock: the send time, then the arrival, stand in as before.
        XCTAssertEqual(position(fix: now - 1_000, gps: y2000).checkedFixTimeMs(nowMs: now), now - 1_000)
        XCTAssertEqual(position(fix: 0, gps: y2000, arrival: now - 5).checkedFixTimeMs(nowMs: now), now - 5)
        XCTAssertEqual(position(fix: now - 1_000, gps: epoch - 1).checkedFixTimeMs(nowMs: now), now - 1_000)
        XCTAssertEqual(position(fix: now - 1_000, gps: epoch).checkedFixTimeMs(nowMs: now), epoch)
    }

    func testRule10CrewPacketAndItsReplayAgreeOnAnOldGpsStamp() {
        let live = position(fix: now - 1_000, gps: now - twoHours, arrival: now - 1_000)
        // The `.replayed` copy as `Session.positions(replayCurrent:)` builds it (F40-FR-7).
        var replayed = live
        if let checked = live.checkedFixTimeMs(nowMs: live.receivedAtMs), checked > 0 { replayed.fixTimeMs = checked }
        replayed.origin = .replayed
        let later = now + 30 * 60_000
        XCTAssertEqual(live.checkedFixTimeMs(nowMs: later), now - twoHours)
        XCTAssertEqual(replayed.checkedFixTimeMs(nowMs: later), live.checkedFixTimeMs(nowMs: later))
    }

    func testRule10UpperBoundUsesTheEarlierOfArrivalAndNow() {
        // Arrival stamped later than the phone's clock reads now (a clock step): now bounds it.
        let p = position(fix: now + future + 500, arrival: now + 10 * future)
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now + 10 * future)
        // Arrival earlier than now: the arrival bounds it.
        let q = position(fix: now - 10_000 + future + 1, arrival: now - 10_000)
        XCTAssertEqual(q.checkedFixTimeMs(nowMs: now), now - 10_000)
    }

    func testRule10And15ACrewNodeDBCopyTwoHoursOldKeepsATrustedTime() {
        // A crew member's stored position stays on the map with its real time and reads "last seen".
        for origin in [PositionOrigin.nodeInfo, .replayed] {
            let p = position(fix: now - 2 * 3_600_000, origin: origin)
            XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - 2 * 3_600_000, "\(origin)")
            let gps = position(gps: now - 2 * 3_600_000, origin: origin)
            XCTAssertEqual(gps.checkedFixTimeMs(nowMs: now), now - 2 * 3_600_000, "\(origin)")
        }
    }

    func testRule10StoredPositionNeverFallsBackToTheArrival() {
        for origin in [PositionOrigin.nodeInfo, .replayed] {
            XCTAssertNil(position(fix: 0, origin: origin).checkedFixTimeMs(nowMs: now), "\(origin)")
            XCTAssertNil(position(fix: 0, origin: origin).myFixTimeMs(nowMs: now), "\(origin)")
        }
    }

    func testRule10StoredPositionGpsStampDecidesAlone() {
        // A fresh send time must not pass an old GPS fix.
        let p = position(fix: now - 1_000, gps: now - 2 * 3_600_000, origin: .nodeInfo)
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - 2 * 3_600_000)
        XCTAssertNil(p.myFixTimeMs(nowMs: now))
    }

    func testRule10StoredPositionAheadOfNowIsNotTrusted() {
        XCTAssertEqual(position(fix: now + future, origin: .nodeInfo).checkedFixTimeMs(nowMs: now), now + future)
        XCTAssertNil(position(fix: now + future + 1, origin: .nodeInfo).checkedFixTimeMs(nowMs: now))
        XCTAssertNil(position(fix: now + future + 1, origin: .nodeInfo).myFixTimeMs(nowMs: now))
    }

    func testRule10MyOwnStoredPositionMustBeAtMostTenMinutesOld() {
        for origin in [PositionOrigin.nodeInfo, .replayed] {
            XCTAssertEqual(position(fix: now - stored, origin: origin).myFixTimeMs(nowMs: now), now - stored, "\(origin)")
            XCTAssertNil(position(fix: now - stored - 1, origin: origin).myFixTimeMs(nowMs: now), "\(origin)")
            XCTAssertEqual(position(gps: now - 1, origin: origin).myFixTimeMs(nowMs: now), now - 1, "\(origin)")
        }
    }

    func testRule10MyOwnStoredPositionReplayedLongAfterItArrivedIsJudgedByNow() {
        // Arrived 20 min ago with a stamp from then: too old for "my location" now.
        let p = position(fix: now - 20 * 60_000, arrival: now - 20 * 60_000, origin: .replayed)
        XCTAssertNil(p.myFixTimeMs(nowMs: now))
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - 20 * 60_000)
    }

    func testRule10MyOwnLivePacketIsTheClampedTime() {
        for p in [position(fix: now - 1_000), position(fix: now + future + 1), position(fix: now - past - 1)] {
            XCTAssertEqual(p.myFixTimeMs(nowMs: now), p.checkedFixTimeMs(nowMs: now))
        }
    }

    func testRule10MyOwnLivePacketWithAnOldGpsStampIsNotFresh() {
        // A radio that lost lock indoors keeps sending its last fix with a fresh send time: the GPS
        // stamp decides alone for my own node, so "my location" does not freeze on the radio.
        let p = position(fix: now - 1_000, gps: now - 20 * 60_000)
        let time = p.myFixTimeMs(nowMs: now)
        XCTAssertEqual(time, now - 20 * 60_000)
        XCTAssertLessThanOrEqual(time ?? Int64.min, now - LocationPolicy.freshFixMs)
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - 20 * 60_000, "crew markers agree (RV-3)")
        // A plausible GPS stamp still decides.
        XCTAssertEqual(position(fix: now - 1_000, gps: now - 2_000).myFixTimeMs(nowMs: now), now - 2_000)
    }

    func testRule10MyOwnLivePacketWithAFutureGpsStampIsNil() {
        // The radio's RTC ran fast at fix time and was corrected later: the send time is plausible,
        // the stamp is not. A present stamp decides alone, so the send time must not stand in as fresh.
        let p = position(fix: now - 1_000, gps: now + 2 * 60_000, arrival: now)
        XCTAssertNil(p.myFixTimeMs(nowMs: now))
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - 1_000, "crew markers keep the clamp")
        // The upper bound itself is still accepted.
        XCTAssertEqual(position(fix: now - 1_000, gps: now + future).myFixTimeMs(nowMs: now), now + future)
        XCTAssertNil(position(fix: now - 1_000, gps: now + future + 1).myFixTimeMs(nowMs: now))
    }

    func testRule10MyOwnLivePacketWithoutAnyStampIsNil() {
        XCTAssertNil(position(fix: 0, gps: nil, arrival: now - 5).myFixTimeMs(nowMs: now))
        XCTAssertEqual(position(fix: 0, gps: nil, arrival: now - 5).checkedFixTimeMs(nowMs: now), now - 5)
    }

    func testRule10AnUnknownArrivalCountsAsNow() {
        let p = locationPosition(1, fixTimeMs: now - 1_000, receivedAtMs: 0)
        XCTAssertEqual(p.checkedFixTimeMs(nowMs: now), now - 1_000)
        let q = locationPosition(1, fixTimeMs: 0, receivedAtMs: 0)
        XCTAssertEqual(q.checkedFixTimeMs(nowMs: now), now)
    }
}
