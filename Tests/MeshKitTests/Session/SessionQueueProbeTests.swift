import Foundation
import MeshProto
import XCTest
@testable import MeshKit

// Brief 4c-B (finding B1): the slot reserve and the stale-zero probe. Every rig here has a
// silent node: each QueueStatus is delivered by hand, and a heartbeat gets no answer.

/// Set once when a task ends (a test asserting that a wait has NOT ended yet).
private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func set() { lock.withLock { done = true } }
    var isSet: Bool { lock.withLock { done } }
}

private func queueRig(config: SessionConfig) async -> SessionRig {
    let rig = await SessionRig.make(config: config)
    rig.node.sendsQueueStatus = false
    await rig.startAndWaitReady()
    return rig
}

/// Delivers one QueueStatus and waits until the session has emitted it.
private func status(
    _ rig: SessionRig, free: UInt32, maxlen: UInt32 = 16, id: UInt32 = 0, res: Int32 = 0,
    file: StaticString = #filePath, line: UInt = #line
) async {
    let before = rig.events.queueStatuses.count
    rig.emit([.fromRadio(Fixtures.queueStatus(res: res, free: free, maxlen: maxlen, meshPacketId: id))])
    let ok = await eventually { rig.events.queueStatuses.count > before }
    XCTAssertTrue(ok, "queue status not handled", file: file, line: line)
}

private func send(_ rig: SessionRig, _ byte: UInt8, reserve: Int = 0) -> Task<UInt32, Error> {
    Task { try await rig.session.send(OutgoingPacket(payload: Data([byte]), slotReserve: reserve)) }
}

private func written(_ rig: SessionRig) -> [UInt8] {
    rig.sentPackets.map { packet in
        guard case .decoded(let data)? = packet.payloadVariant else { return 0 }
        return data.payload.first ?? 0
    }
}

private func probes(_ rig: SessionRig) -> Int { Fixtures.heartbeats(in: rig.sentToRadio).count }

/// Waits until at least `new` clock sleeps were registered since `mark` and exactly `parked`
/// tasks are parked: a timer armed by the session has its deadline fixed before time moves on.
private func waitClock(
    _ rig: SessionRig, after mark: Int, new: Int, parked: Int, file: StaticString = #filePath, line: UInt = #line
) async {
    let ok = await eventually { rig.clock.registrations >= mark + new && rig.clock.sleeperCount == parked }
    XCTAssertTrue(
        ok, "clock: \(rig.clock.registrations - mark) new sleeps, \(rig.clock.sleeperCount) parked",
        file: file, line: line)
}

private func waitProbes(_ rig: SessionRig, _ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
    let ok = await eventually { probes(rig) >= count }
    await rig.settle()
    XCTAssertTrue(ok, "probes: \(probes(rig)), expected \(count)", file: file, line: line)
    XCTAssertEqual(probes(rig), count, "probes", file: file, line: line)
}

private func assertNotReady(_ task: Task<UInt32, Error>, file: StaticString = #filePath, line: UInt = #line) async {
    switch await task.result {
    case .success: XCTFail("expected notReady", file: file, line: line)
    case .failure(let error): XCTAssertEqual(error as? PacketSendError, .notReady, file: file, line: line)
    }
}

// MARK: Slot reserve

final class SessionSlotReserveTests: XCTestCase {
    func testDefaultsKeepTodaysRule() {
        XCTAssertEqual(OutgoingPacket(payload: Data()).slotReserve, 0)
        // Review 1 (R1-5): a ping is tracked traffic too, so it leaves the last slots to receipts.
        XCTAssertEqual(OutgoingPacket.positionRequest(to: 1).slotReserve, OutgoingPacket.defaultTrackedSlotReserve)
        XCTAssertEqual(OutgoingPacket.defaultTrackedSlotReserve, 4)
        let config = SessionConfig()
        XCTAssertEqual(config.queueProbeAfterMs, 15_000)
        XCTAssertEqual(SessionConfig.defaultQueueProbeAfterMs, 15_000)
        XCTAssertEqual(config.queueProbeBackoffMs, [30_000, 60_000])
        XCTAssertEqual(SessionConfig.defaultQueueProbeBackoffMs, [30_000, 60_000])
    }

