import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// The node's QueueStatus `free` does not count writes sent after the packet it
/// answers, so the Session must not take it at face value while writes are unanswered.
final class SessionQueueRaceTests: XCTestCase {
    /// A rig whose node stays silent: every QueueStatus is delivered by hand.
    private func manualRig(config: SessionConfig = SessionRig.quietConfig) async -> SessionRig {
        let rig = await SessionRig.make(config: config)
        rig.node.sendsQueueStatus = false
        await rig.startAndWaitReady()
        return rig
    }

    /// Delivers one QueueStatus and waits until the session has handled it.
    private func status(
        _ rig: SessionRig, free: UInt32, maxlen: UInt32 = 16, id: UInt32 = 0, res: Int32 = 0
    ) async {
        let before = rig.events.queueStatuses.count
        rig.emit([.fromRadio(Fixtures.queueStatus(res: res, free: free, maxlen: maxlen, meshPacketId: id))])
        let ok = await eventually { rig.events.queueStatuses.count > before }
        XCTAssertTrue(ok, "queue status not handled")
    }

    private func send(_ rig: SessionRig, _ byte: UInt8) -> Task<UInt32, Error> {
        Task { try await rig.sendPacket([byte], wantAck: false) }
    }

    /// A write that must not go out yet: parked, and nothing new on the wire.
    private func assertBlocked(_ rig: SessionRig, writes: Int, file: StaticString = #filePath, line: UInt = #line) async {
        await sessionAssertTrue(await rig.clock.waitForSleepers(1), file: file, line: line)
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, writes, file: file, line: line)
    }

    // MARK: The race

    func testStaleStatusDoesNotRefundASlotTakenByAnInFlightWrite() async throws {
        let rig = await manualRig()
        let a = try await rig.sendPacket([1], wantAck: false)
        let b = try await rig.sendPacket([2], wantAck: false)
        // A's status: one of two slots was free when A arrived. B is already on the wire.
        await status(rig, free: 1, maxlen: 2, id: a)

        let third = send(rig, 3)
        await assertBlocked(rig, writes: 2)

        await status(rig, free: 0, maxlen: 2, id: b)  // B's own answer agrees: full
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 2)

        await status(rig, free: 1, maxlen: 2)  // a slot drained
        _ = try await third.value
        XCTAssertEqual(rig.sentPackets.count, 3)
        await rig.stop()
    }

    func testStatusForTheLatestWriteIsTakenAsIs() async throws {
        let rig = await manualRig()
        _ = try await rig.sendPacket([1], wantAck: false)
        let b = try await rig.sendPacket([2], wantAck: false)
        await status(rig, free: 3, maxlen: 4, id: b)  // nothing was sent after B
        _ = try await rig.sendPacket([3], wantAck: false)
        _ = try await rig.sendPacket([4], wantAck: false)
        _ = try await rig.sendPacket([5], wantAck: false)
        let blocked = send(rig, 6)
        await assertBlocked(rig, writes: 5)
        blocked.cancel()
        _ = try? await blocked.value
        await rig.stop()
    }

    func testRejectedWriteIsAnsweredToo() async throws {
        let rig = await manualRig()
        let a = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)
        await status(rig, free: 0, maxlen: 2, id: a, res: 1)  // refused, and B behind it
        let third = send(rig, 3)
        await assertBlocked(rig, writes: 2)
        await status(rig, free: 2, maxlen: 2)
        _ = try await third.value
        await rig.stop()
    }

    func testStatusForUnknownIdOrZeroCountsEveryUnansweredWrite() async throws {
        let rig = await manualRig()
        _ = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)

        await status(rig, free: 2, maxlen: 4, id: 0xDEAD)  // not ours: answers nothing
        let third = send(rig, 3)
        await assertBlocked(rig, writes: 2)

        await status(rig, free: 2, maxlen: 4, id: 0)  // id 0: answers nothing either
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 2)

        await status(rig, free: 3, maxlen: 4, id: 0xBEEF)
        _ = try await third.value
        XCTAssertEqual(rig.sentPackets.count, 3)
        await rig.stop()
    }

    func testAnswersArrivingOutOfOrder() async throws {
        let rig = await manualRig()
        _ = try await rig.sendPacket([1], wantAck: false)
        let b = try await rig.sendPacket([2], wantAck: false)
        let c = try await rig.sendPacket([3], wantAck: false)
        let a = rig.sentPackets[0].id

        // B's answer first: A and B queued of 3 (free 1), C is in flight behind it.
        await status(rig, free: 1, maxlen: 3, id: b)
        // A's older answer (free 2) is stale and must not raise the estimate.
        await status(rig, free: 2, maxlen: 3, id: a)
        let fourth = send(rig, 4)
        await assertBlocked(rig, writes: 3)

        await status(rig, free: 0, maxlen: 3, id: c)
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 3)

        await status(rig, free: 1, maxlen: 3)
        _ = try await fourth.value
        XCTAssertEqual(rig.sentPackets.count, 4)
        await rig.stop()
    }

    func testAnAnswerIsUsedOnlyOnce() async throws {
        let rig = await manualRig()
        let a = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)
        await status(rig, free: 1, maxlen: 2, id: a)
        // The same id again is "unknown" now: every unanswered write (B) counts.
        await status(rig, free: 1, maxlen: 2, id: a)
        let third = send(rig, 3)
        await assertBlocked(rig, writes: 2)
        third.cancel()
        _ = try? await third.value
        await rig.stop()
    }

    // MARK: A node that does not answer

    func testSilentNodeBlocksOnlyUntilTheExpiry() async throws {
        let expiry = SessionConfig.defaultUnansweredWriteExpiryMs
        let rig = await manualRig()
        await status(rig, free: 2, maxlen: 2)
        _ = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)
        let third = send(rig, 3)
        await assertBlocked(rig, writes: 2)

        await rig.advance(expiry - 1)
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 2)

        await rig.advance(1)  // the two silent writes stop counting
        _ = try await third.value
        XCTAssertEqual(rig.sentPackets.count, 3)
        await rig.stop()
    }

    func testExpiryIsConfigurableAndSpansLaterWrites() async throws {
        let rig = await manualRig(config: SessionConfig(heartbeatIntervalMs: 0, unansweredWriteExpiryMs: 1_000))
        await status(rig, free: 2, maxlen: 2)
        _ = try await rig.sendPacket([1], wantAck: false)
        await rig.advance(600)
        _ = try await rig.sendPacket([2], wantAck: false)
        let third = send(rig, 3)
        await assertBlocked(rig, writes: 2)

        await rig.advance(400)  // the first expires at 1000, the second at 1600
        _ = try await third.value
        XCTAssertEqual(rig.sentPackets.count, 3)
        let fourth = send(rig, 4)
        await rig.settle()
        XCTAssertEqual(rig.sentPackets.count, 3, "only one of the two slots came back")
        await rig.advance(600)
        _ = try await fourth.value
        await rig.stop()
    }

    func testSendAfterTheExpiryDoesNotWaitAtAll() async throws {
        let rig = await manualRig()
        await status(rig, free: 1, maxlen: 1)
        _ = try await rig.sendPacket([1], wantAck: false)
        await rig.advance(SessionConfig.defaultUnansweredWriteExpiryMs)
        _ = try await rig.sendPacket([2], wantAck: false)  // would hang if the slot stayed taken
        XCTAssertEqual(rig.sentPackets.count, 2)
        await rig.stop()
    }

    func testExpiredWritesDoNotShrinkALaterStatus() async throws {
        let rig = await manualRig()
        _ = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)
        await rig.advance(SessionConfig.defaultUnansweredWriteExpiryMs)
        await status(rig, free: 2, maxlen: 4)  // old writes are long gone from the node
        _ = try await rig.sendPacket([3], wantAck: false)
        _ = try await rig.sendPacket([4], wantAck: false)
        let fifth = send(rig, 5)
        await assertBlocked(rig, writes: 4)
        fifth.cancel()
        _ = try? await fifth.value
        await rig.stop()
    }

    func testNodeThatAnswersEveryPacketIsUnaffected() async throws {
        let rig = await SessionRig.make()
        rig.node.queueMaxLen = 4
        rig.node.queueFree = 4
        await rig.startAndWaitReady()
        for i in 0..<10 { _ = try await rig.sendPacket([UInt8(i)], wantAck: false) }
        XCTAssertEqual(rig.sentPackets.count, 10)
        await rig.stop()
    }

    // MARK: Link loss

    func testLinkLossClearsUnansweredWrites() async throws {
        let rig = await manualRig()
        _ = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)

        rig.emit(rig.node.restart(.dropLink))
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await sessionAssertTrue(await rig.clock.waitForSleepers(1))
        await rig.advance(1_000)
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()

        // The two old writes would leave nothing here if they still counted.
        await status(rig, free: 2, maxlen: 2)
        let before = rig.sentPackets.count
        _ = try await rig.sendPacket([3], wantAck: false)
        _ = try await rig.sendPacket([4], wantAck: false)
        XCTAssertEqual(rig.sentPackets.count, before + 2)
        await rig.stop()
    }

    func testInPlaceRebootClearsUnansweredWrites() async throws {
        let rig = await manualRig()
        _ = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)

        rig.emit(rig.node.restart(.inPlace))
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()

        await status(rig, free: 2, maxlen: 2)
        let before = rig.sentPackets.count
        _ = try await rig.sendPacket([3], wantAck: false)
        _ = try await rig.sendPacket([4], wantAck: false)
        XCTAssertEqual(rig.sentPackets.count, before + 2)
        await rig.stop()
    }

    func testStopAndStartClearsUnansweredWrites() async throws {
        let rig = await manualRig()
        _ = try await rig.sendPacket([1], wantAck: false)
        _ = try await rig.sendPacket([2], wantAck: false)
        await rig.stop()
        await rig.session.start()
        await rig.events.waitForHandshakeCompletes(2)
        await rig.waitReady()

        await status(rig, free: 2, maxlen: 2)
        let before = rig.sentPackets.count
        _ = try await rig.sendPacket([3], wantAck: false)
        _ = try await rig.sendPacket([4], wantAck: false)
        XCTAssertEqual(rig.sentPackets.count, before + 2)
        await rig.stop()
    }

    func testFailedWriteIsNotLeftUnanswered() async throws {
        let rig = await manualRig()
        await status(rig, free: 2, maxlen: 2)
        rig.transport.writeError = "boom"
        let error = await sessionThrownError { try await rig.sendPacket([1], wantAck: false) }
        XCTAssertNotNil(error)
        rig.transport.writeError = nil
        // The failed write must not subtract from the next status.
        await status(rig, free: 1, maxlen: 2)
        _ = try await rig.sendPacket([2], wantAck: false)
        let blocked = send(rig, 3)
        await assertBlocked(rig, writes: 1)  // one slot, taken by the second write
        blocked.cancel()
        _ = try? await blocked.value
        await rig.stop()
    }
}
