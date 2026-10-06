import XCTest
@testable import MeshKit

final class ReplayWindowTests: XCTestCase {
    /// Far from zero so `now - maxAge` stays positive and readable.
    let now: Int64 = 1_800_000_000_000
    let maxAge = ReplayWindow.maxAgeMs
    let maxFuture = ReplayWindow.maxFutureMs

    func testConstantsMatchSpec() {
        XCTAssertEqual(ReplayWindow.maxAgeMs, 86_400_000)
        XCTAssertEqual(ReplayWindow.maxFutureMs, 600_000)
        XCTAssertEqual(ReplayWindow().capacity, 4096)
    }

    func testAgeBoundary() {
        var w = ReplayWindow()
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now - maxAge, nowMs: now), .accept)
        XCTAssertEqual(w.count, 1)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 2, sentAtMs: now - maxAge - 1, nowMs: now), .stale)
        XCTAssertEqual(w.count, 1, "stale is not stored")
    }

    func testFutureBoundary() {
        var w = ReplayWindow()
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now + maxFuture, nowMs: now), .accept)
        XCTAssertEqual(w.count, 1)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 2, sentAtMs: now + maxFuture + 1, nowMs: now), .future)
        XCTAssertEqual(w.count, 1, "future is not stored")
    }

    func testDuplicate() {
        var w = ReplayWindow()
        XCTAssertEqual(w.check(fromNode: 7, msgId: 99, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(w.check(fromNode: 7, msgId: 99, sentAtMs: now, nowMs: now), .duplicate)
        XCTAssertEqual(w.count, 1)
        // A replay claiming a different timestamp is still a duplicate.
        XCTAssertEqual(w.check(fromNode: 7, msgId: 99, sentAtMs: now - 5, nowMs: now), .duplicate)
        XCTAssertEqual(w.count, 1)
    }

    func testSameMsgIdFromDifferentNodeIsNotDuplicate() {
        var w = ReplayWindow()
        XCTAssertEqual(w.check(fromNode: 1, msgId: 5, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(w.check(fromNode: 2, msgId: 5, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 6, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(w.count, 3)
        XCTAssertEqual(w.check(fromNode: 2, msgId: 5, sentAtMs: now, nowMs: now), .duplicate)
    }

    func testStaleBeatsDuplicateAndFutureBeatsDuplicate() {
        var w = ReplayWindow()
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now, nowMs: now), .accept)
        // Same pair, but now claiming an out-of-window time: freshness is checked first.
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now - maxAge - 1, nowMs: now), .stale)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now + maxFuture + 1, nowMs: now), .future)
        XCTAssertEqual(w.count, 1)
    }

    func testEvictionRemovesSmallestSentAt() {
        var w = ReplayWindow(capacity: 2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now - 300, nowMs: now), .accept)  // A
        XCTAssertEqual(w.count, 1)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 2, sentAtMs: now - 100, nowMs: now), .accept)  // B
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 3, sentAtMs: now - 200, nowMs: now), .accept)  // C evicts A
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 2, sentAtMs: now - 100, nowMs: now), .duplicate)  // B kept
        XCTAssertEqual(w.check(fromNode: 1, msgId: 3, sentAtMs: now - 200, nowMs: now), .duplicate)  // C kept
        // A was evicted, so it is accepted again; being the smallest it is evicted straight away.
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now - 300, nowMs: now), .accept)
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now - 300, nowMs: now), .accept, "evicted again, not a duplicate")
    }

    func testEvictionTiesBreakByInsertionOrder() {
        var w = ReplayWindow(capacity: 2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 10, sentAtMs: now, nowMs: now), .accept)  // X seq0
        XCTAssertEqual(w.check(fromNode: 1, msgId: 11, sentAtMs: now, nowMs: now), .accept)  // Y seq1
        XCTAssertEqual(w.check(fromNode: 1, msgId: 12, sentAtMs: now, nowMs: now), .accept)  // Z seq2, evicts X
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 11, sentAtMs: now, nowMs: now), .duplicate)  // Y kept
        XCTAssertEqual(w.check(fromNode: 1, msgId: 12, sentAtMs: now, nowMs: now), .duplicate)  // Z kept
        XCTAssertEqual(w.check(fromNode: 1, msgId: 10, sentAtMs: now, nowMs: now), .accept)  // X again (seq3), evicts Y
        XCTAssertEqual(w.count, 2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 12, sentAtMs: now, nowMs: now), .duplicate)  // Z kept
        XCTAssertEqual(w.check(fromNode: 1, msgId: 10, sentAtMs: now, nowMs: now), .duplicate)  // X kept
        XCTAssertEqual(w.check(fromNode: 1, msgId: 11, sentAtMs: now, nowMs: now), .accept)  // Y gone: evicts Z (seq2)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 12, sentAtMs: now, nowMs: now), .accept, "Z was evicted")
    }

    func testEvictionPrefersOlderSentAtOverInsertionOrder() {
        var w = ReplayWindow(capacity: 3)
        _ = w.check(fromNode: 1, msgId: 1, sentAtMs: now - 10, nowMs: now)  // seq0
        _ = w.check(fromNode: 1, msgId: 2, sentAtMs: now - 30, nowMs: now)  // seq1, oldest sentAt
        _ = w.check(fromNode: 1, msgId: 3, sentAtMs: now - 20, nowMs: now)  // seq2
        XCTAssertEqual(w.count, 3)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 4, sentAtMs: now, nowMs: now), .accept)  // evicts msg 2
        XCTAssertEqual(w.count, 3)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now - 10, nowMs: now), .duplicate)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 3, sentAtMs: now - 20, nowMs: now), .duplicate)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 4, sentAtMs: now, nowMs: now), .duplicate)
    }

    func testEntriesExpireOnceOlderThanMaxAge() {
        var w = ReplayWindow()
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 2, sentAtMs: now + 1000, nowMs: now), .accept)
        XCTAssertEqual(w.count, 2)

        // Exactly maxAge later: msg 1 is exactly maxAge old and still kept.
        XCTAssertEqual(w.check(fromNode: 1, msgId: 3, sentAtMs: now + maxAge, nowMs: now + maxAge), .accept)
        XCTAssertEqual(w.count, 3)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: now, nowMs: now + maxAge), .duplicate)

        // One ms later msg 1 expires (msg 2 is 999 ms younger so stays).
        XCTAssertEqual(w.check(fromNode: 1, msgId: 4, sentAtMs: now + maxAge + 1, nowMs: now + maxAge + 1), .accept)
        XCTAssertEqual(w.count, 3, "msg 1 expired, msg 4 added")

        // A stale probe still expires entries (step 1 runs before step 2).
        XCTAssertEqual(w.check(fromNode: 9, msgId: 9, sentAtMs: 0, nowMs: now + maxAge + 1000), .stale)
        XCTAssertEqual(w.count, 3, "msg 2 sat exactly at the boundary (now+1000) and is kept")
        XCTAssertEqual(w.check(fromNode: 9, msgId: 9, sentAtMs: 0, nowMs: now + maxAge + 1001), .stale)
        XCTAssertEqual(w.count, 2, "msg 2 expired")

        // A future probe also expires first.
        XCTAssertEqual(w.check(fromNode: 9, msgId: 9, sentAtMs: now + 10 * maxAge, nowMs: now + 3 * maxAge), .future)
        XCTAssertEqual(w.count, 0)
    }

    func testCapacityZeroAndOne() {
        var z = ReplayWindow(capacity: 0)
        XCTAssertEqual(z.check(fromNode: 1, msgId: 1, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(z.count, 0)
        var o = ReplayWindow(capacity: 1)
        XCTAssertEqual(o.check(fromNode: 1, msgId: 1, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(o.check(fromNode: 1, msgId: 2, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(o.count, 1)
        XCTAssertEqual(o.check(fromNode: 1, msgId: 2, sentAtMs: now, nowMs: now), .duplicate)
    }

    func testExtremeTimestampsDoNotTrap() {
        var w = ReplayWindow()
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: .min, nowMs: .max), .stale)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: .max, nowMs: .min), .future)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 1, sentAtMs: .min, nowMs: .min), .accept)
    }

    func testDefaultCapacityEvictsOldest() {
        var w = ReplayWindow()
        for i in 0..<4100 {
            XCTAssertEqual(w.check(fromNode: 1, msgId: UInt64(i), sentAtMs: now + Int64(i), nowMs: now + 5000), .accept)
        }
        XCTAssertEqual(w.count, 4096)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 4099, sentAtMs: now + 4099, nowMs: now + 5000), .duplicate)
        XCTAssertEqual(w.check(fromNode: 1, msgId: 4, sentAtMs: now + 4, nowMs: now + 5000), .duplicate, "ids 0..3 evicted, 4 kept")
        XCTAssertEqual(w.check(fromNode: 1, msgId: 3, sentAtMs: now + 3, nowMs: now + 5000), .accept, "3 was evicted")
    }

    func testCodableRoundTripPreservesBehaviour() throws {
        var w = ReplayWindow(capacity: 3)
        _ = w.check(fromNode: 1, msgId: 1, sentAtMs: now - 3, nowMs: now)
        _ = w.check(fromNode: 2, msgId: .max, sentAtMs: now - 3, nowMs: now)
        _ = w.check(fromNode: 3, msgId: 3, sentAtMs: now - 1, nowMs: now)
        let data = try JSONEncoder().encode(w)
        var copy = try JSONDecoder().decode(ReplayWindow.self, from: data)
        XCTAssertEqual(copy, w)
        XCTAssertEqual(copy.count, 3)
        XCTAssertEqual(copy.capacity, 3)
        XCTAssertEqual(copy.check(fromNode: 2, msgId: .max, sentAtMs: now - 3, nowMs: now), .duplicate)
        XCTAssertEqual(copy.check(fromNode: 3, msgId: 3, sentAtMs: now - 1, nowMs: now), .duplicate)

        // Insertion sequence survives: next insert evicts the older of the tied entries (node 1).
        var original = w
        XCTAssertEqual(original.check(fromNode: 4, msgId: 4, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(copy.check(fromNode: 4, msgId: 4, sentAtMs: now, nowMs: now), .accept)
        XCTAssertEqual(copy, original)
        XCTAssertEqual(copy.check(fromNode: 1, msgId: 1, sentAtMs: now - 3, nowMs: now), .accept, "evicted before round trip semantic")
        XCTAssertEqual(original.check(fromNode: 1, msgId: 1, sentAtMs: now - 3, nowMs: now), .accept)
    }

    func testVerdictRawValues() {
        XCTAssertEqual([ReplayVerdict.accept, .stale, .future, .duplicate].map(\.rawValue),
                       ["accept", "stale", "future", "duplicate"])
    }
}