    func testReceiptPassesAWaitingTextBelowItsReserve() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        await status(rig, free: 3)
        let text = send(rig, 0x71, reserve: 4)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.settle()
        XCTAssertEqual(written(rig), [])

        let receipt = try await rig.session.send(OutgoingPacket(payload: Data([0x52]), slotReserve: 0))
        await rig.settle()
        XCTAssertEqual(written(rig), [0x52], "the receipt writes, the text keeps waiting")

        await status(rig, free: 5, id: receipt)  // 5 > 4: the text may go now
        _ = try await text.value
        XCTAssertEqual(written(rig), [0x52, 0x71])
        await rig.stop()
    }

    func testReserveIsCappedAtAQuarterOfTheNodesQueueLength() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        await status(rig, free: 2, maxlen: 4)  // cap 4 / 4 = 1: 2 > 1, so a reserve-4 text may go
        let firstTask = send(rig, 0x71, reserve: 4)
        let wrote = await eventually { written(rig) == [0x71] }
        XCTAssertTrue(wrote, "a short queue must not block tracked sends for good")
        guard wrote else {  // fail, not hang: stopping ends the wait
            await rig.stop()
            _ = await firstTask.result
            return
        }
        let first = try await firstTask.value

        // Answers the text's write by id: an unprompted status would still count it as in flight
        // (free 1 - 1 = 0) and leave no slot even for the receipt.
        await status(rig, free: 1, maxlen: 4, id: first)  // 1 > 1 fails: the last slot stays for receipts
        let text = send(rig, 0x72, reserve: 4)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.settle()
        XCTAssertEqual(written(rig), [0x71])
        let receipt = try await rig.session.send(OutgoingPacket(payload: Data([0x52]), slotReserve: 0))
        await rig.settle()
        XCTAssertEqual(written(rig), [0x71, 0x52])

        await status(rig, free: 2, maxlen: 4, id: receipt)
        _ = try await text.value
        XCTAssertEqual(written(rig), [0x71, 0x52, 0x72])
        await rig.stop()
    }

    func testRisingFreeWakesEveryEligibleWaiterInFifoOrderAndNoOther() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        await status(rig, free: 0)
        let t1 = send(rig, 0x01, reserve: 4)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        let r1 = send(rig, 0x02)
        await sessionAssertTrue(await rig.clock.waitForSleepers(2))
        let t2 = send(rig, 0x03, reserve: 4)
        await sessionAssertTrue(await rig.clock.waitForSleepers(3))
        let r2 = send(rig, 0x04)
        await sessionAssertTrue(await rig.clock.waitForSleepers(4))

        // 6 > 4 for t1 (5 left), 5 > 0 for r1 (4 left), 4 > 4 fails for t2, 4 > 0 for r2.
        await status(rig, free: 6)
        _ = try await t1.value
        _ = try await r1.value
        let lastReceipt = try await r2.value
        await rig.settle()
        XCTAssertEqual(written(rig), [0x01, 0x02, 0x04])
        XCTAssertEqual(rig.clock.sleeperCount, 1, "t2 is still waiting, with its timer")

        await status(rig, free: 5, id: lastReceipt)
        _ = try await t2.value
        XCTAssertEqual(written(rig), [0x01, 0x02, 0x04, 0x03])
        await rig.stop()
    }

    func testSameReserveWaitersStayFifo() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        await status(rig, free: 0)
        var texts: [Task<UInt32, Error>] = []
        for byte in UInt8(1)...3 {
            texts.append(send(rig, byte, reserve: 4))
            await sessionAssertTrue(await rig.clock.waitForSleepers(Int(byte)))
        }
        await status(rig, free: 6)  // room for two texts with a reserve of 4
        _ = try await texts[0].value
        let second = try await texts[1].value
        await rig.settle()
        XCTAssertEqual(written(rig), [1, 2])

        await status(rig, free: 5, id: second)
        _ = try await texts[2].value
        XCTAssertEqual(written(rig), [1, 2, 3])
        await rig.stop()
    }

    func testTextWritesAsSoonAsFreeReachesFiveWhileReceiptsKeepFlowing() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        await status(rig, free: 4)
        let text = send(rig, 0x71, reserve: 4)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))

        let r1 = try await rig.session.send(OutgoingPacket(payload: Data([0x01])))
        await status(rig, free: 4, id: r1)
        await rig.settle()
        XCTAssertEqual(written(rig), [0x01])

        let r2 = try await rig.session.send(OutgoingPacket(payload: Data([0x02])))
        await status(rig, free: 5, id: r2)  // the text is first in line for the fifth slot
        _ = try await text.value
        _ = try await rig.session.send(OutgoingPacket(payload: Data([0x03])))
        XCTAssertEqual(written(rig), [0x01, 0x02, 0x71, 0x03])
        XCTAssertEqual(rig.clock.nowMs(), ManualClock().nowMs(), "no time passed: well inside queueWaitTimeoutMs")
        await rig.stop()
    }

    func testTextAtFreeStuckOnItsReserveTimesOutAsToday() async throws {
        let rig = await queueRig(config: SessionConfig(heartbeatIntervalMs: 0))  // probes on, at their defaults
        await status(rig, free: 4)
        let done = DoneFlag()
        let text = Task {
            defer { done.set() }
            return try await rig.session.send(OutgoingPacket(payload: Data([0x71]), slotReserve: 4))
        }
        await sessionAssertTrue(await rig.clock.waitForSleepers(2))  // its timeout and the probe timer
        let receipt = try await rig.session.send(OutgoingPacket(payload: Data([0x52])))
        var mark = rig.clock.registrations
        await status(rig, free: 4, id: receipt)
        await waitClock(rig, after: mark, new: 1, parked: 2)

        mark = rig.clock.registrations
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 2)
        mark = rig.clock.registrations
        await status(rig, free: 4)  // the probe's answer: still at the reserve
        await waitClock(rig, after: mark, new: 1, parked: 2)

        await rig.advance(14_999)
        await rig.settle()
        XCTAssertFalse(done.isSet)
        await rig.advance(1)
        switch await text.result {
        case .success: XCTFail("expected a timeout")
        case .failure(let error): XCTAssertEqual(error as? PacketSendError, .transportFailed("node queue full"))
        }
        XCTAssertEqual(written(rig), [0x52])
        await rig.advance(5_000)  // 35 s
        await rig.settle()
        XCTAssertEqual(probes(rig), 1, "no waiter left: no probe")

        // Review 1 (P4-12): the sender queues it again and the stall goes on, so its backoff does
        // too: the next probe is 30 s after the first one's answer (45 s), where until review 1 the
        // emptied line restarted it at 15 s (50 s).
        mark = rig.clock.registrations
        let again = Task { try await rig.session.send(OutgoingPacket(payload: Data([0x71]), slotReserve: 4)) }
        await waitClock(rig, after: mark, new: 2, parked: 2)  // its timeout and the probe timer
        await rig.advance(9_999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        await rig.advance(1)
        await waitProbes(rig, 2)
        again.cancel()
        _ = try? await again.value
        await rig.stop()
    }

    func testCancelledReserveWaiterLeavesTheLine() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        await status(rig, free: 3)
        let text = send(rig, 0x71, reserve: 4)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        text.cancel()
        switch await text.result {
        case .success: XCTFail("expected cancellation")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
        await status(rig, free: 10)
        await rig.settle()
        XCTAssertEqual(written(rig), [])
        _ = try await rig.session.send(OutgoingPacket(payload: Data([0x52]), slotReserve: 4))
        XCTAssertEqual(written(rig), [0x52])
        await rig.stop()
    }

    func testUnknownFreeSlotsIgnoreTheReserve() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        for i in 0..<5 {
            _ = try await rig.session.send(OutgoingPacket(payload: Data([UInt8(i)]), slotReserve: 4))
        }
        XCTAssertEqual(written(rig), [0, 1, 2, 3, 4])
        await rig.stop()
    }

    func testManyConcurrentMixedReserveSendsAllFinish() async throws {
        let rig = await SessionRig.make()
        rig.node.queueFree = 5
        rig.node.queueMaxLen = 5
        await rig.startAndWaitReady()
        await status(rig, free: 5, maxlen: 5)
        let ids = try await withThrowingTaskGroup(of: UInt32.self) { group in
            for i in 0..<40 {
                group.addTask {
                    try await rig.session.send(
                        OutgoingPacket(payload: Data([UInt8(i)]), slotReserve: i.isMultiple(of: 2) ? 4 : 0))
                }
            }
            var all: [UInt32] = []
            for try await id in group { all.append(id) }
            return all
        }
        XCTAssertEqual(Set(ids).count, 40)
        XCTAssertEqual(rig.sentPackets.count, 40)
        await rig.stop()
    }
}

