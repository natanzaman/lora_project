import Foundation
import XCTest
@testable import MeshKit

final class RosterAnnouncePolicyTests: XCTestCase {
    private let t0: Int64 = 1_700_000_000_000
    private let minute: Int64 = 60_000

    /// Hands out scripted values (or a bound of the requested range) and records each range asked.
    private final class ScriptedRandom: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int64]
        private var _ranges: [ClosedRange<Int64>] = []
        private let fallbackToUpper: Bool

        init(_ values: [Int64] = [], fallbackToUpper: Bool = false) {
            self.values = values
            self.fallbackToUpper = fallbackToUpper
        }

        var ranges: [ClosedRange<Int64>] { lock.withLock { _ranges } }

        func next(_ range: ClosedRange<Int64>) -> Int64 {
            lock.withLock {
                _ranges.append(range)
                if !values.isEmpty { return values.removeFirst() }
                return fallbackToUpper ? range.upperBound : range.lowerBound
            }
        }
    }

    private func policy(_ random: ScriptedRandom, known: Set<UInt32> = []) -> RosterAnnouncePolicy {
        RosterAnnouncePolicy(knownNodes: known, random: { random.next($0) })
    }

    func testConstantsMatchTheSpec() {
        XCTAssertEqual(RosterAnnouncePolicy.periodMs, 1_800_000)
        XCTAssertEqual(RosterAnnouncePolicy.jitterFraction, 0.2)
        XCTAssertEqual(RosterAnnouncePolicy.periodRangeMs, 1_440_000...2_160_000)
        XCTAssertEqual(RosterAnnouncePolicy.strangerDelayRangeMs, 2_000...10_000)
        XCTAssertEqual(RosterAnnouncePolicy.strangerCooldownMs, 300_000)
    }

    func testReadyAnnouncesAndArmsThePeriodicTimer() {
        let random = ScriptedRandom([30 * minute])
        var p = policy(random)
        XCTAssertNil(p.nextPeriodicAtMs)
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 30 * minute)
        XCTAssertEqual(random.ranges, [RosterAnnouncePolicy.periodRangeMs])
    }

    func testEveryHandshakeAnnouncesAgain() {
        var p = policy(ScriptedRandom())
        XCTAssertTrue(p.onReady(nowMs: t0))
        p.onDisconnect()
        XCTAssertTrue(p.onReady(nowMs: t0 + minute))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + minute + 24 * minute)
    }

    func testOnReadyIfNeededAnnouncesOncePerConnectionAndLeavesTheTimerAlone() {
        let random = ScriptedRandom([30 * minute, 24 * minute])
        var p = policy(random)
        XCTAssertTrue(p.onReadyIfNeeded(nowMs: t0))
        XCTAssertTrue(p.connected)
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 30 * minute)
        // A repeat while connected: no announce, the timer is not re-armed, no draw is made.
        XCTAssertFalse(p.onReadyIfNeeded(nowMs: t0 + 5 * minute))
        XCTAssertFalse(p.onReadyIfNeeded(nowMs: t0 + 6 * minute))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 30 * minute)
        XCTAssertEqual(random.ranges.count, 1)
    }

    func testOnReadyIfNeededAnnouncesAgainAfterADisconnect() {
        var p = policy(ScriptedRandom([30 * minute, 24 * minute]))
        XCTAssertTrue(p.onReadyIfNeeded(nowMs: t0))
        p.onDisconnect()
        XCTAssertNil(p.nextPeriodicAtMs)
        XCTAssertTrue(p.onReadyIfNeeded(nowMs: t0 + minute))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + minute + 24 * minute)
        XCTAssertFalse(p.onReadyIfNeeded(nowMs: t0 + 2 * minute))
    }

    func testOnReadyStillReArmsAfterOnReadyIfNeeded() {
        var p = policy(ScriptedRandom([30 * minute, 24 * minute]))
        XCTAssertTrue(p.onReadyIfNeeded(nowMs: t0))
        XCTAssertTrue(p.onReady(nowMs: t0 + minute))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + minute + 24 * minute)
        XCTAssertFalse(p.onReadyIfNeeded(nowMs: t0 + 2 * minute))
    }

    func testTickBeforeReadyNeverAnnounces() {
        var p = policy(ScriptedRandom())
        XCTAssertFalse(p.onTick(nowMs: t0))
        XCTAssertFalse(p.onTick(nowMs: t0 + 10 * 60 * minute))
    }

    func testTickAtShortestJitterFiresAt24MinutesExactlyOnceThenRearms() {
        // Lower bound first (24 min), then 33 min for the re-arm.
        let random = ScriptedRandom([24 * minute, 33 * minute])
        var p = policy(random)
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertFalse(p.onTick(nowMs: t0 + 24 * minute - 1))
        XCTAssertTrue(p.onTick(nowMs: t0 + 24 * minute))
        XCTAssertFalse(p.onTick(nowMs: t0 + 24 * minute))
        XCTAssertFalse(p.onTick(nowMs: t0 + 30 * minute))
        // Re-armed from the periodic announce with fresh jitter.
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 57 * minute)
        XCTAssertFalse(p.onTick(nowMs: t0 + 57 * minute - 1))
        XCTAssertTrue(p.onTick(nowMs: t0 + 57 * minute))
        XCTAssertEqual(random.ranges, Array(repeating: RosterAnnouncePolicy.periodRangeMs, count: 3))
    }

    func testTickAtLongestJitterWaits36Minutes() {
        var p = policy(ScriptedRandom(fallbackToUpper: true))
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertFalse(p.onTick(nowMs: t0 + 36 * minute - 1))
        XCTAssertTrue(p.onTick(nowMs: t0 + 36 * minute))
    }

    func testLateTickRearmsFromTheTickNotTheMissedDueTime() {
        var p = policy(ScriptedRandom([24 * minute, 24 * minute]))
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertTrue(p.onTick(nowMs: t0 + 50 * minute))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 74 * minute)
    }

    func testDefaultRandomStaysWithinTheBounds() {
        var p = RosterAnnouncePolicy()
        var now = t0
        for _ in 0..<200 {
            XCTAssertTrue(p.onReady(nowMs: now))
            let wait = p.nextPeriodicAtMs! - now
            XCTAssertTrue(RosterAnnouncePolicy.periodRangeMs.contains(wait), "\(wait)")
            let delay = p.onStranger(node: 0xA1, nowMs: now)
            XCTAssertTrue(RosterAnnouncePolicy.strangerDelayRangeMs.contains(delay!), "\(delay!)")
            p.strangerAnnounceWritten(nowMs: now)
            now += RosterAnnouncePolicy.strangerCooldownMs
        }
    }

    func testOutOfRangeRandomIsClampedToTheSpecBounds() {
        var p = policy(ScriptedRandom([0, 99 * minute, 1, 999_999]))
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 24 * minute)
        XCTAssertTrue(p.onTick(nowMs: t0 + 24 * minute))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 24 * minute + 36 * minute)
        XCTAssertEqual(p.onStranger(node: 0xA1, nowMs: t0), 2_000)
        p.strangerAnnounceWritten(nowMs: t0)
        XCTAssertEqual(p.onStranger(node: 0xA1, nowMs: t0 + 5 * minute), 10_000)
    }

    func testUnknownNodeSchedulesAnAnnounceWithinTwoToTenSeconds() {
        let random = ScriptedRandom([30 * minute, 7_500])
        var p = policy(random)
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertEqual(p.onStranger(node: 0xBEEF, nowMs: t0), 7_500)
        XCTAssertTrue(p.strangerPending)
        XCTAssertEqual(random.ranges, [RosterAnnouncePolicy.periodRangeMs, RosterAnnouncePolicy.strangerDelayRangeMs])
        // Checking a node does not make it known: only its roster entry does.
        XCTAssertFalse(p.knownNodes.contains(0xBEEF))
    }

    func testKnownNodeTriggersNothing() {
        let random = ScriptedRandom()
        var p = policy(random, known: [0x11])
        XCTAssertNil(p.onStranger(node: 0x11, nowMs: t0))
        p.recordKnown(node: 0x22)
        XCTAssertNil(p.onStranger(node: 0x22, nowMs: t0))
        XCTAssertFalse(p.strangerPending)
        XCTAssertTrue(random.ranges.isEmpty)
    }

    func testPendingStrangerAnnounceAbsorbsFurtherStrangers() {
        var p = policy(ScriptedRandom())
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertNotNil(p.onStranger(node: 0x1, nowMs: t0))
        XCTAssertNil(p.onStranger(node: 0x2, nowMs: t0 + 1_000))
        XCTAssertNil(p.onStranger(node: 0x1, nowMs: t0 + 9 * minute))
    }

    func testFiveMinuteLimitRunsFromTheWrite() {
        var p = policy(ScriptedRandom())
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertNotNil(p.onStranger(node: 0x1, nowMs: t0))
        let written = t0 + 4_000
        p.strangerAnnounceWritten(nowMs: written)
        XCTAssertFalse(p.strangerPending)
        XCTAssertEqual(p.lastStrangerWrittenAtMs, written)
        // Another stranger, or the same node still unknown, does not shorten the wait.
        XCTAssertNil(p.onStranger(node: 0x2, nowMs: written + minute))
        XCTAssertNil(p.onStranger(node: 0x1, nowMs: written + 5 * minute - 1))
        XCTAssertEqual(p.onStranger(node: 0x1, nowMs: written + 5 * minute), 2_000)
    }

    func testHandshakeAndPeriodicAnnouncesNeitherCountNorResetTheStrangerLimit() {
        var p = policy(ScriptedRandom([24 * minute]))
        XCTAssertTrue(p.onReady(nowMs: t0))
        // A handshake announce does not count: a stranger right after it still draws one.
        XCTAssertNotNil(p.onStranger(node: 0x1, nowMs: t0 + 1))
        p.strangerAnnounceWritten(nowMs: t0 + 2 * minute)
        // A handshake inside the limit does not reset it either way.
        XCTAssertTrue(p.onReady(nowMs: t0 + 3 * minute))
        XCTAssertNil(p.onStranger(node: 0x2, nowMs: t0 + 4 * minute))
        XCTAssertNotNil(p.onStranger(node: 0x2, nowMs: t0 + 7 * minute))
        p.strangerAnnounceWritten(nowMs: t0 + 7 * minute)
        // A periodic announce inside the limit does not reset it.
        XCTAssertTrue(p.onTick(nowMs: t0 + 27 * minute))
        XCTAssertNil(p.onStranger(node: 0x3, nowMs: t0 + 12 * minute - 1))
        XCTAssertNotNil(p.onStranger(node: 0x3, nowMs: t0 + 12 * minute))
    }

    func testStrangerAnnounceDoesNotMoveThePeriodicTimer() {
        var p = policy(ScriptedRandom([30 * minute]))
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertNotNil(p.onStranger(node: 0x1, nowMs: t0 + 10 * minute))
        p.strangerAnnounceWritten(nowMs: t0 + 10 * minute)
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 30 * minute)
        XCTAssertTrue(p.onTick(nowMs: t0 + 30 * minute))
    }

    func testDisconnectClearsTimersButKeepsTheRosterAndTheLimit() {
        var p = policy(ScriptedRandom(), known: [0x11])
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertNotNil(p.onStranger(node: 0x1, nowMs: t0))
        p.onDisconnect()
        XCTAssertNil(p.nextPeriodicAtMs)
        XCTAssertFalse(p.strangerPending)
        XCTAssertFalse(p.onTick(nowMs: t0 + 60 * minute))
        XCTAssertEqual(p.knownNodes, [0x11])
        // The pending one is gone, so a stranger after reconnecting may schedule again.
        XCTAssertTrue(p.onReady(nowMs: t0 + minute))
        XCTAssertNotNil(p.onStranger(node: 0x1, nowMs: t0 + minute))
        p.strangerAnnounceWritten(nowMs: t0 + minute)
        p.onDisconnect()
        // The 5 min limit survives a disconnect and the reconnect.
        XCTAssertTrue(p.onReady(nowMs: t0 + 2 * minute))
        XCTAssertNil(p.onStranger(node: 0x2, nowMs: t0 + 2 * minute))
        XCTAssertNil(p.onStranger(node: 0x11, nowMs: t0 + 9 * minute))
        XCTAssertNotNil(p.onStranger(node: 0x2, nowMs: t0 + 6 * minute))
    }

    /// Review fix 5: the stranger rule only runs while connected (an announce needs the node).
    func testStrangerTriggersNothingBeforeReadyOrAfterDisconnect() {
        // Each handshake draws its period before the stranger draws its delay.
        var p = policy(ScriptedRandom([30 * minute, 7_000, 30 * minute, 8_000]))
        XCTAssertNil(p.onStranger(node: 0x1, nowMs: t0), "before the first handshake")
        XCTAssertFalse(p.strangerPending)
        XCTAssertTrue(p.onReady(nowMs: t0 + minute))
        XCTAssertEqual(p.onStranger(node: 0x1, nowMs: t0 + minute), 7_000)
        p.strangerAnnounceWritten(nowMs: t0 + minute)
        p.onDisconnect()
        XCTAssertNil(p.onStranger(node: 0x2, nowMs: t0 + 10 * minute), "after the link dropped")
        XCTAssertFalse(p.strangerPending)
        XCTAssertTrue(p.onReady(nowMs: t0 + 11 * minute))
        XCTAssertEqual(p.onStranger(node: 0x2, nowMs: t0 + 11 * minute), 8_000)
    }

    func testDroppedStrangerAnnounceClearsPendingWithoutStartingTheCooldown() {
        var p = policy(ScriptedRandom())
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertNotNil(p.onStranger(node: 0x1, nowMs: t0))
        XCTAssertNil(p.onStranger(node: 0x2, nowMs: t0 + 1_000), "pending blocks a second stranger")
        p.strangerAnnounceDropped()
        XCTAssertFalse(p.strangerPending)
        XCTAssertNil(p.lastStrangerWrittenAtMs, "a refused announce starts no cooldown")
        XCTAssertNotNil(p.onStranger(node: 0x2, nowMs: t0 + 2_000), "the next stranger schedules at once")
    }

    // MARK: Draft 10 (P32): no stranger rule

    /// Draft 10 has no stranger rule (spec 11, Roster): an unknown sender, connected or not, schedules
    /// nothing, however many times it is reported, and the legacy policy still does.
    func testDraft10NeverSchedulesAStrangerAnnounce() {
        var p = RosterAnnouncePolicy.draft10(random: { $0.lowerBound })
        XCTAssertFalse(p.strangerRuleEnabled)
        XCTAssertNil(p.onStranger(node: 0x1, nowMs: t0), "not connected")
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertNil(p.onStranger(node: 0x1, nowMs: t0))
        XCTAssertNil(p.onStranger(node: 0x2, nowMs: t0 + 10 * minute))
        XCTAssertFalse(p.strangerPending)
        XCTAssertNil(p.lastStrangerWrittenAtMs)
        var legacy = policy(ScriptedRandom())
        XCTAssertTrue(legacy.strangerRuleEnabled)
        XCTAssertTrue(legacy.onReady(nowMs: t0))
        XCTAssertNotNil(legacy.onStranger(node: 0x1, nowMs: t0))
    }

    /// The handshake announce and the 24 to 36 min periodic one stay under Draft 10.
    func testDraft10KeepsTheHandshakeAndThePeriodicAnnounce() {
        let random = ScriptedRandom([24 * minute, 36 * minute])
        var p = RosterAnnouncePolicy.draft10(random: { random.next($0) })
        XCTAssertTrue(p.onReady(nowMs: t0))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 24 * minute)
        XCTAssertFalse(p.onTick(nowMs: t0 + 24 * minute - 1))
        XCTAssertTrue(p.onTick(nowMs: t0 + 24 * minute))
        XCTAssertEqual(p.nextPeriodicAtMs, t0 + 24 * minute + 36 * minute)
        XCTAssertEqual(random.ranges, [RosterAnnouncePolicy.periodRangeMs, RosterAnnouncePolicy.periodRangeMs])
        p.onDisconnect()
        XCTAssertTrue(p.onReady(nowMs: t0 + 100 * minute), "every handshake announces")
    }
}
