import XCTest
@testable import MeshKit

/// `LocationSourceSelector` running `LocationPolicy` on live inputs: rules 11, 12, 13 and 15 live here,
/// and the rules the pure policy decides are checked end to end (`LocationPolicyTests` has one per rule).
final class LocationSourceSelectorTests: XCTestCase {
    private typealias Active = LocationSourceSelector.Active

    /// The availability stream, counting what the selector has taken. Its `for await` asks for the
    /// next value only after the selector handled the previous one, so a pull past the last
    /// yielded value means every yielded value was handled.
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
        let clock: ManualClock
        let availability: AvailabilityFeed
        let selector: LocationSourceSelector

        init(
            allowed: Bool = true, paired: Bool = true, crewMatch: Bool = true, navigating: Bool = false,
            phoneDenied: Bool = false, yieldsInCalls: Int = 0
        ) {
            // Separate trackers: the node source is watched the whole run, the phone's GPS only while it feeds.
            node = LocationFakeSource(kind: .node, tracker: LocationRunTracker(), yieldsInCalls: yieldsInCalls)
            phone = LocationFakeSource(kind: .phone, tracker: LocationRunTracker(), yieldsInCalls: yieldsInCalls)
            clock = ManualClock()
            availability = AvailabilityFeed()
            selector = LocationSourceSelector(
                node: node, phone: phone, nodeAvailability: availability.stream, clock: clock,
                allowed: allowed, nodePaired: paired, crewMatch: crewMatch, navigating: navigating,
                phoneDenied: phoneDenied)
        }

        func nodeFix(ageMs: Int64 = 0, accuracyM: Double? = nil, lat: Double = 10) -> LocationFix {
            LocationFix(
                lat: lat, lng: 1, accuracyM: accuracyM, fixTimeMs: clock.nowMs() - ageMs, source: .node, nodeNum: 7)
        }

        func phoneFix(ageMs: Int64 = 0, lat: Double = 20) -> LocationFix {
            LocationFix(lat: lat, lng: 2, accuracyM: 5, fixTimeMs: clock.nowMs() - ageMs, source: .phone)
        }

        func waitActive(_ expected: Active) async -> Bool {
            await eventually { await selector.active() == expected }
        }

        func waitShown(_ fix: LocationFix, _ state: LocationFixState) async -> Bool {
            await eventually { await selector.latest() == ShownLocationFix(fix: fix, state: state) }
        }

        /// Waits until the selector has handled every availability value yielded so far.
        func waitHandled(file: StaticString = #filePath, line: UInt = #line) async {
            let ok = await eventually { availability.handledAll }
            XCTAssertTrue(ok, "the selector did not handle every availability value", file: file, line: line)
        }

        /// Gives queued work a chance to run when asserting "nothing happened".
        func settle() async {
            for _ in 0..<100 { await Task.yield() }
        }

        /// One re-check period on the selector's timer (its only sleeper).
        func tick(file: StaticString = #filePath, line: UInt = #line) async {
            let parked = await clock.waitForSleepers(1)
            XCTAssertTrue(parked, "the re-check timer is not armed", file: file, line: line)
            await clock.advance(byMs: LocationPolicy.recheckIntervalMs)
        }

        func assertNoRedundantCalls(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(node.redundantCalls, 0, "node got a redundant start/stop", file: file, line: line)
            XCTAssertEqual(phone.redundantCalls, 0, "phone got a redundant start/stop", file: file, line: line)
        }

        /// Starts and waits for the phone (rule 2).
        func startOnPhone(file: StaticString = #filePath, line: UInt = #line) async {
            await selector.start()
            let ok = await waitActive(.phone)
            XCTAssertTrue(ok, file: file, line: line)
        }

        /// Starts, connects the radio and gives it a fresh fix: the radio feeds at once (no switch yet).
        @discardableResult
        func startOnNode(file: StaticString = #filePath, line: UInt = #line) async -> LocationFix {
            await startOnPhone(file: file, line: line)
            availability.yield(true)
            await waitHandled(file: file, line: line)
            let fix = nodeFix()
            node.emit(fix)
            let ok = await waitActive(.node)
            XCTAssertTrue(ok, file: file, line: line)
            let shown = await waitShown(fix, .live)
            XCTAssertTrue(shown, "the radio's latest fix is its first fix", file: file, line: line)
            return fix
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
        XCTAssertEqual(rig.clock.sleeperCount, 0)
    }