// MARK: Stale-zero probe

final class SessionQueueProbeTests: XCTestCase {
    private func probeConfig(
        probeAfterMs: Int64? = 15_000, backoffMs: [Int64] = SessionConfig.defaultQueueProbeBackoffMs,
        expiryMs: Int64 = SessionConfig.defaultUnansweredWriteExpiryMs, heartbeatMs: Int64 = 0
    ) -> SessionConfig {
        SessionConfig(
            heartbeatIntervalMs: heartbeatMs, queueWaitTimeoutMs: 3_600_000, unansweredWriteExpiryMs: expiryMs,
            queueProbeAfterMs: probeAfterMs, queueProbeBackoffMs: backoffMs)
    }

    /// The last write answered with `free 0`: nothing unanswered, nothing free.
    private func makeStuck(_ rig: SessionRig, byte: UInt8 = 0) async throws {
        let id = try await rig.session.send(OutgoingPacket(payload: Data([byte])))
        await status(rig, free: 0, id: id)
    }

    /// A waiter, parked with its timer, plus the probe timer when it is the first one.
    private func park(_ rig: SessionRig, _ byte: UInt8, reserve: Int = 0, new: Int, parked: Int) async -> Task<UInt32, Error> {
        let mark = rig.clock.registrations
        let task = send(rig, byte, reserve: reserve)
        await waitClock(rig, after: mark, new: new, parked: parked)
        return task
    }

