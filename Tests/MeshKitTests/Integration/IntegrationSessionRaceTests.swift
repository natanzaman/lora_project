import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// Deterministic reproductions of suspected races found by the integration suite.
final class IntegrationSessionRaceTests: XCTestCase {
    /// The node reports its queue (`QueueStatus.free`) per packet, and that report can reach the
    /// Session after a later write is already in flight. `Session.handle(queueStatus:)` then
    /// overwrites `freeSlots` with the node's older view, which does not count the in-flight
    /// write, so the Session believes there is room that the node no longer has.
    ///
    /// Invariant under test: with a 2-slot node queue holding A and B, a third write must wait.
    /// The Session tracks writes whose QueueStatus has not come back and subtracts the ones sent
    /// after the answered packet from the node's `free`.
    func testStaleQueueStatusMustNotRefundASlotReservedByAnInFlightWrite() async throws {
        let transport = MockTransport()
        let node = MockNode()
        node.sendsQueueStatus = false  // the test delivers QueueStatus by hand, late
        node.install(on: transport)
        let clock = ManualClock()
        let ids = IntegrationIdSource(start: 7_000)
        let session = Session(
            transport: transport, clock: clock, config: IntegrationMesh.quietSession,
            random: { 0.5 }, idSource: { ids.take() })
        let events = IntegrationCollector(await session.sessionEvents())
        defer { events.cancel() }
        await session.start()
        let ready = await eventually {
            if case .ready = await session.state() { return true }
            return false
        }
        XCTAssertTrue(ready)

        // A and B are both written before the node's report for A is processed.
        let idA = try await session.send(OutgoingPacket(payload: Data([1])))
        let idB = try await session.send(OutgoingPacket(payload: Data([2])))
        // The node's (late) report for A: it had one free slot of two when A arrived.
        transport.emit(Fixtures.queueStatus(res: 0, free: 1, maxlen: 2, meshPacketId: idA))
        let seen = await eventually {
            events.items.contains { if case .queueStatus = $0 { return true } else { return false } }
        }
        XCTAssertTrue(seen)

        // Truth at the node now: A and B queued, no free slot. C must not be written yet.
        let third = Task { try await session.send(OutgoingPacket(payload: Data([3]))) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let written = Fixtures.packets(in: node.received).count

        XCTAssertEqual(written, 2, "the Session wrote into a queue that was already full")

        // The node answers B (still full), then drains one slot: only now may C go out.
        transport.emit(Fixtures.queueStatus(res: 0, free: 0, maxlen: 2, meshPacketId: idB))
        transport.emit(Fixtures.queueStatus(res: 0, free: 1, maxlen: 2, meshPacketId: 0))
        _ = try? await third.value
        await session.stop()
    }

    /// With the free count primed, the fourth write waits for a slot, so the four held statuses
    /// (`queueStatusHoldCount`) reach the Session only after the unanswered writes expired. The
    /// stale counts they carry must not push the queue past the receipt reserve: the peak stays 3.
    /// Without the priming the same hold let four writes out before any status, peak 4 (the
    /// 2026-10-15 soak flake: see `testWritesBeforeTheFirstQueueStatusAreUnmeteredByDesign`).
    func testLateStatusesAfterAPrimedCountKeepTheReceiptReserve() async throws {
        try await IntegrationSerialExecutor.run {
            var delivery = IntegrationMesh.quietDelivery
            delivery.baseRetryDelayMs = 600_000
            delivery.maxRetryDelayMs = 600_000
            let mesh = await IntegrationMesh.make(delivery: delivery)
            do {
                try await lateStatuses(mesh)
                await mesh.shutdown()
            } catch {
                await mesh.shutdown()
                throw error
            }
        }
    }

    private func lateStatuses(_ mesh: IntegrationMesh) async throws {
        let (a, b) = (mesh.a, mesh.b)
        let model = IntegrationQueueModel(capacity: 4, drainMs: 1_000)
        await a.primeQueueModel(model)
        a.queueStatusHoldCount = 4

        var sentList: [OutboundMessage] = []
        for i in 0..<12 { sentList.append(try await a.send("late status \(i)")) }
        let sent = sentList
        let ok = await mesh.advance(
            until: {
                for m in sent where await a.state(m.msgId) != .delivered { return false }
                return true
            }, maxMs: 120_000)
        XCTAssertTrue(ok, "not all texts were delivered")

        XCTAssertEqual(model.overflows, 0)
        XCTAssertEqual(model.peak, 3, "the queue should have been filled up to the reserve (peak \(model.peak))")
        XCTAssertEqual(mesh.source(from: 0, kind: .text).compactMap(\.msgId), sent.map(\.msgId))
        XCTAssertEqual(b.log.incomingTexts.map(\.msgId), sent.map(\.msgId))
        for m in sent {
            let record = try await a.requireRecord(m.msgId)
            XCTAssertEqual(record.attempts, 1)
        }
    }

    /// The designed window before a link's first QueueStatus: `freeSlots == nil` lets every sender
    /// go (`SessionSendTests.testUnknownFreeSlotsSendFreely`), so four tracked texts fill a 4-slot
    /// queue and the receipt reserve is not held. Once the statuses are handled, a receipt waits
    /// for a slot. Documents the behaviour that decisions.md FR1 defers; the fix would be option P
    /// in docs/flake-root-cause-plan.md.
    func testWritesBeforeTheFirstQueueStatusAreUnmeteredByDesign() async throws {
        let rig = await SessionRig.make()
        rig.node.sendsQueueStatus = false  // the test plays the node's statuses, late
        await rig.startAndWaitReady()
        XCTAssertEqual(rig.sentPackets.count, 0)

        // Four tracked texts, one after the other, as the engine's attempt loop writes them. No
        // status has reached the session yet, so the reserve is not consulted.
        var ids: [UInt32] = []
        for i in 0..<4 {
            ids.append(try await rig.session.send(OutgoingPacket(
                payload: Data([UInt8(i)]), wantAck: false, slotReserve: OutgoingPacket.defaultTrackedSlotReserve)))
        }
        XCTAssertEqual(rig.sentPackets.count, 4, "all four go out while the free count is unknown")

        // The node's view of those writes (capacity 4): 3, 2, 1, 0 free. A receipt (reserve 0)
        // now has no slot until the node drains one.
        for (i, id) in ids.enumerated() {
            rig.emit([.fromRadio(Fixtures.queueStatus(res: 0, free: UInt32(max(0, 3 - i)), maxlen: 4, meshPacketId: id))])
        }
        let written = ids.count
        let answered = await eventually { rig.events.queueStatuses.count >= written }
        XCTAssertTrue(answered)
        let receipt = Task {
            try await rig.session.send(OutgoingPacket(payload: Data([9]), wantAck: false, slotReserve: 0))
        }
        let parked = await rig.clock.waitForSleepers(1)  // the slot waiter's timeout timer
        XCTAssertTrue(parked, "the receipt did not wait for a slot")
        XCTAssertEqual(rig.sentPackets.count, ids.count, "the receipt was written into a full queue")
        rig.emit([.fromRadio(Fixtures.queueStatus(res: 0, free: 1, maxlen: 4, meshPacketId: 0))])
        _ = try await receipt.value
        XCTAssertEqual(rig.sentPackets.count, ids.count + 1)
        await rig.stop()
    }
}
