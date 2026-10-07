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
}