    func testOneProbeAfterFifteenSecondsThenFreeReleasesEveryWaiterInOrder() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let w1 = await park(rig, 1, new: 2, parked: 2)
        let w2 = await park(rig, 2, new: 1, parked: 3)
        let w3 = await park(rig, 3, new: 1, parked: 4)

        await rig.advance(14_999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 0)
        let mark = rig.clock.registrations
        await rig.advance(1)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 4)  // the probe's answer timer
        XCTAssertTrue(rig.events.hasLog(containing: "queue probe"))
        let nonce = try XCTUnwrap(Fixtures.heartbeats(in: rig.sentToRadio).first?.nonce)
        XCTAssertGreaterThan(nonce, 1, "nonce 1 broadcasts NodeInfo")
        XCTAssertEqual(rig.sentPackets.count, 1, "the probe is not a packet")

        await status(rig, free: 15)  // the answer: id 0, a drained queue
        for task in [w1, w2, w3] { _ = try await task.value }
        XCTAssertEqual(written(rig), [0, 1, 2, 3])
        await rig.advance(200_000)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        await rig.stop()
    }

    func testProbeBacksOffThirtyThenSixtySeconds() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let waiter = await park(rig, 1, new: 2, parked: 2)
        var mark = rig.clock.registrations
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 2)

        for (count, delay) in [(2, Int64(30_000)), (3, 60_000), (4, 60_000)] {
            mark = rig.clock.registrations
            await status(rig, free: 0)  // answered, still full
            await waitClock(rig, after: mark, new: 1, parked: 2)
            await rig.advance(delay - 1)
            await rig.settle()
            XCTAssertEqual(probes(rig), count - 1, "not before \(delay) ms")
            mark = rig.clock.registrations
            await rig.advance(1)
            await waitProbes(rig, count)
            await waitClock(rig, after: mark, new: 1, parked: 2)
        }
        XCTAssertEqual(written(rig), [0])
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }

    func testUnansweredProbeExpiresBeforeTheNextOne() async throws {
        let rig = await queueRig(config: probeConfig(probeAfterMs: 1_000, backoffMs: [1_000]))
        try await makeStuck(rig)
        let waiter = await park(rig, 1, new: 2, parked: 2)
        var mark = rig.clock.registrations
        await rig.advance(1_000)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 2)
        // A new waiter re-checks the probe while the first one awaits its answer: no timer for it.
        let late = await park(rig, 2, new: 1, parked: 3)

        await rig.advance(4_999)  // the backoff alone would have probed again at +1 s
        await rig.settle()
        XCTAssertEqual(probes(rig), 1, "never two probes unanswered")
        late.cancel()
        _ = try? await late.value
        await sessionAssertTrue(await eventually { rig.clock.sleeperCount == 2 })
        mark = rig.clock.registrations
        await rig.advance(1)  // the probe expires like any unanswered write
        await waitClock(rig, after: mark, new: 1, parked: 2)
        XCTAssertEqual(probes(rig), 1)
        await rig.advance(999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        await rig.advance(1)
        await waitProbes(rig, 2)
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }

    func testUnpromptedStatusWakesWaitersAtOnceWithoutAProbe() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let w1 = await park(rig, 1, new: 2, parked: 2)
        await status(rig, free: 3)  // id 0: the firmware's own push when free leaves 0
        let first = try await w1.value

        await status(rig, free: 0, id: first)
        let w2 = await park(rig, 2, new: 2, parked: 2)
        await status(rig, free: 2, id: 0xDEAD)  // an id we never wrote
        _ = try await w2.value
        XCTAssertEqual(written(rig), [0, 1, 2])
        XCTAssertEqual(probes(rig), 0)
        await rig.stop()
    }

    func testProbesWhileFreeIsAtOrBelowEveryWaitersReserve() async throws {
        let rig = await queueRig(config: probeConfig())
        await status(rig, free: 2)
        let text = await park(rig, 0x71, reserve: 4, new: 2, parked: 2)
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await status(rig, free: 6)
        _ = try await text.value
        XCTAssertEqual(written(rig), [0x71])
        await rig.stop()
    }

    func testNoProbeWhileAWriteIsUnanswered() async throws {
        let rig = await queueRig(config: probeConfig(expiryMs: 100_000))
        await status(rig, free: 1)
        let a = try await rig.session.send(OutgoingPacket(payload: Data([1])))
        // Its timer and the unanswered-write expiry; no probe timer while `a` is unanswered.
        let waiter = await park(rig, 2, new: 2, parked: 2)
        await rig.advance(60_000)
        await rig.settle()
        XCTAssertEqual(probes(rig), 0)

        let mark = rig.clock.registrations
        await status(rig, free: 0, id: a)  // answered: the stale-zero clock starts now
        await waitClock(rig, after: mark, new: 1, parked: 2)
        await rig.advance(14_999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 0)
        await rig.advance(1)
        await waitProbes(rig, 1)
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }

    func testNilDisablesTheProbe() async throws {
        let rig = await queueRig(config: probeConfig(probeAfterMs: nil))
        try await makeStuck(rig)
        let waiter = await park(rig, 1, new: 1, parked: 1)  // only its own timer
        await rig.advance(600_000)
        await rig.settle()
        XCTAssertEqual(probes(rig), 0)
        XCTAssertEqual(rig.clock.sleeperCount, 1)
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }

    func testCancellingTheLastWaiterStopsTheProbe() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let waiter = await park(rig, 1, new: 2, parked: 2)
        waiter.cancel()
        _ = try? await waiter.value
        await sessionAssertTrue(await eventually { rig.clock.sleeperCount == 0 }, "the probe timer is gone too")
        await rig.advance(60_000)
        await rig.settle()
        XCTAssertEqual(probes(rig), 0)
        await rig.stop()
    }

    func testStopEndsProbing() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let waiter = await park(rig, 1, new: 2, parked: 2)
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await rig.stop()
        await assertNotReady(waiter)
        await sessionAssertTrue(await eventually { rig.clock.sleeperCount == 0 })
        await rig.advance(200_000)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
    }

    func testLinkDownEndsProbingAndTheNextLinkStartsFromScratch() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let w1 = await park(rig, 1, new: 2, parked: 2)
        var mark = rig.clock.registrations
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 2)
        mark = rig.clock.registrations
        await status(rig, free: 0)  // the next probe would be 30 s out
        await waitClock(rig, after: mark, new: 1, parked: 2)

        rig.emit(rig.node.restart(.dropLink))
        await assertNotReady(w1)
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await eventually { rig.clock.sleeperCount == 1 }, "only the reconnect backoff")
        await rig.advance(1_000)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()
        await rig.advance(60_000)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1, "no waiter on the new link")

        try await makeStuck(rig, byte: 9)
        let w2 = await park(rig, 2, new: 2, parked: 2)
        await rig.advance(14_999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        await rig.advance(1)  // 15 s again, not the 30 s step of the old link
        await waitProbes(rig, 2)
        w2.cancel()
        _ = try? await w2.value
        await rig.stop()
    }

    func testNewHandshakeEndsProbingAndRestartsFromScratch() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let w1 = await park(rig, 1, new: 2, parked: 2)
        await rig.advance(15_000)
        await waitProbes(rig, 1)

        rig.emit(rig.node.restart(.inPlace))
        await assertNotReady(w1)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()
        await sessionAssertTrue(await eventually { rig.clock.sleeperCount == 0 }, "no probe timer left")
        await rig.advance(60_000)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)

        try await makeStuck(rig, byte: 9)
        let w2 = await park(rig, 2, new: 2, parked: 2)
        await rig.advance(14_999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        await rig.advance(1)
        await waitProbes(rig, 2)
        w2.cancel()
        _ = try? await w2.value
        await rig.stop()
    }

    /// Review 1 (P4-12): with the default 30 s wait for a slot, a long stall empties the line about
    /// every 35 s (each waiter times out and its sender queues again 5 s later). That must not
    /// restart the backoff: the probes still come 15 s, +30 s, +60 s, +60 s into the stall.
    func testALongStallWithWaitersTimingOutStillBacksOffToSixtySeconds() async throws {
        let rig = await queueRig(config: SessionConfig(heartbeatIntervalMs: 0, queueProbeAfterMs: 15_000))
        let start = rig.clock.nowMs()
        func at(_ seconds: Int64) -> Int64 { start + seconds * 1_000 - rig.clock.nowMs() }
        func timesOut(_ task: Task<UInt32, Error>, file: StaticString = #filePath, line: UInt = #line) async {
            switch await task.result {
            case .success: XCTFail("expected a timeout", file: file, line: line)
            case .failure(let error):
                XCTAssertEqual(error as? PacketSendError, .transportFailed("node queue full"), file: file, line: line)
            }
        }
        try await makeStuck(rig)
        var waiter = await park(rig, 1, new: 2, parked: 2)  // its 30 s and the 15 s probe timer
        var mark = rig.clock.registrations
        await rig.advance(at(15))
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 2)
        mark = rig.clock.registrations
        await status(rig, free: 0)  // still full: the next probe is due at 45 s
        await waitClock(rig, after: mark, new: 1, parked: 2)

        await rig.advance(at(30))
        await timesOut(waiter)
        await rig.advance(at(35))
        waiter = await park(rig, 2, new: 2, parked: 2)  // re-queued: the probe timer resumes for 45 s
        await rig.advance(at(45) - 1)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        mark = rig.clock.registrations
        await rig.advance(1)
        await waitProbes(rig, 2)
        await waitClock(rig, after: mark, new: 1, parked: 2)
        mark = rig.clock.registrations
        await status(rig, free: 0)  // next at 105 s
        await waitClock(rig, after: mark, new: 1, parked: 2)

        await rig.advance(at(65))
        await timesOut(waiter)
        await rig.advance(at(70))
        waiter = await park(rig, 3, new: 2, parked: 2)
        await rig.advance(at(100))
        await timesOut(waiter)
        await rig.settle()
        XCTAssertEqual(probes(rig), 2, "nobody waits: no probe")
        await rig.advance(at(105))
        waiter = await park(rig, 4, new: 2, parked: 2)  // the probe is due: written at once, then its answer timer
        await waitProbes(rig, 3)
        mark = rig.clock.registrations
        await status(rig, free: 0)  // next at 165 s
        await waitClock(rig, after: mark, new: 1, parked: 2)

        await rig.advance(at(135))
        await timesOut(waiter)
        await rig.advance(at(140))
        waiter = await park(rig, 5, new: 2, parked: 2)
        await rig.advance(at(165) - 1)
        await rig.settle()
        XCTAssertEqual(probes(rig), 3)
        await rig.advance(1)
        await waitProbes(rig, 4)
        XCTAssertEqual(written(rig), [0], "only the write that filled the queue")
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }

    /// The backoff starts over once the stall ends: a waiter got room and was written.
    func testTheBackoffStartsOverOnceAWaiterIsWritten() async throws {
        let rig = await queueRig(config: probeConfig())
        try await makeStuck(rig)
        let w1 = await park(rig, 1, new: 2, parked: 2)
        let mark = rig.clock.registrations
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 2)
        await status(rig, free: 1)  // the probe's answer: room for the waiter
        let first = try await w1.value
        await status(rig, free: 0, id: first)  // full again
        let w2 = await park(rig, 2, new: 2, parked: 2)
        await rig.advance(14_999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        await rig.advance(1)  // 15 s again, not the 30 s step
        await waitProbes(rig, 2)
        w2.cancel()
        _ = try? await w2.value
        await rig.stop()
    }

    /// The backoff also starts over when a QueueStatus shows room above every waiter's reserve
    /// while nobody waits (the stall ended between two waiters).
    func testTheBackoffStartsOverWhenAStatusShowsTheStallEndedWhileNobodyWaits() async throws {
        let rig = await queueRig(config: SessionConfig(heartbeatIntervalMs: 0, queueProbeAfterMs: 15_000))
        await status(rig, free: 2)
        let text = await park(rig, 0x71, reserve: 4, new: 2, parked: 2)
        var mark = rig.clock.registrations
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 2)
        mark = rig.clock.registrations
        await status(rig, free: 2)  // still at the reserve: the next probe is due 30 s later
        await waitClock(rig, after: mark, new: 1, parked: 2)
        await rig.advance(15_000)
        switch await text.result {
        case .success: XCTFail("expected a timeout")
        case .failure(let error): XCTAssertEqual(error as? PacketSendError, .transportFailed("node queue full"))
        }
        await status(rig, free: 6)  // above the text's reserve of 4: the stall is over
        await status(rig, free: 2)  // and back
        await rig.advance(5_000)  // 35 s: the old spell's next probe would be due at 45 s
        let again = await park(rig, 0x72, reserve: 4, new: 2, parked: 2)
        await rig.advance(14_999)
        await rig.settle()
        XCTAssertEqual(probes(rig), 1)
        await rig.advance(1)  // 15 s after the new waiter: a new spell
        await waitProbes(rig, 2)
        again.cancel()
        _ = try? await again.value
        await rig.stop()
    }

    /// A periodic heartbeat due while the queue looks stuck is written as the probe: it takes the
    /// next backoff step, and the probe timer restarts from it.
    func testPeriodicHeartbeatStandsInForAProbe() async throws {
        let rig = await queueRig(config: probeConfig(heartbeatMs: 40_000))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))  // the heartbeat loop
        try await makeStuck(rig)
        let waiter = await park(rig, 1, new: 2, parked: 3)
        var mark = rig.clock.registrations
        await rig.advance(15_000)
        await waitProbes(rig, 1)
        await waitClock(rig, after: mark, new: 1, parked: 3)
        mark = rig.clock.registrations
        await status(rig, free: 0)  // next probe due at 45 s
        await waitClock(rig, after: mark, new: 1, parked: 3)

        mark = rig.clock.registrations
        await rig.advance(25_000)  // 40 s: the periodic heartbeat
        await waitProbes(rig, 2)
        await waitClock(rig, after: mark, new: 2, parked: 3)  // its answer timer, the next heartbeat
        XCTAssertEqual(rig.events.logs.filter { $0.contains("queue probe") }.count, 2)
        mark = rig.clock.registrations
        await status(rig, free: 0)  // next probe 60 s after the stand-in
        await waitClock(rig, after: mark, new: 1, parked: 3)

        await rig.advance(5_000)  // 45 s: the old probe time passes quietly
        await rig.settle()
        XCTAssertEqual(probes(rig), 2)
        let nonces = Fixtures.heartbeats(in: rig.sentToRadio).map(\.nonce)
        XCTAssertEqual(Set(nonces).count, nonces.count, "every heartbeat differs from the previous one")
        XCTAssertTrue(nonces.allSatisfy { $0 > 1 })
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }
}

