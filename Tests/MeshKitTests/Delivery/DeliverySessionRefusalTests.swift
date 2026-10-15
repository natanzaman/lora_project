import Foundation
import MeshProto
import XCTest
@testable import MeshKit

/// N69 end to end: a `DeliveryEngine` on a real `Session` over a `MockTransport`. The node answers
/// a write with a `Routing` failure first and its refusing `QueueStatus` after it; spec 11 still
/// counts the refusal (a receipts envelope is restored, a text's attempt refunded).
final class DeliverySessionRefusalTests: XCTestCase {
    private let peer = DeliveryHarness.peerB
    private let msgId: UInt64 = 0x3700_0000_0000_0001

    private struct Rig {
        let session: SessionRig
        let engine: DeliveryEngine
        let store: InMemoryDeliveryStore
        let cipher: CrewCipher
        let updates: DeliveryCollector
    }

    /// A crew node that answers nothing on its own, a ready session and a started engine.
    private func makeRig() async -> Rig {
        let session = await SessionRig.make()
        session.node.sendsQueueStatus = false
        session.node.ackPolicy = .manual
        session.node.useCrew(DeliveryHarness.testKey)
        await session.startAndWaitReady()
        let store = InMemoryDeliveryStore()
        let cipher = CrewCipher(crewKey: DeliveryHarness.testKey)
        let engine = DeliveryEngine(
            cipher: cipher, sender: session.session, store: store, clock: session.clock, random: { 0.5 })
        let updates = DeliveryCollector()
        await updates.attach(await engine.updates())
        await engine.start()
        return Rig(session: session, engine: engine, store: store, cipher: cipher, updates: updates)
    }

    private func crewPackets(_ rig: Rig) -> [MeshPacket] {
        rig.session.sentPackets.filter { packet in
            guard case .decoded(let data)? = packet.payloadVariant else { return false }
            return data.portnum.rawValue == MeshKit.privateAppPort
        }
    }

    private func receiptBatches(_ rig: Rig) -> [ReceiptBatch] {
        crewPackets(rig).compactMap { packet in
            guard case .decoded(let data)? = packet.payloadVariant,
                  let opened = try? rig.cipher.open(data.payload, fromNode: rig.session.ownNum),
                  case .receipts(let batch) = opened.body else { return nil }
            return batch
        }
    }

    /// The node's routing failure for `id`, then its refusal.
    private func failThenRefuse(_ rig: Rig, _ id: UInt32) {
        rig.session.emit(rig.session.node.fail(packetId: id, error: .maxRetransmit))
        rig.session.emit([.fromRadio(Fixtures.queueStatus(res: 32, free: 5, meshPacketId: id))])
    }

    private func stop(_ rig: Rig) async {
        await rig.updates.stop()
        await rig.engine.stop()
        await rig.session.stop()
    }

    func testAReceiptsEnvelopeRefusedAfterARoutingFailureIsRestored() async throws {
        let rig = await makeRig()
        let payload = try rig.cipher.seal(
            .text(TextMessage(sentAtMs: rig.session.clock.nowMs(), text: "hi")), fromNode: peer,
            nonce: DeliveryNonces.nonce(forMsgId: msgId))
        await rig.engine.handleInbound(ReceivedPacket(from: peer, payload: payload))
        await sessionAssertTrue(await rig.session.clock.waitForSleepers(1))  // the 3 s flush timer
        await rig.session.advance(3_000)
        await sessionAssertTrue(await eventually { self.receiptBatches(rig).count == 1 }, "first envelope")
        let written = try XCTUnwrap(crewPackets(rig).first)

        failThenRefuse(rig, written.id)
        let requeued = await eventually {
            await rig.updates.items.contains(.receiptsRequeued(packetId: written.id, receipts: 1, reads: 0))
        }
        XCTAssertTrue(requeued, "the refusal never reached the engine")
        let pending = await rig.store.snapshot?.pendingReceipts.map(\.msgId)
        XCTAssertEqual(pending, [msgId])

        await sessionAssertTrue(await rig.session.clock.waitForSleepers(1))  // the 10 s hold-off
        await rig.session.advance(10_000)
        await sessionAssertTrue(await eventually { self.receiptBatches(rig).count == 2 }, "sealed afresh")
        XCTAssertEqual(receiptBatches(rig).last?.receipts, [Receipt(fromNode: peer, msgId: msgId)])
        XCTAssertNotEqual(crewPackets(rig).last?.id, written.id)
        await stop(rig)
    }

    func testATextRefusedAfterARoutingFailureGetsItsAttemptBack() async throws {
        let rig = await makeRig()
        let text = try await rig.engine.send(text: "hello")
        await sessionAssertTrue(await eventually { self.crewPackets(rig).count == 1 }, "first attempt")
        let written = try XCTUnwrap(crewPackets(rig).first)
        failThenRefuse(rig, written.id)
        let refunded = await eventually {
            guard let record = await rig.engine.message(msgId: text.msgId) else { return false }
            return record.attempts == 0 && record.rejectCount == 1
        }
        XCTAssertTrue(refunded, "the refusal never reached the engine")
        await stop(rig)
    }
}
