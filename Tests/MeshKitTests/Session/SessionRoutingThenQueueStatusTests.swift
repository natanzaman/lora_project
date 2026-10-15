import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// N69 (phase 4c review): a `Routing` failure can reach the phone before the `QueueStatus` of the
/// same packet. Spec 11 says a refusal still counts then (a receipts envelope is restored, a text's
/// attempt refunded), so the session keeps a packet the node has not taken yet until its
/// `QueueStatus` arrives, instead of forgetting it at the routing failure.
final class SessionRoutingThenQueueStatusTests: XCTestCase {
    private let maxRetransmit = PacketOutcome.failed(code: Routing.Error.maxRetransmit.rawValue, name: "MAX_RETRANSMIT")

    /// The node answers nothing on its own: each QueueStatus and routing result is delivered by hand.
    private func manualRig() async -> SessionRig {
        let rig = await SessionRig.make()
        rig.node.sendsQueueStatus = false
        rig.node.ackPolicy = .manual
        await rig.startAndWaitReady()
        return rig
    }

    private func status(_ rig: SessionRig, res: Int32, id: UInt32) async {
        let before = rig.events.queueStatuses.count
        rig.emit([.fromRadio(Fixtures.queueStatus(res: res, free: 5, meshPacketId: id))])
        await sessionAssertTrue(await eventually { rig.events.queueStatuses.count > before }, "status handled")
    }

    private func failRouting(_ rig: SessionRig, _ id: UInt32) async {
        rig.emit(rig.node.fail(packetId: id, error: .maxRetransmit))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, maxRetransmit))
    }

    func testARefusalAfterARoutingFailureReachesTheSender() async throws {
        for wantAck in [true, false] {
            let rig = await manualRig()
            let id = try await rig.sendPacket(wantAck: wantAck)
            await failRouting(rig, id)
            await status(rig, res: 3, id: id)
            await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .rejectedByNode(code: 3)), "wantAck \(wantAck)")
            XCTAssertEqual(rig.senderEvents.outcomes(for: id), [maxRetransmit, .rejectedByNode(code: 3)])
            // Answered now: a later routing reply finds nothing.
            rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
            await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
            XCTAssertEqual(rig.senderEvents.outcomes(for: id), [maxRetransmit, .rejectedByNode(code: 3)])
            await rig.stop()
        }
    }

    func testTooLargeAfterARoutingFailureReachesTheSender() async throws {
        let rig = await manualRig()
        let id = try await rig.sendPacket()
        await failRouting(rig, id)
        await status(rig, res: Int32(Routing.Error.tooLarge.rawValue), id: id)
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .tooLarge))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [maxRetransmit, .tooLarge])
        await rig.stop()
    }

    func testANodeThatTookThePacketAfterARoutingFailureAddsNothing() async throws {
        let rig = await manualRig()
        let id = try await rig.sendPacket()
        await failRouting(rig, id)
        await status(rig, res: 0, id: id)
        await rig.settle()
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [maxRetransmit])
        // Done with: neither a second status nor another routing reply adds anything.
        await status(rig, res: 3, id: id)
        rig.emit(rig.node.fail(packetId: id, error: .maxRetransmit))
        await sessionAssertTrue(await rig.events.waitForLog("unknown packet \(id)"))
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [maxRetransmit])
        await rig.stop()
    }

    /// While it waits for its QueueStatus, the packet answers no further routing reply, and a link
    /// loss gives it no `linkLost` (its result was already the routing failure, as before N69).
    func testAPacketWaitingForItsStatusTakesNoOtherResult() async throws {
        let rig = await manualRig()
        let id = try await rig.sendPacket()
        await failRouting(rig, id)
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
        await sessionAssertTrue(await rig.events.waitForLog("already failed"))
        rig.emit(rig.node.restart(.dropLink))
        await rig.waitState(.waitingToReconnect(attempt: 1))
        await rig.settle()
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [maxRetransmit])
        await rig.stop()
    }

    /// F3 b: a second routing reply for a packet waiting for its QueueStatus is known, not "unknown":
    /// no `unknownRoutingResult` note or log (it would mislead the diagnostic log), and no result.
    func testASecondRoutingReplyWhileWaitingForTheStatusIsNotUnknown() async throws {
        let rig = await manualRig()
        let id = try await rig.sendPacket()
        await failRouting(rig, id)
        rig.emit(rig.node.fail(packetId: id, error: .maxRetransmit))
        rig.emit([.fromRadio(Fixtures.routingAck(requestId: id))])
        await rig.settle()
        XCTAssertFalse(rig.events.hasLog(containing: "unknown packet \(id)"))
        XCTAssertFalse(rig.events.items.contains {
            if case .note(let note) = $0 { return note.code == .unknownRoutingResult } else { return false }
        })
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [maxRetransmit])
        await rig.stop()
    }

    /// Unchanged: a packet the node already took ends at its routing failure.
    func testARoutingFailureAfterTheNodeTookThePacketStillEndsIt() async throws {
        let rig = await manualRig()
        let id = try await rig.sendPacket()
        await status(rig, res: 0, id: id)
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .handedToNode))
        await failRouting(rig, id)
        await status(rig, res: 3, id: id)
        await rig.settle()
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.handedToNode, maxRetransmit])
        await rig.stop()
    }

    /// Unchanged: TOO_LARGE from our own node is final at once, whatever follows.
    func testOwnTooLargeRoutingStillEndsThePacketAtOnce() async throws {
        let rig = await manualRig()
        let id = try await rig.sendPacket()
        rig.emit(rig.node.fail(packetId: id, error: .tooLarge))
        await sessionAssertTrue(await rig.senderEvents.waitForOutcome(id, .tooLarge))
        await status(rig, res: 3, id: id)
        await rig.settle()
        XCTAssertEqual(rig.senderEvents.outcomes(for: id), [.tooLarge])
        await rig.stop()
    }
}