    func testRule02StartsOnThePhoneEvenWithTheRadioReady() async {
        let rig = Rig()
        rig.availability.yield(true)  // buffered before start
        await rig.selector.start()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
        XCTAssertEqual(rig.phone.calls, ["start"])
        // The radio is watched from the start, but feeds nothing without a fix.
        XCTAssertEqual(rig.node.calls, ["start"])
        await rig.waitHandled()
        await rig.settle()
        let still = await rig.selector.active()
        XCTAssertEqual(still, .phone)
        rig.assertNoRedundantCalls()
    }

    func testStartIsIdempotent() async {
        let rig = Rig()
        await rig.selector.start()
        await rig.selector.start()
        XCTAssertEqual(rig.phone.calls, ["start"])
        XCTAssertEqual(rig.node.calls, ["start"])
    }

    // MARK: - Switching

    func testRule03PhoneToRadioWhenAllOfAToGHold() async {
        let rig = Rig()
        let out = LocationCollector(await rig.selector.myLocation())
        let fix = await rig.startOnNode()
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
        XCTAssertEqual(rig.node.calls, ["start"])
        let ok = await eventually { out.items == [fix] }
        XCTAssertTrue(ok, "got \(out.items)")
        rig.assertNoRedundantCalls()
    }

    func testRadioFixIsNotPassedOnWhileThePhoneFeeds() async {
        let rig = Rig(allowed: false)
        let out = LocationCollector(await rig.selector.myLocation())
        await rig.startOnPhone()
        rig.availability.yield(true)
        await rig.waitHandled()
        rig.node.emit(rig.nodeFix(lat: 99))
        let sentinel = rig.phoneFix()
        rig.phone.emit(sentinel)
        let ok = await eventually { out.items.contains(sentinel) }
        XCTAssertTrue(ok)
        XCTAssertEqual(out.items, [sentinel], "a radio fix fed while the phone feeds")
        let active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
    }

    func testRule01AllowedSwitchesBothWays() async {
        let rig = Rig(allowed: false)
        await rig.startOnPhone()
        rig.availability.yield(true)
        await rig.waitHandled()
        rig.node.emit(rig.nodeFix())
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
        await rig.selector.setAllowed(true)
        active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        await rig.selector.setAllowed(false)
        active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
    }

