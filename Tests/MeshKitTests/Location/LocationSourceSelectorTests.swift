import XCTest
@testable import MeshKit

final class LocationSourceSelectorTests: XCTestCase {
    private typealias Active = LocationSourceSelector.Active

    /// The availability stream, counting what the selector has taken. Its `for await` asks for the
    /// next value only after `handle(available:)` for the previous one returned, so a pull past
    /// the last yielded value means every yielded value was handled.
    private final class AvailabilityFeed: @unchecked Sendable {
        private let lock = NSLock()
        private var yielded = 0
        private var pulls = 0
        private var iterator: AsyncStream<Bool>.Iterator
        private let continuation: AsyncStream<Bool>.Continuation
        private(set) var stream: AsyncStream<Bool>!

        init() {
            let (inner, continuation) = AsyncStream<Bool>.makeStream()
            self.continuation = continuation
            iterator = inner.makeAsyncIterator()
            // Weak: `stream` is stored in self, so a strong capture would be a retain cycle.
            stream = AsyncStream(unfolding: { [weak self] in
                guard let self else { return nil }
                lock.withLock { self.pulls += 1 }
                // Only the selector's single loop pulls, one call at a time.
                return await iterator.next()
            })
        }

        func yield(_ value: Bool) {
            lock.withLock { yielded += 1 }
            continuation.yield(value)
        }

        var handledAll: Bool {
            lock.withLock { pulls > yielded }
        }
    }

    private struct Rig {
        let node: LocationFakeSource
        let phone: LocationFakeSource
        let tracker: LocationRunTracker
        let clock: ManualClock
        let availability: AvailabilityFeed
        let selector: LocationSourceSelector

        init(paired: Bool = true, delayMs: Int64 = 15_000, yieldsInCalls: Int = 0) {
            tracker = LocationRunTracker()
            node = LocationFakeSource(kind: .node, tracker: tracker, yieldsInCalls: yieldsInCalls)
            phone = LocationFakeSource(kind: .phone, tracker: tracker, yieldsInCalls: yieldsInCalls)
            clock = ManualClock()
            availability = AvailabilityFeed()
            selector = LocationSourceSelector(
                node: node, phone: phone, nodeAvailability: availability.stream, clock: clock,
                handoverDelayMs: delayMs, nodePaired: paired
            )
        }

        func waitActive(_ expected: Active) async -> Bool {
            await eventually { await selector.active() == expected }
        }

        /// Waits until the selector has handled every value yielded so far, transition included.
        /// Before an `advance`: a handover armed by a `false` must not fire before the `true`
        /// queued behind it is handled.
        func waitHandled(file: StaticString = #filePath, line: UInt = #line) async {
            let ok = await eventually { availability.handledAll }
            XCTAssertTrue(ok, "the selector did not handle every availability value", file: file, line: line)
        }

        /// Gives queued transitions a chance to run when asserting "nothing happened".
        func settle() async {
            for _ in 0..<100 { await Task.yield() }
        }

        func assertNeverBothRunning(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertLessThanOrEqual(tracker.peak, 1, "both sources ran at once", file: file, line: line)
            XCTAssertEqual(node.redundantCalls, 0, "node got a redundant start/stop", file: file, line: line)
            XCTAssertEqual(phone.redundantCalls, 0, "phone got a redundant start/stop", file: file, line: line)
        }

        /// Starts with the node ready and waits for `.node`.
        func startOnNode() async {
            await selector.start()
            availability.yield(true)
            let ok = await waitActive(.node)
            XCTAssertTrue(ok)
        }

        /// Starts with the node missing and walks the clock past the delay to reach `.phone`.
        func startOnPhone(delayMs: Int64 = 15_000) async {
            await selector.start()
            availability.yield(false)
            let parked = await clock.waitForSleepers(1)
            XCTAssertTrue(parked)
            await clock.advance(byMs: delayMs)
            let ok = await waitActive(.phone)
            XCTAssertTrue(ok)
        }
    }

    // MARK: - Basics

    func testInitialActiveIsNone() async {
        let rig = Rig()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        let latest = await rig.selector.latest()
        XCTAssertNil(latest)
        XCTAssertEqual(rig.node.calls, [])
        XCTAssertEqual(rig.phone.calls, [])
    }

