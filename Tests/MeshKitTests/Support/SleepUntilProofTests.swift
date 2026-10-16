import XCTest
@testable import MeshKit

/// T2: a timer computed as "read the clock, then sleep for the difference" fires late by however
/// far the clock moved in between. These tests move the clock at exactly that point, so they fail
/// on a relative sleep every run. (a) and (b) come from the proof branch lora-4c-sleep-until-proof.
final class SleepUntilProofTests: XCTestCase {
    private static let mark = 4242

    /// (a) `DeliveryEngine.park`: the load-retry park must register at its deadline even when
    /// the clock moves between park's last `nowMs()` read and its `sleep` call.
    func testParkWakesAtItsDeadlineWhenTheClockMovesBeforeItsSleep() async {
        let clock = ManualClock()
        let flaky = DeliveryFlakyStore(loadsFail: true)
        let h = DeliveryHarness(clock: clock, store: DeliveryStoreBox(custom: flaky))
        let retry = h.config.sendErrorRetryDelayMs
        let t0 = clock.nowMs()
        await h.startEngine()
        // Let the loop settle on its load-retry park first: the signal `start()` leaves pending
        // wakes the first park at once, and the loop re-parks.
        await h.parked(at: t0 + retry)
        await h.settle()
        let mark = clock.registrations
        await h.settle()
        XCTAssertEqual(clock.registrations, mark, "the attempt loop is still re-parking")

        // The retry wakes the loop; its load fails again and it re-parks until `deadline`.
        // The hook moves the clock by `delta` between park's last clock read and its sleep.
        let deadline = t0 + 2 * retry
        let delta: Int64 = 1_000
        clock.beforeNextSleep { clock.jump(toMs: clock.nowMs() + delta) }
        let before = await flaky.failedLoads
        await clock.advance(byMs: retry)
        let reparked = await clock.waitForSleeper(after: mark)
        XCTAssertTrue(reparked, "the attempt loop never re-parked")
        XCTAssertEqual(clock.nowMs(), t0 + retry + delta, "the hook did not move the clock")
        XCTAssertEqual(clock.nextDeadline, deadline,
                       "park registered at deadline + \((clock.nextDeadline ?? deadline) - deadline) ms")
        let afterWake = await flaky.failedLoads
        XCTAssertEqual(afterWake, before + 1)
        await clock.advance(byMs: deadline - clock.nowMs())
        let retried = await eventually { await flaky.failedLoads > afterWake }
        XCTAssertTrue(retried, "the load retry did not run at its deadline")
        await h.engine.stop()
    }

    /// (b) Session reconnect backoff: a test's `advance` by the backoff that lands after
    /// `.waitingToReconnect` is set but before the backoff timer task first touches the clock
    /// must still wake it (the session reconnects without another advance).
    func testBackoffWakesWhenAnAdvanceLandsBeforeItsTimerTask() async {
        let rig = await SessionRig.make()
        // Marks the supervisor task and the backoff task it starts (task locals are inherited);
        // the transport pump, which runs endOfLink(), is detached and stays unmarked.
        await ManualClock.$rank.withValue(Self.mark) { await rig.startAndWaitReady() }
        XCTAssertEqual(rig.transport.connectCount, 1)
        let backoff = SessionRig.quietConfig.reconnectDelayMs(attempt: 1, random: 0.5)
        let dropAt = rig.clock.nowMs()
        rig.clock.jumpAtFirstTouch(byMs: backoff, rank: Self.mark)
        rig.transport.simulateDrop(reason: "drop")
        let reconnected = await eventually { rig.transport.connectCount >= 2 }
        XCTAssertEqual(rig.clock.nowMs(), dropAt + backoff, "the advance did not land")
        XCTAssertTrue(reconnected,
                      "no reconnect at drop + \(backoff) ms; backoff timer parked at drop + \((rig.clock.nextDeadline ?? dropAt) - dropAt) ms")
        await rig.stop()
    }

    // MARK: Session.armUnansweredExpiry

