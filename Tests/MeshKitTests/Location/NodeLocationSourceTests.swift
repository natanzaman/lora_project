import XCTest
@testable import MeshKit

final class NodeLocationSourceTests: XCTestCase {
    private let me: UInt32 = 0xAAAA_0001
    private let friend: UInt32 = 0xBBBB_0002

    func testKindIsNode() {
        XCTAssertEqual(LocationFeedHolder(me).source.kind, .node)
    }

    func testEmitsOnlyMyNodeAndIgnoresFriends() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(friend, lat: 1, fixTimeMs: 100))
        h.feed.emit(locationPosition(me, lat: 2, fixTimeMs: 200))
        h.feed.emit(locationPosition(friend, lat: 3, fixTimeMs: 300))
        h.feed.emit(locationPosition(me, lat: 4, fixTimeMs: 400))
        let ok = await eventually { got.items.count == 2 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items.map(\.lat), [2, 4])
        XCTAssertTrue(got.items.allSatisfy { $0.nodeNum == self.me })
    }

    func testConversionFields() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 48.5, lng: -122.25, alt: 120, fixTimeMs: 1_700_000_123_000, receivedAtMs: 1_700_000_999_000))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        let fix = got.items[0]
        XCTAssertEqual(fix.lat, 48.5)
        XCTAssertEqual(fix.lng, -122.25)
        XCTAssertEqual(fix.altitudeM, 120)
        XCTAssertNil(fix.accuracyM)
        XCTAssertEqual(fix.fixTimeMs, 1_700_000_123_000)
        XCTAssertEqual(fix.source, .node)
        XCTAssertEqual(fix.nodeNum, me)
    }

    func testMissingAltitudeStaysNil() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, alt: nil, fixTimeMs: 5))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertNil(got.items[0].altitudeM)
    }

    func testFixTimeFallsBackToReceiveTime() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, fixTimeMs: 0, receivedAtMs: 777))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items[0].fixTimeMs, 777)
    }

    func testNewestWinsDropsOlderAndEqual() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))
        h.feed.emit(locationPosition(me, lat: 2, fixTimeMs: 90))   // older: dropped
        h.feed.emit(locationPosition(me, lat: 3, fixTimeMs: 100))  // equal: duplicate, dropped
        h.feed.emit(locationPosition(me, lat: 4, fixTimeMs: 110))
        h.feed.emit(locationPosition(me, lat: 5, fixTimeMs: 105))  // older than 110: dropped
        h.feed.emit(locationPosition(me, lat: 6, fixTimeMs: 120))  // sentinel
        let ok = await eventually { got.items.last?.lat == 6 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items.map(\.lat), [1, 4, 6])
    }

    func testNewestWinsUsesReceiveTimeWhenNodeHasNoTime() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 0, receivedAtMs: 500))
        h.feed.emit(locationPosition(me, lat: 2, fixTimeMs: 0, receivedAtMs: 400))  // dropped
        h.feed.emit(locationPosition(me, lat: 3, fixTimeMs: 0, receivedAtMs: 600))
        let ok = await eventually { got.items.last?.lat == 3 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items.map(\.lat), [1, 3])
    }

    func testFriendsDoNotAffectNewestWinsOrdering() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(friend, fixTimeMs: 10_000))
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
    }

    func testPositionsBeforeMyNodeNumIsKnownAreIgnoredNotBuffered() async {
        let h = LocationFeedHolder(nil)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))  // node number unknown
        h.feed.emit(locationPosition(friend, lat: 2, fixTimeMs: 150))
        // Let the source process (and ignore) them before the number becomes known.
        for _ in 0..<100 { await Task.yield() }
        h.feed.setMyNodeNum(me)
        h.feed.emit(locationPosition(me, lat: 3, fixTimeMs: 200))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items.map(\.lat), [3])
    }

    func testIgnoredEarlyPositionDoesNotBlockLaterOlderTimeStamp() async {
        // A position dropped for an unknown node number must not advance newest-wins.
        let h = LocationFeedHolder(nil)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 900))
        for _ in 0..<100 { await Task.yield() }
        h.feed.setMyNodeNum(me)
        h.feed.emit(locationPosition(me, lat: 2, fixTimeMs: 100))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items.map(\.lat), [2])
    }

    func testNodeNumberChangeResetsOrdering() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 1_000))
        let first = await eventually { got.items.count == 1 }
        XCTAssertTrue(first)
        let other: UInt32 = 0xCCCC_0003
        h.feed.setMyNodeNum(other)  // a different node was paired
        h.feed.emit(locationPosition(other, lat: 2, fixTimeMs: 10))
        let second = await eventually { got.items.count == 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(got.items.map(\.nodeNum), [me, other])
    }

    func testNothingBeforeStart() async {
        let h = LocationFeedHolder(me)
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))
        XCTAssertEqual(h.feed.subscriptions, 0)
        await h.source.start()
        h.feed.emit(locationPosition(me, lat: 2, fixTimeMs: 200))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items.map(\.lat), [2])
    }

    func testStartIsIdempotentAndSubscribesOnce() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        await h.source.start()
        XCTAssertEqual(h.feed.subscriptions, 1)
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))
        let ok = await eventually { got.items.count == 1 }
        XCTAssertTrue(ok)
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(got.items.count, 1, "a duplicate subscription would double-emit")
    }

    func testStopCancelsSubscriptionAndSilencesFixes() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        await h.source.stop()
        await h.source.stop()  // idempotent
        let unsubscribed = await eventually { h.feed.liveSubscribers == 0 }
        XCTAssertTrue(unsubscribed)
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(got.items.isEmpty)
    }

    func testStopBeforeStartIsHarmless() async {
        let h = LocationFeedHolder(me)
        await h.source.stop()
        XCTAssertEqual(h.feed.subscriptions, 0)
    }

    func testResubscribesAfterStopStart() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let got = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))
        let first = await eventually { got.items.count == 1 }
        XCTAssertTrue(first)
        await h.source.stop()
        h.feed.emit(locationPosition(me, lat: 2, fixTimeMs: 200))  // while stopped
        await h.source.start()
        XCTAssertEqual(h.feed.subscriptions, 2)
        // The same timestamp as before the stop is emitted again: a fresh run may
        // replay the node's last position and must not be swallowed.
        h.feed.emit(locationPosition(me, lat: 3, fixTimeMs: 100))
        let ok = await eventually { got.items.count == 2 }
        XCTAssertTrue(ok)
        XCTAssertEqual(got.items.map(\.lat), [1, 3])
        XCTAssertEqual(h.feed.liveSubscribers, 1)
    }

    func testRapidStartStopEndsConsistently() async {
        let h = LocationFeedHolder(me)
        async let a: Void = h.source.start()
        async let b: Void = h.source.stop()
        async let c: Void = h.source.start()
        _ = await (a, b, c)
        // Serialized in call order, however they interleave: the last op decides.
        let stable = await eventually { h.feed.liveSubscribers <= 1 }
        XCTAssertTrue(stable)
        XCTAssertLessThanOrEqual(h.feed.subscriptions, 2)
    }

    func testMultipleSubscribersEachGetEveryFix() async {
        let h = LocationFeedHolder(me)
        await h.source.start()
        let a = LocationCollector(await h.source.fixes())
        let b = LocationCollector(await h.source.fixes())
        h.feed.emit(locationPosition(me, lat: 1, fixTimeMs: 100))
        h.feed.emit(locationPosition(me, lat: 2, fixTimeMs: 200))
        let ok = await eventually { a.items.count == 2 && b.items.count == 2 }
        XCTAssertTrue(ok)
        XCTAssertEqual(a.items, b.items)
    }
}

private struct LocationFeedHolder {
    let feed: LocationPositionFeed
    let source: NodeLocationSource

    init(_ me: UInt32?) {
        feed = LocationPositionFeed(myNodeNum: me)
        source = feed.makeSource()
    }
}