    // MARK: - Start

    func testStartsWithNodeAvailablePhoneNeverStarted() async {
        let rig = Rig()
        await rig.startOnNode()
        XCTAssertEqual(rig.node.calls, ["start"])
        XCTAssertEqual(rig.phone.calls, [])
        // Even after the handover delay would have elapsed, the phone stays off.
        await rig.clock.advance(byMs: 60_000)
        let active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        XCTAssertEqual(rig.phone.calls, [])
        rig.assertNeverBothRunning()
    }

    func testNodeBecomesActiveImmediatelyWithoutAdvancingClock() async {
        let rig = Rig()
        await rig.selector.start()
        rig.availability.yield(true)
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
    }

    func testStartsWithoutNodePairedWaitsForDelayBeforePhone() async {
        let rig = Rig(paired: true)
        await rig.selector.start()
        rig.availability.yield(false)
        let parked = await rig.clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await rig.clock.advance(byMs: 14_999)
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.phone.calls, [], "phone GPS must stay off during the delay")
        await rig.clock.advance(byMs: 1)
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
        active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
        XCTAssertEqual(rig.phone.calls, ["start"])
        XCTAssertEqual(rig.node.calls, [], "the node source was never started, so it is never stopped")
        rig.assertNeverBothRunning()
    }

    func testStartWithNoAvailabilityValueStillHandsOverToPhoneAfterDelay() async {
        // Before the first availability element the node is treated as absent.
        let rig = Rig(paired: true)
        await rig.selector.start()
        let parked = await rig.clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await rig.clock.advance(byMs: 15_000)
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
    }

    func testCustomHandoverDelay() async {
        let rig = Rig(delayMs: 3_000)
        await rig.selector.start()
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 2_999)
        await rig.settle()
        XCTAssertEqual(rig.phone.calls, [])
        await rig.clock.advance(byMs: 1)
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
    }

    func testUnpairedGoesToPhoneImmediatelyWithoutDelay() async {
        let rig = Rig(paired: false)
        await rig.selector.start()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
        XCTAssertEqual(rig.phone.calls, ["start"])
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        rig.availability.yield(false)
        await rig.waitHandled()
        // A handover would register its timer from its own task: give it time to show.
        await rig.settle()
        // Negative assertion: under load it can miss a late-armed handover (a false pass), never fail falsely.
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        XCTAssertEqual(rig.phone.calls, ["start"])
        rig.assertNeverBothRunning()
    }

    func testUnpairedSwitchesToNodeTheMomentOneIsAvailable() async {
        let rig = Rig(paired: false)
        await rig.selector.start()
        rig.availability.yield(true)
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
        XCTAssertEqual(rig.node.calls, ["start"])
        rig.assertNeverBothRunning()
    }

    func testUnpairedButNodeAlreadyAvailableAtStart() async {
        let rig = Rig(paired: false)
        rig.availability.yield(true)  // buffered before start
        await rig.selector.start()
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        // The phone may or may not have been started first; either way never both.
        await rig.settle()
        XCTAssertEqual(rig.tracker.currentlyRunning, 1)
        rig.assertNeverBothRunning()
        XCTAssertEqual(rig.node.calls, ["start"])
    }

    func testStartIsIdempotent() async {
        let rig = Rig()
        await rig.selector.start()
        await rig.selector.start()
        rig.availability.yield(true)
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.node.calls, ["start"])
    }

    // MARK: - Node -> phone

    func testNodeToPhoneOnlyAfterDelay() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.availability.yield(false)
        let parked = await rig.clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await rig.clock.advance(byMs: 14_999)
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .node, "node stays active until the delay elapses")
        XCTAssertEqual(rig.phone.calls, [])
        XCTAssertEqual(rig.node.calls, ["start"])
        await rig.clock.advance(byMs: 1)
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
        active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
        XCTAssertEqual(rig.phone.calls, ["start"])
        rig.assertNeverBothRunning()
    }

    func testBlipShorterThanDelayNeverStartsPhone() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 5_000)
        rig.availability.yield(true)
        let cancelled = await eventually { rig.clock.sleeperCount == 0 }
        XCTAssertTrue(cancelled, "the pending handover must be cancelled")
        await rig.clock.advance(byMs: 60_000)
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        XCTAssertEqual(rig.phone.calls, [])
        XCTAssertEqual(rig.node.calls, ["start"], "no restart on a blip")
        rig.assertNeverBothRunning()
    }

    func testBlipAtLaunchBeforeLinkIsUpNeverStartsPhone() async {
        let rig = Rig()
        await rig.selector.start()
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 10_000)  // BLE link still coming up
        rig.availability.yield(true)
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        await rig.clock.advance(byMs: 60_000)
        XCTAssertEqual(rig.phone.calls, [])
    }

    func testDelayRestartsAfterEachNewOutage() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 14_000)
        rig.availability.yield(true)
        let cancelled = await eventually { rig.clock.sleeperCount == 0 }
        XCTAssertTrue(cancelled)
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 14_000)  // 28 s in total, but only 14 s of this outage
        await rig.settle()
        XCTAssertEqual(rig.phone.calls, [])
        await rig.clock.advance(byMs: 1_000)
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
    }

    func testRepeatedUnavailableDoesNotRestartTheDelay() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 10_000)
        rig.availability.yield(false)
        await rig.waitHandled()
        await rig.clock.advance(byMs: 5_000)
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
    }

    // MARK: - Phone -> node

    func testPhoneToNodeImmediatelyAndPhoneStopped() async {
        let rig = Rig()
        await rig.startOnPhone()
        rig.availability.yield(true)
        let ok = await rig.waitActive(.node)  // no clock advance needed
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
        XCTAssertEqual(rig.node.calls, ["start"])
        XCTAssertEqual(rig.tracker.currentlyRunning, 1)
        rig.assertNeverBothRunning()
    }

    func testPhoneActiveIgnoresFurtherUnavailable() async {
        let rig = Rig()
        await rig.startOnPhone()
        rig.availability.yield(false)
        await rig.waitHandled()
        // A handover would register its timer from its own task: give it time to show.
        await rig.settle()
        // Negative assertion: under load it can miss a late-armed handover (a false pass), never fail falsely.
        XCTAssertEqual(rig.clock.sleeperCount, 0)
        XCTAssertEqual(rig.phone.calls, ["start"])
    }

    // MARK: - Flapping and re-entrancy

    func testRapidFlappingFromNodeEndsOnNodeWithPhoneNeverStarted() async {
        let rig = Rig(yieldsInCalls: 5)
        await rig.startOnNode()
        for _ in 0..<5 {
            rig.availability.yield(false)
            rig.availability.yield(true)
        }
        await rig.waitHandled()
        await rig.clock.advance(byMs: 60_000)
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        XCTAssertEqual(rig.phone.calls, [])
        XCTAssertEqual(rig.node.calls, ["start"])
        rig.assertNeverBothRunning()
    }

    func testRapidFlappingFromPhoneEndsOnNode() async {
        let rig = Rig(yieldsInCalls: 5)
        await rig.startOnPhone()
        // true/false/true quickly: transitions are serialized and the last value wins.
        rig.availability.yield(true)
        rig.availability.yield(false)
        rig.availability.yield(true)
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        await rig.waitHandled()
        await rig.clock.advance(byMs: 60_000)
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        XCTAssertEqual(rig.tracker.currentlyRunning, 1)
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
        XCTAssertEqual(rig.node.calls, ["start"])
        rig.assertNeverBothRunning()
    }

    func testRapidFlappingEndingUnavailableHandsOverOnce() async {
        let rig = Rig(yieldsInCalls: 5)
        await rig.startOnPhone()
        rig.availability.yield(true)
        rig.availability.yield(false)
        rig.availability.yield(true)
        rig.availability.yield(false)
        let nodeUp = await rig.waitActive(.node)
        XCTAssertTrue(nodeUp)
        await rig.waitHandled()
        let parked = await rig.clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await rig.clock.advance(byMs: 15_000)
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.tracker.currentlyRunning, 1)
        rig.assertNeverBothRunning()
    }

    func testSwitchingBothWaysRepeatedly() async {
        let rig = Rig(yieldsInCalls: 3)
        await rig.selector.start()
        for round in 1...3 {
            rig.availability.yield(true)
            var ok = await rig.waitActive(.node)
            XCTAssertTrue(ok, "round \(round) node")
            rig.availability.yield(false)
            _ = await rig.clock.waitForSleepers(1)
            await rig.clock.advance(byMs: 15_000)
            ok = await rig.waitActive(.phone)
            XCTAssertTrue(ok, "round \(round) phone")
        }
        XCTAssertEqual(rig.node.calls, ["start", "stop", "start", "stop", "start", "stop"])
        // The phone only ever starts after an outage, and stops when the node returns.
        XCTAssertEqual(rig.phone.calls, ["start", "stop", "start", "stop", "start"])
        rig.assertNeverBothRunning()
    }

    func testStopDuringPendingTransitionLeavesBothStopped() async {
        let rig = Rig(yieldsInCalls: 20)
        await rig.selector.start()
        rig.availability.yield(true)
        async let stopping: Void = rig.selector.stop()
        _ = await stopping
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.tracker.currentlyRunning, 0)
        rig.assertNeverBothRunning()
    }

    // MARK: - Stop

    func testStopStopsRunningNodeAndGoesToNone() async {
        let rig = Rig()
        await rig.startOnNode()
        await rig.selector.stop()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
        XCTAssertEqual(rig.phone.calls, [])
        XCTAssertEqual(rig.tracker.currentlyRunning, 0)
    }

    func testStopStopsRunningPhone() async {
        let rig = Rig()
        await rig.startOnPhone()
        await rig.selector.stop()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
        XCTAssertEqual(rig.node.calls, [])
        XCTAssertEqual(rig.tracker.currentlyRunning, 0)
    }

    func testStopCancelsPendingHandover() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.selector.stop()
        await rig.clock.advance(byMs: 60_000)
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.phone.calls, [], "a stopped selector must not turn the phone GPS on")
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
    }

    func testStopIsIdempotentAndHarmlessBeforeStart() async {
        let rig = Rig()
        await rig.selector.stop()
        XCTAssertEqual(rig.node.calls, [])
        XCTAssertEqual(rig.phone.calls, [])
        await rig.startOnNode()
        await rig.selector.stop()
        await rig.selector.stop()
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
    }

    func testAvailabilityAfterStopIsIgnored() async {
        let rig = Rig()
        await rig.startOnNode()
        await rig.selector.stop()
        rig.availability.yield(true)
        rig.availability.yield(false)
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
        XCTAssertEqual(rig.phone.calls, [])
    }

    func testStopClearsLatest() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.node.emit(locationFix(.node, timeMs: 5))
        let got = await eventually { await rig.selector.latest() != nil }
        XCTAssertTrue(got)
        await rig.selector.stop()
        let latest = await rig.selector.latest()
        XCTAssertNil(latest)
    }

    // MARK: - Fixes

    func testMyLocationYieldsActiveSourceFixes() async {
        let rig = Rig()
        let out = LocationCollector(await rig.selector.myLocation())
        await rig.startOnNode()
        let nodeFix = locationFix(.node, lat: 10, timeMs: 100)
        rig.node.emit(nodeFix)
        var ok = await eventually { out.items.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(out.items, [nodeFix])
        let latest = await rig.selector.latest()
        XCTAssertEqual(latest, nodeFix)

        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 15_000)
        ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
        let phoneFix = locationFix(.phone, lat: 20, timeMs: 200)
        rig.phone.emit(phoneFix)
        ok = await eventually { out.items.count == 2 }
        XCTAssertTrue(ok)
        XCTAssertEqual(out.items, [nodeFix, phoneFix])
        let latest2 = await rig.selector.latest()
        XCTAssertEqual(latest2, phoneFix)
    }

    func testLateFixesFromOldSourceAreDropped() async {
        let rig = Rig()
        let out = LocationCollector(await rig.selector.myLocation())
        await rig.startOnNode()
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 15_000)
        var ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)

        rig.node.emit(locationFix(.node, lat: 99, timeMs: 999))  // late fix from the stopped node
        let good = locationFix(.phone, lat: 1, timeMs: 1_000)
        rig.phone.emit(good)  // sentinel: ordered after the late one
        ok = await eventually { out.items.contains(good) }
        XCTAssertTrue(ok)
        XCTAssertEqual(out.items, [good], "node fix leaked after the switch")
        let latest = await rig.selector.latest()
        XCTAssertEqual(latest, good)

        // And the other way: a late phone fix after switching back to the node.
        rig.availability.yield(true)
        ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        rig.phone.emit(locationFix(.phone, lat: 98, timeMs: 2_000))
        let nodeGood = locationFix(.node, lat: 2, timeMs: 3_000)
        rig.node.emit(nodeGood)
        ok = await eventually { out.items.contains(nodeGood) }
        XCTAssertTrue(ok)
        XCTAssertEqual(out.items, [good, nodeGood], "phone fix leaked after the switch")
    }

    func testLatestClearsWhenActiveSourceChanges() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.node.emit(locationFix(.node, timeMs: 10))
        var ok = await eventually { await rig.selector.latest() != nil }
        XCTAssertTrue(ok)
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 15_000)
        ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
        let latest = await rig.selector.latest()
        XCTAssertNil(latest, "the node's fix must not be reported as the phone's latest")
    }

    func testLatestIsNewestOfActiveSource() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.node.emit(locationFix(.node, lat: 1, timeMs: 10))
        let second = locationFix(.node, lat: 2, timeMs: 20)
        rig.node.emit(second)
        let ok = await eventually { await rig.selector.latest() == second }
        XCTAssertTrue(ok)
    }

    func testMultipleMyLocationSubscribersEachGetEveryFix() async {
        let rig = Rig()
        let a = LocationCollector(await rig.selector.myLocation())
        let b = LocationCollector(await rig.selector.myLocation())
        await rig.startOnNode()
        let fix = locationFix(.node, timeMs: 1)
        rig.node.emit(fix)
        let ok = await eventually { a.items == [fix] && b.items == [fix] }
        XCTAssertTrue(ok)
        b.cancel()
        let fix2 = locationFix(.node, timeMs: 2)
        rig.node.emit(fix2)
        let ok2 = await eventually { a.items == [fix, fix2] }
        XCTAssertTrue(ok2)
    }

    func testSubscribingLateMissesEarlierFixes() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.node.emit(locationFix(.node, timeMs: 1))
        _ = await eventually { await rig.selector.latest() != nil }
        let late = LocationCollector(await rig.selector.myLocation())
        let fix = locationFix(.node, timeMs: 2)
        rig.node.emit(fix)
        let ok = await eventually { late.items == [fix] }
        XCTAssertTrue(ok)
    }

    // MARK: - activeChanges

    func testActiveChangesSequence() async {
        let rig = Rig()
        let changes = LocationCollector(await rig.selector.activeChanges())
        let ok0 = await eventually { changes.items == [.none] }
        XCTAssertTrue(ok0, "first element is the current value")

        await rig.selector.start()
        rig.availability.yield(true)
        _ = await rig.waitActive(.node)
        rig.availability.yield(false)
        _ = await rig.clock.waitForSleepers(1)
        await rig.clock.advance(byMs: 15_000)
        _ = await rig.waitActive(.phone)
        rig.availability.yield(true)
        _ = await rig.waitActive(.node)
        await rig.selector.stop()
        let ok = await eventually { changes.items == [.none, .node, .phone, .node, .none] }
        XCTAssertTrue(ok, "got \(changes.items)")
    }

    func testActiveChangesDoesNotRepeatTheSameValue() async {
        let rig = Rig()
        let changes = LocationCollector(await rig.selector.activeChanges())
        await rig.selector.start()
        rig.availability.yield(true)
        rig.availability.yield(true)
        rig.availability.yield(true)
        _ = await rig.waitActive(.node)
        await rig.waitHandled()
        await rig.settle()
        XCTAssertEqual(changes.items, [.none, .node])
    }

    func testLateActiveChangesSubscriberStartsAtCurrentValue() async {
        let rig = Rig()
        await rig.startOnNode()
        let late = LocationCollector(await rig.selector.activeChanges())
        let ok = await eventually { late.items == [.node] }
        XCTAssertTrue(ok)
    }

    func testMultipleActiveChangesSubscribers() async {
        let rig = Rig()
        let a = LocationCollector(await rig.selector.activeChanges())
        let b = LocationCollector(await rig.selector.activeChanges())
        await rig.selector.start()
        rig.availability.yield(true)
        let ok = await eventually { a.items == [.none, .node] && b.items == [.none, .node] }
        XCTAssertTrue(ok)
    }

    // MARK: - availability(from:)

    func testAvailabilityMapsReadyAndUnavailableDeduplicated() async {
        let sender = LocationFakeSender(initial: .unavailable)
        let stream = await LocationSourceSelector.availability(from: sender)
        let got = LocationCollector(stream)
        let first = await eventually { got.items == [false] }
        XCTAssertTrue(first, "first element reflects the current state")

        sender.emit(.state(.unavailable))                    // duplicate
        sender.emit(.state(.ready(myNodeNum: 1)))
        sender.emit(.result(packetId: 5, outcome: .heardOnMesh))  // not a state: ignored
        sender.emit(.state(.ready(myNodeNum: 1)))            // duplicate
        sender.emit(.state(.ready(myNodeNum: 2)))            // still ready: de-duplicated
        sender.emit(.state(.unavailable))
        sender.emit(.state(.unavailable))
        sender.emit(.state(.ready(myNodeNum: 3)))
        let ok = await eventually { got.items == [false, true, false, true] }
        XCTAssertTrue(ok, "got \(got.items)")
    }

    func testAvailabilityStartsReady() async {
        let sender = LocationFakeSender(initial: .ready(myNodeNum: 9))
        let got = LocationCollector(await LocationSourceSelector.availability(from: sender))
        let ok = await eventually { got.items == [true] }
        XCTAssertTrue(ok)
    }

    func testAvailabilityStreamsAreIndependentPerCall() async {
        let sender = LocationFakeSender(initial: .unavailable)
        let a = LocationCollector(await LocationSourceSelector.availability(from: sender))
        let b = LocationCollector(await LocationSourceSelector.availability(from: sender))
        sender.emit(.state(.ready(myNodeNum: 1)))
        let ok = await eventually { a.items == [false, true] && b.items == [false, true] }
        XCTAssertTrue(ok)
    }

    func testSelectorDrivenByPacketSender() async {
        let tracker = LocationRunTracker()
        let node = LocationFakeSource(kind: .node, tracker: tracker)
        let phone = LocationFakeSource(kind: .phone, tracker: tracker)
        let clock = ManualClock()
        let sender = LocationFakeSender(initial: .unavailable)
        let selector = LocationSourceSelector(
            node: node, phone: phone,
            nodeAvailability: await LocationSourceSelector.availability(from: sender),
            clock: clock
        )
        await selector.start()
        sender.emit(.state(.ready(myNodeNum: 1)))
        var ok = await eventually { await selector.active() == .node }
        XCTAssertTrue(ok)
        sender.emit(.state(.unavailable))
        _ = await clock.waitForSleepers(1)
        await clock.advance(byMs: 15_000)
        ok = await eventually { await selector.active() == .phone }
        XCTAssertTrue(ok)
        XCTAssertLessThanOrEqual(tracker.peak, 1)
        await selector.stop()
    }
}

/// A `PacketSender` whose `events()` starts with the current state, like the real one.
private final class LocationFakeSender: PacketSender, @unchecked Sendable {
    private let fanOut = LocationFanOut<PacketSenderEvent>()
    private let lock = NSLock()
    private var state: PacketSenderState

    init(initial: PacketSenderState) { state = initial }

    func send(_ packet: OutgoingPacket) async throws -> UInt32 { 1 }

    func requireCrew(_ crewKey: CrewKey?) async {}

    func sendRefusal(for packet: OutgoingPacket) async -> PacketSendError? { nil }

    func events() async -> AsyncStream<PacketSenderEvent> {
        lock.withLock { fanOut.subscribe(initial: .state(state)) }
    }

    func emit(_ event: PacketSenderEvent) {
        lock.lock()
        if case .state(let s) = event { state = s }
        lock.unlock()
        fanOut.yield(event)
    }
}