// MARK: Brief 4c-C, items 7 and 8

final class SessionPriorityAndWakeTests: XCTestCase {
    func testPriorityNilKeepsTheWantAckMappingAndASetOneIsWritten() async throws {
        let rig = await SessionRig.make()
        await rig.startAndWaitReady()
        let packets: [(OutgoingPacket, MeshPacket.Priority)] = [
            (OutgoingPacket(payload: Data([1]), wantAck: false), .default),
            (OutgoingPacket(payload: Data([2]), wantAck: true), .reliable),
            (OutgoingPacket(payload: Data([3]), wantAck: true, priority: .default), .default),
            (OutgoingPacket(payload: Data([4]), wantAck: false, priority: .reliable), .reliable),
            (OutgoingPacket(payload: Data([5]), wantAck: false, priority: .high), .high),
        ]
        for (packet, _) in packets { _ = try await rig.session.send(packet) }
        XCTAssertEqual(rig.sentPackets.map(\.priority), packets.map(\.1))
        XCTAssertEqual(rig.sentPackets.map(\.wantAck), packets.map(\.0.wantAck), "want_ack is not changed by a priority")
        await rig.stop()
    }

    /// A completed handshake makes the free count unknown, so every waiter may go: it must be woken
    /// then, not left until the next QueueStatus or its 30 s timeout.
    func testACompletedRefreshWakesASlotWaiter() async throws {
        let rig = await queueRig(config: SessionRig.quietConfig)
        await status(rig, free: 0)
        let waiter = send(rig, 0x31)
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))  // its 30 s timer
        await rig.settle()
        XCTAssertEqual(written(rig), [])
        try await rig.session.refreshConfig()
        let handshook = await rig.events.waitForHandshakeCompletes(2)
        XCTAssertTrue(handshook)
        await rig.waitReady()
        let woke = await eventually { written(rig) == [0x31] }
        XCTAssertTrue(woke, "the waiter is still parked after the handshake")
        if !woke { waiter.cancel() }
        _ = try? await waiter.value
        await rig.stop()
    }

    func testAProbeProducesTheQueueProbeNote() async throws {
        let config = SessionConfig(
            heartbeatIntervalMs: 0, queueWaitTimeoutMs: 3_600_000,
            unansweredWriteExpiryMs: SessionConfig.defaultUnansweredWriteExpiryMs, queueProbeAfterMs: 15_000)
        let rig = await queueRig(config: config)
        let id = try await rig.session.send(OutgoingPacket(payload: Data([0])))
        await status(rig, free: 0, id: id)
        let waiter = send(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(2))  // the waiter's timer and the probe's
        @Sendable func probeNotes() -> Int {
            rig.events.items.filter { if case .note(let note) = $0 { return note.code == .queueProbe } else { return false } }.count
        }
        XCTAssertEqual(probeNotes(), 0)
        await rig.advance(15_000)
        let noted = await eventually { probeNotes() == 1 }
        XCTAssertTrue(noted)
        XCTAssertEqual(DiagnosticKind.sessionNote(code: .queueProbe, node: nil, error: nil).level, .info)
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }

    /// Review 1 (R1-7): a probe that could not be written logs `heartbeat_failed` only, never
    /// `queue_probe` as well.
    func testAFailedProbeWriteEmitsNoQueueProbeNote() async throws {
        let config = SessionConfig(heartbeatIntervalMs: 0, queueWaitTimeoutMs: 3_600_000, queueProbeAfterMs: 15_000)
        let rig = await queueRig(config: config)
        let id = try await rig.session.send(OutgoingPacket(payload: Data([0])))
        await status(rig, free: 0, id: id)
        let waiter = send(rig, 1)
        await sessionAssertTrue(await rig.clock.waitForSleepers(2))  // the waiter's timer and the probe's
        @Sendable func notes(_ code: SessionNote.Code) -> Int {
            rig.events.items.filter { if case .note(let note) = $0 { return note.code == code } else { return false } }.count
        }
        rig.transport.writeError = "radio gone"
        await rig.advance(15_000)
        let failed = await eventually { notes(.heartbeatFailed) == 1 }
        XCTAssertTrue(failed)
        await rig.settle()
        XCTAssertEqual(notes(.queueProbe), 0)
        XCTAssertFalse(rig.events.hasLog(containing: "queue probe at free"))
        XCTAssertTrue(rig.events.hasLog(containing: "queue probe failed"))
        rig.transport.writeError = nil
        waiter.cancel()
        _ = try? await waiter.value
        await rig.stop()
    }
}