    /// (c) The unanswered-write expiry: a clock move between the arming turn and the expiry task's
    /// sleep must not delay it; the blocked send goes out at exactly write + expiry.
    func testUnansweredExpiryFiresAtItsDeadlineWhenTheClockMovesBeforeItsTimerTask() async throws {
        let rig = await SessionRig.make()
        rig.node.sendsQueueStatus = false
        await rig.startAndWaitReady()
        await status(rig, free: 1, maxlen: 1)
        _ = try await rig.sendPacket([1], wantAck: false)  // never answered
        let writtenAt = rig.clock.nowMs()
        let expiry = SessionConfig.defaultUnansweredWriteExpiryMs
        await rig.settle()
        let mark = rig.clock.registrations
        // The slot-wait timer and the expiry task both start in the arming turn: each sleep moves
        // the clock first, whichever runs first.
        rig.clock.jumpBeforeEachSleep(count: 2, byMs: delta)
        let blocked = Task { try await rig.sendPacket([2], wantAck: false) }
        let parked = await eventually { rig.clock.registrations >= mark + 2 }
        XCTAssertTrue(parked, "the waiter and the expiry did not park")
        XCTAssertEqual(rig.clock.nowMs(), writtenAt + 2 * delta, "the hooks did not move the clock")
        XCTAssertEqual(rig.sentPackets.count, 1)
        await rig.advance(writtenAt + expiry - rig.clock.nowMs())
        let sent = await eventually { rig.sentPackets.count == 2 }
        XCTAssertTrue(sent, "the expiry did not fire at write + \(expiry) ms; next timer at write + \((rig.clock.nextDeadline ?? writtenAt) - writtenAt) ms")
        if !sent { blocked.cancel() }
        _ = try? await blocked.value
        await rig.stop()
    }

    // MARK: Session queue probe timers

    private let backoffMs: Int64 = 30_000

    private func probeConfig() -> SessionConfig {
        SessionConfig(
            heartbeatIntervalMs: 0, queueWaitTimeoutMs: 3_600_000, queueProbeAfterMs: 15_000,
            queueProbeBackoffMs: [backoffMs])
    }

    /// (d) The probe's answer timer and (e) the queue-probe timer, each armed in a turn that starts
    /// no other timer (the first probe timer starts with the waiter's own, so it is the re-armed one
    /// after the unanswered probe expires that is checked; it is the same timer site).
    func testQueueProbeAndItsAnswerTimerWakeAtTheirDeadlinesWhenTheClockMovesBeforeTheirSleep() async throws {
        let rig = await SessionRig.make(config: probeConfig())
        rig.node.sendsQueueStatus = false
        await rig.startAndWaitReady()
        // Stuck: the last write answered with free 0, nothing unanswered.
        let id = try await rig.sendPacket([0], wantAck: false)
        await status(rig, free: 0, id: id)
        await rig.settle()
        let armedAt = rig.clock.nowMs()
        var mark = rig.clock.registrations
        let waiter = Task { try await rig.sendPacket([1], wantAck: false) }
        let probeDue = armedAt + 15_000
        let firstParked = await rig.clock.waitForSleeper(at: probeDue, after: mark)
        XCTAssertTrue(firstParked, "the first probe timer did not park")
        await rig.settle()

        mark = rig.clock.registrations
        rig.clock.jumpBeforeEachSleep(count: 1, byMs: delta)  // the answer timer
        await rig.advance(probeDue - rig.clock.nowMs())
        let probed = await eventually { Fixtures.heartbeats(in: rig.sentToRadio).count == 1 }
        XCTAssertTrue(probed, "no probe at its due time")
        let answerDue = probeDue + SessionConfig.defaultUnansweredWriteExpiryMs
        let answerParked = await rig.clock.waitForSleeper(at: answerDue, after: mark)
        XCTAssertTrue(answerParked, "answer timer not at probe + expiry; next at probe + \((rig.clock.nextDeadline ?? probeDue) - probeDue) ms")
        XCTAssertEqual(rig.clock.nowMs(), probeDue + delta, "the hook did not move the clock")

        // The unanswered probe expires; the next probe is due one backoff later.
        mark = rig.clock.registrations
        rig.clock.jumpBeforeEachSleep(count: 1, byMs: delta)  // the re-armed probe timer
        await rig.advance(answerDue - rig.clock.nowMs())
        let nextDue = answerDue + backoffMs
        let reparked = await rig.clock.waitForSleeper(at: nextDue, after: mark)
        XCTAssertTrue(reparked, "probe timer not at expiry + backoff; next at expiry + \((rig.clock.nextDeadline ?? answerDue) - answerDue) ms")
        XCTAssertEqual(rig.clock.nowMs(), answerDue + delta, "the hook did not move the clock")
        await rig.advance(nextDue - rig.clock.nowMs())
        let second = await eventually { Fixtures.heartbeats(in: rig.sentToRadio).count == 2 }
        XCTAssertTrue(second, "no second probe at its due time")
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }

