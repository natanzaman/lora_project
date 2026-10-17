import XCTest
import MeshProto
@testable import MeshKit

final class ManualClockTests: XCTestCase {
    func testSleeperWakesOnlyWhenTimeAdvancesPastDeadline() async throws {
        let clock = ManualClock(startMs: 1000)
        let woke = ActorFlag()
        let task = Task {
            try await clock.sleep(forMs: 500)
            await woke.set()
        }
        await clock.waitForSleepers(1)
        await clock.advance(byMs: 499)
        let early = await woke.value
        XCTAssertFalse(early)
        await clock.advance(byMs: 1)
        try await task.value
        let late = await woke.value
        XCTAssertTrue(late)
        XCTAssertEqual(clock.nowMs(), 1500)
    }

    func testCancelledSleeperIsRemoved() async {
        let clock = ManualClock()
        let task = Task { try await clock.sleep(forMs: 10_000) }
        await clock.waitForSleepers(1)
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(clock.sleeperCount, 0)
    }

    /// Equal deadlines wake by rank, then registration order, through both wake paths.
    func testEqualDeadlinesWakeByRankInAdvanceAndWakeNext() async throws {
        for useAdvance in [true, false] {
            let clock = ManualClock(startMs: 0)
            let order = OrderLog()
            let late = Task {
                try await ManualClock.$rank.withValue(1) {
                    try await clock.sleep(forMs: 100)
                    await order.append("rank1")
                }
            }
            await clock.waitForSleepers(1)
            let early = Task {
                try await clock.sleep(forMs: 100)
                await order.append("rank0")
            }
            await clock.waitForSleepers(2)
            if useAdvance {
                await clock.advance(byMs: 100)
            } else {
                clock.wakeNext(upTo: 100)
                try await early.value
                clock.wakeNext(upTo: 100)
            }
            try await late.value
            try await early.value
            let woke = await order.items
            XCTAssertEqual(woke, ["rank0", "rank1"], useAdvance ? "advance" : "wakeNext")
        }
    }
}

private actor OrderLog {
    private(set) var items: [String] = []
    func append(_ item: String) { items.append(item) }
}

private actor ActorFlag {
    private(set) var value = false
    func set() { value = true }
}

final class NodePositionTests: XCTestCase {
    func testConvertsFixedPointCoordinates() throws {
        var p = Position()
        p.latitudeI = 377_694_000
        p.longitudeI = -1_224_862_000
        p.altitude = 12
        p.time = 1_700_000_000
        p.satsInView = 9
        let n = try XCTUnwrap(NodePosition(nodeNum: 0xABCD, position: p, receivedAtMs: 5, origin: .packet))
        XCTAssertEqual(n.lat, 37.7694, accuracy: 1e-9)
        XCTAssertEqual(n.lng, -122.4862, accuracy: 1e-9)
        XCTAssertEqual(n.altitudeM, 12)
        XCTAssertEqual(n.fixTimeMs, 1_700_000_000_000)
        XCTAssertEqual(n.satsInView, 9)
        XCTAssertEqual(n.orderingTimeMs, 1_700_000_000_000)
    }

    func testNoFixIsNil() {
        XCTAssertNil(NodePosition(nodeNum: 1, position: Position(), receivedAtMs: 5, origin: .packet))
    }

    func testOrderingFallsBackToReceivedTime() {
        let n = NodePosition(nodeNum: 1, lat: 1, lng: 2, receivedAtMs: 77)
        XCTAssertEqual(n.orderingTimeMs, 77)
    }

    func testHopsAway() {
        XCTAssertEqual(ReceivedPacket(from: 1, hopLimit: 1, hopStart: 3).hopsAway, 2)
        XCTAssertNil(ReceivedPacket(from: 1, hopLimit: 3, hopStart: 0).hopsAway)
    }
}