    func testRule05RadioToPhoneAtOnceOnDisconnect() async {
        let rig = Rig()
        await rig.startOnNode()
        rig.availability.yield(false)
        let ok = await rig.waitActive(.phone)  // no clock advance: no grace, no handover delay
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.phone.calls, ["start", "stop", "start"])
        XCTAssertEqual(rig.node.calls, ["start"], "the radio stays watched")
        rig.assertNoRedundantCalls()
    }

    func testEachHostInputLeavesTheRadioAtOnce() async {
        let changes: [(String, @Sendable (LocationSourceSelector) async -> Void)] = [
            ("allowed (rule 1)", { await $0.setAllowed(false) }),
            ("paired (B)", { await $0.setNodePaired(false) }),
            ("crew (D)", { await $0.setCrewMatch(false) }),
            ("navigating (rule 8)", { await $0.setNavigating(true) }),
        ]
        for (name, change) in changes {
            let rig = Rig()
            await rig.startOnNode()
            await change(rig.selector)
            let active = await rig.selector.active()
            XCTAssertEqual(active, .phone, name)
            rig.assertNoRedundantCalls()
            await rig.selector.stop()
        }
    }

    func testRule06InaccurateRadioFixLeavesTheRadioAndIsNotPassedOn() async {
        let rig = Rig()
        let out = LocationCollector(await rig.selector.myLocation())
        let good = await rig.startOnNode()
        rig.node.emit(rig.nodeFix(accuracyM: 100, lat: 50))
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
        await rig.settle()
        XCTAssertEqual(out.items, [good], "an inaccurate radio fix became my location")
        let latest = await rig.selector.latest()
        XCTAssertEqual(latest, ShownLocationFix(fix: good, state: .aging))
    }

    func testRule07HoldBeforeReturningToTheRadio() async {
        let rig = Rig()
        await rig.startOnNode()  // the first switch, at t0: no switch before it, so no hold
        rig.availability.yield(false)
        var ok = await rig.waitActive(.phone)  // switched back at t0
        XCTAssertTrue(ok)
        rig.availability.yield(true)
        await rig.waitHandled()
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .phone, "held right after a switch")
        for second in [15, 30, 45] {
            await rig.tick()
            await rig.settle()
            active = await rig.selector.active()
            XCTAssertEqual(active, .phone, "held at \(second) s")
        }
        await rig.tick()  // 60 s since the last switch
        ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.phone.calls, ["start", "stop", "start", "stop"])
        rig.assertNoRedundantCalls()
    }

    func testRule07ReturnsToTheRadioTheMomentTheHoldEndsNotOnTheNextTick() async {
        let rig = Rig()
        await rig.startOnPhone()
        let armed = await rig.clock.waitForSleepers(1)  // the re-check timer: ticks at 15, 30, 45, 60, 75 s
        XCTAssertTrue(armed)
        await rig.clock.advance(byMs: 7_000)
        rig.availability.yield(true)
        await rig.waitHandled()
        rig.node.emit(rig.nodeFix())
        var ok = await rig.waitActive(.node)  // switched at 7 s
        XCTAssertTrue(ok)
        rig.availability.yield(false)
        ok = await rig.waitActive(.phone)  // switched back at 7 s: the hold ends at 67 s
        XCTAssertTrue(ok)
        rig.availability.yield(true)
        await rig.waitHandled()
        let both = await rig.clock.waitForSleepers(2)  // the timer and the hold's wake
        XCTAssertTrue(both)
        await rig.clock.advance(byMs: 59_999)
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .phone, "held at 66.999 s")
        await rig.clock.advance(byMs: 1)  // 67 s, between two ticks
        ok = await rig.waitActive(.node)
        XCTAssertTrue(ok, "the radio waited for the next tick")
        active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        rig.assertNoRedundantCalls()
    }

    func testRule11AStaleRadioFixIsNoticedOnTheTimer() async {
        let rig = Rig()
        await rig.startOnNode()  // its fix is taken at t0, when the timer was armed
        for _ in 1...20 { await rig.tick() }  // 300 s: still fresh (rule 4)
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        await rig.tick()  // 315 s
        let ok = await rig.waitActive(.phone)
        XCTAssertTrue(ok)
        active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
    }

    func testRule04AnOldGpsStampOnALivePacketKeepsThePhone() async {
        // The real node source: my radio sends its last fix (lost lock indoors) with a fresh send time.
        let clock = ManualClock()
        let feed = LocationPositionFeed(myNodeNum: 7)
        let node = feed.makeSource(clock: clock)
        let phone = LocationFakeSource(kind: .phone, tracker: LocationRunTracker())
        let availability = AvailabilityFeed()
        let selector = LocationSourceSelector(
            node: node, phone: phone, nodeAvailability: availability.stream, clock: clock)
        let nodeOut = LocationCollector(await node.fixes())
        await selector.start()
        availability.yield(true)
        let handled = await eventually { availability.handledAll }
        XCTAssertTrue(handled)
        let now = clock.nowMs()
        feed.emit(locationPosition(7, fixTimeMs: now - 1_000, receivedAtMs: now, gpsTimestampMs: now - 20 * 60_000))
        let emitted = await eventually { nodeOut.items.count == 1 }
        XCTAssertTrue(emitted)
        XCTAssertEqual(nodeOut.items.first?.fixTimeMs, now - 20 * 60_000)
        for _ in 0..<100 { await Task.yield() }
        let active = await selector.active()
        XCTAssertEqual(active, .phone, "an old GPS fix moved my location to the radio")
        XCTAssertEqual(phone.calls, ["start"])
        await selector.stop()
    }

    func testRule04AFutureGpsStampOnALivePacketKeepsThePhone() async {
        // My radio's RTC ran fast when it took its last fix; the send time is now correct. The future
        // stamp is rejected and the send time must not stand in, so the node yields nothing.
        let clock = ManualClock()
        let feed = LocationPositionFeed(myNodeNum: 7)
        let node = feed.makeSource(clock: clock)
        let phone = LocationFakeSource(kind: .phone, tracker: LocationRunTracker())
        let availability = AvailabilityFeed()
        let selector = LocationSourceSelector(
            node: node, phone: phone, nodeAvailability: availability.stream, clock: clock)
        let nodeOut = LocationCollector(await node.fixes())
        await selector.start()
        availability.yield(true)
        let handled = await eventually { availability.handledAll }
        XCTAssertTrue(handled)
        let now = clock.nowMs()
        feed.emit(locationPosition(7, fixTimeMs: now - 1_000, receivedAtMs: now, gpsTimestampMs: now + 2 * 60_000))
        for _ in 0..<100 { await Task.yield() }
        XCTAssertTrue(nodeOut.items.isEmpty, "a future GPS stamp read as a fresh fix")
        let active = await selector.active()
        XCTAssertEqual(active, .phone, "a future GPS stamp moved my location to the radio")
        XCTAssertEqual(phone.calls, ["start"])
        await selector.stop()
    }

    func testRule14PhoneDeniedLetsTheRadioFeedWithTheArrowOpen() async {
        let rig = Rig(navigating: true, phoneDenied: true)
        await rig.startOnNode()
        await rig.selector.setPhoneDenied(false)
        let active = await rig.selector.active()
        XCTAssertEqual(active, .phone, "with the permission back, G applies again")
    }

    func testRule14PhoneDeniedDoesNotSkipAToF() async {
        let rig = Rig(allowed: false, phoneDenied: true)
        await rig.startOnPhone()
        rig.availability.yield(true)
        await rig.waitHandled()
        rig.node.emit(rig.nodeFix())
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
    }

    // MARK: - Rule 13: one source feeds at a time

    func testRule13PhoneGpsStopsBeforeTheRadioFeeds() async {
        let rig = Rig()
        let out = LocationCollector(await rig.selector.myLocation())
        await rig.startOnPhone()
        rig.phone.closeStopGate()
        rig.availability.yield(true)
        await rig.waitHandled()
        let fix = rig.nodeFix()
        rig.node.emit(fix)
        let parked = await eventually { rig.phone.stopIsWaiting }
        XCTAssertTrue(parked)
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .phone, "the radio fed before the phone's GPS was off")
        XCTAssertTrue(out.items.isEmpty, "a fix was fed while the phone was stopping")
        rig.phone.openStopGate()
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        XCTAssertFalse(rig.phone.running)
        active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        let fed = await eventually { out.items == [fix] }
        XCTAssertTrue(fed)
    }

    func testRule13RapidFlappingNeverLeavesThePhoneRunningUnderTheRadio() async {
        let rig = Rig(yieldsInCalls: 5)
        await rig.startOnNode()
        for _ in 0..<5 {
            rig.availability.yield(false)
            rig.availability.yield(true)
        }
        await rig.waitHandled()
        await rig.settle()
        var active = await rig.selector.active()
        XCTAssertEqual(active, .phone, "held after the first drop")
        XCTAssertTrue(rig.phone.running)
        for _ in 0..<4 { await rig.tick() }
        let ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        await rig.settle()
        active = await rig.selector.active()
        XCTAssertEqual(active, .node)
        XCTAssertFalse(rig.phone.running)
        XCTAssertEqual(rig.node.calls, ["start"])
        rig.assertNoRedundantCalls()
    }

    // MARK: - Rules 12 and 15: the map never goes blank

    func testRule12RadioToPhoneKeepsTheLastFixAgingUntilThePhonesFirst() async {
        let rig = Rig()
        let fix = await rig.startOnNode()
        let shown = LocationCollector(await rig.selector.shownFixChanges())
        await rig.selector.setAllowed(false)
        let aging = ShownLocationFix(fix: fix, state: .aging)
        var latest = await rig.selector.latest()
        XCTAssertEqual(latest, aging, "the switch blanked the fix or kept it live")
        let phoneFix = rig.phoneFix()
        rig.phone.emit(phoneFix)
        let ok = await rig.waitShown(phoneFix, .live)
        XCTAssertTrue(ok)
        latest = await rig.selector.latest()
        XCTAssertEqual(latest?.fix, phoneFix)
        let expected: [ShownLocationFix?] = [
            ShownLocationFix(fix: fix, state: .live), aging, ShownLocationFix(fix: phoneFix, state: .live),
        ]
        let sequence = await eventually { shown.items == expected }
        XCTAssertTrue(sequence, "got \(shown.items)")
    }

    func testRule12PhoneToRadioShowsTheRadiosLatestFixAtOnce() async {
        let rig = Rig()
        await rig.startOnPhone()
        let phoneFix = rig.phoneFix()
        rig.phone.emit(phoneFix)
        var ok = await rig.waitShown(phoneFix, .live)
        XCTAssertTrue(ok)
        let shown = LocationCollector(await rig.selector.shownFixChanges())
        rig.availability.yield(true)
        await rig.waitHandled()
        let nodeFix = rig.nodeFix()
        rig.node.emit(nodeFix)
        ok = await rig.waitShown(nodeFix, .live)
        XCTAssertTrue(ok)
        let expected: [ShownLocationFix?] = [
            ShownLocationFix(fix: phoneFix, state: .live), ShownLocationFix(fix: phoneFix, state: .aging),
            ShownLocationFix(fix: nodeFix, state: .live),
        ]
        ok = await eventually { shown.items == expected }
        XCTAssertTrue(ok, "got \(shown.items)")
    }

    func testRule15ShownFixReadsLastSeenOnTheTimer() async {
        let rig = Rig()
        await rig.startOnPhone()
        let old = rig.phoneFix(ageMs: LocationPolicy.lastSeenAfterMs - 10_000)
        rig.phone.emit(old)
        var ok = await rig.waitShown(old, .live)
        XCTAssertTrue(ok)
        await rig.tick()
        ok = await rig.waitShown(old, .lastSeen)
        XCTAssertTrue(ok, "an old position is kept and labelled, never hidden")
    }

    // MARK: - Stop

    func testStopStopsBothSourcesAndGoesToNone() async {
        let rig = Rig()
        await rig.startOnNode()
        await rig.selector.stop()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
        XCTAssertFalse(rig.phone.running)
        XCTAssertFalse(rig.node.running)
        rig.assertNoRedundantCalls()
    }

    func testStopStopsRunningPhone() async {
        let rig = Rig()
        await rig.startOnPhone()
        await rig.selector.stop()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
    }

    func testStopEndsTheRecheckTimer() async {
        let rig = Rig()
        await rig.startOnPhone()
        let armed = await rig.clock.waitForSleepers(1)
        XCTAssertTrue(armed)
        await rig.selector.stop()
        let ended = await eventually { rig.clock.sleeperCount == 0 }
        XCTAssertTrue(ended)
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
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
    }

    func testInputsAfterStopAreIgnored() async {
        let rig = Rig()
        await rig.startOnPhone()
        await rig.selector.stop()
        rig.availability.yield(true)
        rig.node.emit(rig.nodeFix())
        rig.phone.emit(rig.phoneFix())
        await rig.selector.setAllowed(true)
        await rig.clock.advance(byMs: 60_000)
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        let latest = await rig.selector.latest()
        XCTAssertNil(latest)
        XCTAssertEqual(rig.node.calls, ["start", "stop"])
        XCTAssertEqual(rig.phone.calls, ["start", "stop"])
    }

    func testStopClearsLatest() async {
        let rig = Rig()
        await rig.startOnNode()
        let shown = LocationCollector(await rig.selector.shownFixChanges())
        await rig.selector.stop()
        let latest = await rig.selector.latest()
        XCTAssertNil(latest)
        let ok = await eventually { shown.items.count == 2 && shown.items.last == .some(nil) }
        XCTAssertTrue(ok)
    }

    func testStopDuringPendingTransitionLeavesBothStopped() async {
        let rig = Rig(yieldsInCalls: 20)
        await rig.selector.start()
        rig.availability.yield(true)
        rig.node.emit(rig.nodeFix())
        async let stopping: Void = rig.selector.stop()
        _ = await stopping
        let active = await rig.selector.active()
        XCTAssertEqual(active, .none)
        await rig.settle()
        XCTAssertFalse(rig.phone.running)
        XCTAssertFalse(rig.node.running)
        rig.assertNoRedundantCalls()
    }

    // MARK: - Fixes

    func testMyLocationYieldsTheFeedingSourcesFixes() async {
        let rig = Rig()
        let out = LocationCollector(await rig.selector.myLocation())
        let nodeFix = await rig.startOnNode()
        await rig.clock.advance(byMs: 1)
        let newer = rig.nodeFix(lat: 12)
        rig.node.emit(newer)
        var ok = await eventually { out.items == [nodeFix, newer] }
        XCTAssertTrue(ok, "got \(out.items)")
        await rig.selector.setNavigating(true)
        let phoneFix = rig.phoneFix()
        rig.phone.emit(phoneFix)
        ok = await eventually { out.items == [nodeFix, newer, phoneFix] }
        XCTAssertTrue(ok, "got \(out.items)")
    }

    func testLateFixesFromTheStoppedPhoneAreDropped() async {
        let rig = Rig()
        let out = LocationCollector(await rig.selector.myLocation())
        await rig.startOnPhone()
        let first = rig.phoneFix(lat: 1)
        rig.phone.emit(first)
        var ok = await eventually { out.items == [first] }
        XCTAssertTrue(ok)
        rig.availability.yield(true)
        await rig.waitHandled()
        let nodeFix = rig.nodeFix()
        rig.node.emit(nodeFix)
        ok = await rig.waitActive(.node)
        XCTAssertTrue(ok)
        rig.phone.emit(rig.phoneFix(lat: 98))  // late fix from the stopped phone
        await rig.clock.advance(byMs: 1)
        let sentinel = rig.nodeFix(lat: 3)
        rig.node.emit(sentinel)
        ok = await eventually { out.items.contains(sentinel) }
        XCTAssertTrue(ok)
        XCTAssertEqual(out.items, [first, nodeFix, sentinel], "phone fix leaked after the switch")
    }

    func testMultipleMyLocationSubscribersEachGetEveryFix() async {
        let rig = Rig()
        let a = LocationCollector(await rig.selector.myLocation())
        let b = LocationCollector(await rig.selector.myLocation())
        await rig.startOnPhone()
        let fix = rig.phoneFix(lat: 1)
        rig.phone.emit(fix)
        let ok = await eventually { a.items == [fix] && b.items == [fix] }
        XCTAssertTrue(ok)
        b.cancel()
        let fix2 = rig.phoneFix(lat: 2)
        rig.phone.emit(fix2)
        let ok2 = await eventually { a.items == [fix, fix2] }
        XCTAssertTrue(ok2)
    }

    func testSubscribingLateMissesEarlierFixes() async {
        let rig = Rig()
        await rig.startOnPhone()
        let early = rig.phoneFix(lat: 1)
        rig.phone.emit(early)
        _ = await rig.waitShown(early, .live)
        let late = LocationCollector(await rig.selector.myLocation())
        let fix = rig.phoneFix(lat: 2)
        rig.phone.emit(fix)
        let ok = await eventually { late.items == [fix] }
        XCTAssertTrue(ok)
    }

    // MARK: - activeChanges

    func testActiveChangesSequence() async {
        let rig = Rig()
        let changes = LocationCollector(await rig.selector.activeChanges())
        let ok0 = await eventually { changes.items == [.none] }
        XCTAssertTrue(ok0, "first element is the current value")
        await rig.startOnNode()
        await rig.selector.setAllowed(false)
        await rig.selector.stop()
        let ok = await eventually { changes.items == [.none, .phone, .node, .phone, .none] }
        XCTAssertTrue(ok, "got \(changes.items)")
    }

    func testActiveChangesDoesNotRepeatTheSameValue() async {
        let rig = Rig()
        let changes = LocationCollector(await rig.selector.activeChanges())
        await rig.startOnPhone()
        rig.availability.yield(false)
        rig.availability.yield(false)
        await rig.selector.setNavigating(true)
        await rig.waitHandled()
        await rig.tick()
        await rig.settle()
        XCTAssertEqual(changes.items, [.none, .phone])
    }

    func testAnAbandonedSwitchToTheRadioDoesNotRepeatThePhone() async {
        let rig = Rig()
        let changes = LocationCollector(await rig.selector.activeChanges())
        await rig.startOnPhone()
        rig.phone.closeStopGate()
        rig.availability.yield(true)
        await rig.waitHandled()
        rig.node.emit(rig.nodeFix())
        let parked = await eventually { rig.phone.stopIsWaiting }
        XCTAssertTrue(parked)
        // Back to the phone while its GPS stops: the switch to the radio is abandoned.
        await rig.selector.setAllowed(false)
        rig.phone.openStopGate()
        let restarted = await eventually { rig.phone.calls == ["start", "stop", "start"] }
        XCTAssertTrue(restarted, "got \(rig.phone.calls)")
        await rig.settle()
        let active = await rig.selector.active()
        XCTAssertEqual(active, .phone)
        XCTAssertEqual(changes.items, [.none, .phone], "the phone never stopped feeding")
        rig.assertNoRedundantCalls()
    }

    /// The hold's wake for an older switch fires, but runs only after a newer switch armed its own:
    /// it must not drop the newer wake, which `stop()` then could not cancel.
    func testASupersededHoldWakeKeepsTheNewerOne() async {
        let manual = ManualClock()
        let clock = LatchedWakeClock(manual)
        let node = LocationFakeSource(kind: .node, tracker: LocationRunTracker())
        let phone = LocationFakeSource(kind: .phone, tracker: LocationRunTracker())
        let availability = AvailabilityFeed()
        let selector = LocationSourceSelector(
            node: node, phone: phone, nodeAvailability: availability.stream, clock: clock)
        func waitActive(_ expected: Active) async {
            let ok = await eventually { await selector.active() == expected }
            XCTAssertTrue(ok, "never \(expected)")
        }
        func connect(_ value: Bool) async {
            availability.yield(value)
            let ok = await eventually { availability.handledAll }
            XCTAssertTrue(ok)
        }
        await selector.start()
        await connect(true)
        node.emit(LocationFix(lat: 1, lng: 2, fixTimeMs: manual.nowMs(), source: .node, nodeNum: 7))
        await waitActive(.node)
        let t0 = manual.nowMs()
        await connect(false)
        await waitActive(.phone)  // switched at t0
        let first = t0 + LocationPolicy.switchHoldMs
        clock.latch(deadline: first)
        await connect(true)  // held until `first`: its wake is armed
        let armed = await manual.waitForSleeper(at: first)
        XCTAssertTrue(armed)
        for _ in 0..<4 {  // the re-check timer's ticks, the last one at `first`
            let parked = await manual.waitForSleepers(2)
            XCTAssertTrue(parked)
            await manual.advance(byMs: LocationPolicy.recheckIntervalMs)
        }
        await waitActive(.node)  // the tick at `first` switched; the wake is parked past its sleep
        let woke = await eventually { clock.isLatched }
        XCTAssertTrue(woke)
        await connect(false)
        await waitActive(.phone)  // switched at `first`
        await connect(true)
        let second = first + LocationPolicy.switchHoldMs
        let rearmed = await manual.waitForSleeper(at: second)
        XCTAssertTrue(rearmed)

        clock.releaseLatch()  // the old wake now reaches the selector
        for _ in 0..<100 { await Task.yield() }
        _ = await selector.active()
        await selector.stop()
        XCTAssertEqual(manual.sleeperCount, 0, "a hold wake outlived stop()")
    }

    func testLateActiveChangesSubscriberStartsAtCurrentValue() async {
        let rig = Rig()
        await rig.startOnNode()
        let late = LocationCollector(await rig.selector.activeChanges())
        let ok = await eventually { late.items == [.node] }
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
        let node = LocationFakeSource(kind: .node, tracker: LocationRunTracker())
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
        node.emit(LocationFix(lat: 1, lng: 2, fixTimeMs: clock.nowMs(), source: .node, nodeNum: 1))
        var ok = await eventually { await selector.active() == .node }
        XCTAssertTrue(ok)
        sender.emit(.state(.unavailable))
        ok = await eventually { await selector.active() == .phone }
        XCTAssertTrue(ok)
        XCTAssertEqual(phone.calls, ["start", "stop", "start"])
        await selector.stop()
        XCTAssertEqual(tracker.currentlyRunning, 0)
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
    func requireGate(_ identity: SendGateIdentity) async {}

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

/// A `ManualClock` whose sleep until one chosen deadline, once woken, waits for `releaseLatch()`
/// before it returns, ignoring cancellation then: a timer that fired but has not acted yet.
private final class LatchedWakeClock: MeshClock, @unchecked Sendable {
    private let inner: ManualClock
    private let lock = NSLock()
    private var deadline: Int64?
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    init(_ inner: ManualClock) { self.inner = inner }

    func nowMs() -> Int64 { inner.nowMs() }

    func sleep(forMs ms: Int64) async throws { try await inner.sleep(forMs: ms) }

    func sleep(untilMs deadline: Int64) async throws {
        try await inner.sleep(untilMs: deadline)
        guard lock.withLock({ self.deadline == deadline }) else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func latch(deadline: Int64) {
        lock.withLock { self.deadline = deadline }
    }

    /// A sleep is parked at the latch.
    var isLatched: Bool { lock.withLock { waiter != nil } }

    func releaseLatch() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiter = nil }
            return waiter
        }
        continuation?.resume()
    }
}