    // MARK: DeliveryEngine.sendUntilExpiry

    /// (f) The send-expiry timer of a text whose send is still waiting inside `sender.send`.
    func testSendExpiryTimerRegistersAtTheExpiryWhenTheClockMovesBeforeItsSleep() async throws {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        await h.settle()
        await h.sender.setHold(true)
        let mark = h.clock.registrations
        h.clock.jumpBeforeEachSleep(count: 2, byMs: delta)
        let m = try await h.engine.send(text: "held in send")
        let record = await h.record(m.msgId)
        let sentAtMs = try XCTUnwrap(record?.sentAtMs)
        let expiresAt = sentAtMs + h.config.maxOutboundAgeMs
        let parked = await h.clock.waitForSleeper(at: expiresAt, after: mark)
        XCTAssertTrue(parked, "send-expiry timer not at the expiry; next at +\((h.clock.nextDeadline ?? expiresAt) - expiresAt) ms")
        h.clock.jumpBeforeEachSleep(count: 0, byMs: 0)  // drop a jump left unused
        await h.sender.setHold(false)
        await h.engine.stop()
    }

    // MARK: NodeConfigExecutor

    /// (g) `NodeConfigWatcher.wait`: its timeout ends at the deadline fixed when it was called.
    func testWatcherWaitExpiresAtItsDeadlineWhenTheClockMovesBeforeItsSleep() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let watcher = await NodeConfigWatcher(session: rig.session, clock: rig.clock)
        await rig.settle()
        let start = rig.clock.nowMs()
        let mark = rig.clock.registrations
        rig.clock.jumpBeforeEachSleep(count: 1, byMs: delta)
        let done = NodeConfigDoneFlag()
        let waiting = Task {
            let result = await watcher.wait(timeoutMs: 10_000) { (_: NodeConfigWatcher.Snapshot) -> Bool? in nil }
            done.value = true
            return result
        }
        let parked = await rig.clock.waitForSleeper(at: start + 10_000, after: mark)
        XCTAssertTrue(parked, "watcher timer not at call + 10 s; next at +\((rig.clock.nextDeadline ?? start) - start) ms")
        await rig.advance(start + 10_000 - rig.clock.nowMs())
        let ended = await eventually { done.value }
        XCTAssertTrue(ended, "the wait did not time out at call + 10 s")
        if !ended { waiting.cancel() }
        let result = await waiting.value
        XCTAssertNil(result)
        await rig.stop()
    }

    /// (h) The executor's timer for the end of a timed restart hold.
    func testHoldTimerFiresAtTheHoldsEndWhenTheClockMovesBeforeItsSleep() async throws {
        let rig = await SessionRig.make()
        let executor = NodeConfigExecutor(session: rig.session, clock: rig.clock)
        await rig.startAndWaitReady()
        let stream = SessionCollector(await executor.statusChanges())
        await stream.waitForCount(1)
        await rig.settle()
        let until = rig.clock.nowMs() + 10_000
        let mark = rig.clock.registrations
        rig.clock.jumpBeforeEachSleep(count: 1, byMs: delta)
        await rig.session.holdSends(node: Fixtures.ownNodeNum, untilMs: until)
        let held = await stream.wait { $0.last?.nodeRestarting == true }
        XCTAssertTrue(held)
        let parked = await rig.clock.waitForSleeper(at: until, after: mark)
        XCTAssertTrue(parked, "hold timer not at the hold's end; next at +\((rig.clock.nextDeadline ?? until) - until) ms")
        await rig.advance(until - rig.clock.nowMs())
        let ended = await stream.wait { $0.last?.nodeRestarting == false }
        XCTAssertTrue(ended, "the hold did not end at its time: \(stream.items)")
        await rig.stop()
    }

    // MARK: MeshClock default

    /// A consumer's own clock from before `sleep(untilMs:)` existed still conforms (additive API),
    /// and gets a relative sleep for the rest of the time, or none when the deadline has passed.
    func testALegacyClockGetsTheDefaultSleepUntil() async throws {
        let clock = LegacyClock()
        try await clock.sleep(untilMs: 1_250)
        XCTAssertEqual(clock.slept, [250])
        XCTAssertEqual(clock.nowMs(), 1_250)
        try await clock.sleep(untilMs: 1_250)
        try await clock.sleep(untilMs: 900)
        XCTAssertEqual(clock.slept, [250], "a due or past deadline returns at once")
    }

    /// Exit review M4: the default reads the clock once and compares before subtracting, so the
    /// earliest deadline returns at once instead of overflowing.
    func testALegacyClocksDefaultSleepUntilReturnsAtOnceForTheEarliestDeadline() async throws {
        let clock = LegacyClock()
        try await clock.sleep(untilMs: .min)
        XCTAssertEqual(clock.slept, [])
        XCTAssertEqual(clock.nowMs(), 1_000)
    }

    // MARK: ManualClock

    /// Exit review M3: a sleep that registers nothing (zero or negative, or a deadline already
    /// due) leaves the one-shot hook and jumps for the next real sleep.
    func testASleepThatIsAlreadyDueLeavesTheHooksForTheNextRealSleep() async throws {
        let clock = ManualClock()
        let t0 = clock.nowMs()
        let ran = DeliveryBox(0)
        clock.beforeNextSleep { ran.value += 1 }
        clock.jumpBeforeEachSleep(count: 1, byMs: 500)
        clock.jumpAtFirstTouch(byMs: 200, rank: Self.mark)
        try await ManualClock.$rank.withValue(Self.mark) {
            try await clock.sleep(forMs: 0)
            try await clock.sleep(forMs: -5)
            try await clock.sleep(untilMs: t0)
            try await clock.sleep(untilMs: t0 - 1)
        }
        XCTAssertEqual(ran.value, 0, "a due sleep used up the beforeNextSleep hook")
        XCTAssertEqual(clock.nowMs(), t0, "a due sleep used up a jump")
        XCTAssertEqual(clock.registrations, 0)

        let sleeper = Task { try await ManualClock.$rank.withValue(Self.mark) { try await clock.sleep(forMs: 1_000) } }
        let parked = await clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        XCTAssertEqual(ran.value, 1, "the next real sleep did not run the hook")
        XCTAssertEqual(clock.nextDeadline, t0 + 200 + 500 + 1_000, "the next real sleep did not take both jumps")
        await clock.advance(byMs: clock.nextDeadline! - clock.nowMs())
        try await sleeper.value
    }

    // MARK: Helpers

    private let delta: Int64 = 1_000

    /// Delivers one QueueStatus and waits until the session has emitted it.
    private func status(_ rig: SessionRig, free: UInt32, maxlen: UInt32 = 16, id: UInt32 = 0) async {
        let before = rig.events.queueStatuses.count
        rig.emit([.fromRadio(Fixtures.queueStatus(res: 0, free: free, maxlen: maxlen, meshPacketId: id))])
        let ok = await eventually { rig.events.queueStatuses.count > before }
        XCTAssertTrue(ok, "queue status not handled")
    }
}


/// A conformer written before `sleep(untilMs:)` existed: only the two original requirements.
private final class LegacyClock: MeshClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64 = 1_000
    private var sleeps: [Int64] = []

    var slept: [Int64] { lock.withLock { sleeps } }
    func nowMs() -> Int64 { lock.withLock { now } }
    func sleep(forMs ms: Int64) async throws {
        lock.withLock {
            sleeps.append(ms)
            now += ms
        }
    }
}
