import MeshProto
import XCTest
@testable import MeshKit

/// The send gate seen from the delivery layer (spec 11 "Not this crew's node", 13.5): a refusal
/// never left the phone, so the text stays queued with no attempt counted and goes out once the
/// gate allows it.
final class DeliveryGateTests: XCTestCase {
    private func readyHarness() async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        return h
    }

    func testTheEngineMakesItsSenderActForItsCrew() async throws {
        let h = await readyHarness()
        let required = await h.sender.requiredCrews
        XCTAssertEqual(required.count, 1)
        XCTAssertEqual(required.first ?? nil, DeliveryHarness.testKey)
        await h.engine.stop()
    }

    /// The engine asks the sender before it seals: while the gate refuses, nothing is sealed,
    /// counted, committed, published or saved (the store is rewritten whole on every save).
    func testAGatedTextCostsNothingWhileHeldAndGoesOutSealedForTheCrewNodeWhenTheGateOpens() async throws {
        let h = await readyHarness()
        await h.sender.setGate(.notConfiguredForCrew)
        let collector = await h.collect()
        let m = try await h.engine.send(text: "not yet")
        let asked = await eventually { await h.sender.refusalQueries >= 1 }
        XCTAssertTrue(asked)
        await h.parked()
        let memory = try XCTUnwrap(h.store.memory)
        let savesBefore = await memory.saveCount
        let updatesBefore = await collector.outboundCount

        for _ in 0..<12 {
            await h.parked()
            await h.advance(5_000)
            await h.settle()
        }
        let saves = await memory.saveCount - savesBefore
        let updates = await collector.outboundCount - updatesBefore
        XCTAssertEqual(saves, 0, "a held text must not rewrite the store")
        XCTAssertEqual(updates, 0, "a held text must not publish updates")
        let queries = await h.sender.refusalQueries
        XCTAssertGreaterThan(queries, 5, "it is asked again every 5 s")
        let failures = await h.sender.failedSends
        XCTAssertEqual(failures, 0, "nothing is sealed and offered to send while the gate refuses")
        var sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        let found = await h.record(m.msgId)
        var record = try XCTUnwrap(found)
        XCTAssertEqual(record.state, .queued)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertEqual(record.rejectCount, 0, "not a node refusal")
        XCTAssertNil(record.failure)
        XCTAssertNil(record.sealedFromNode, "a never-sealed text stays unbound to a node that is not the crew's")

        // The node becomes this crew's: the next try seals it for that node and sends it.
        await h.sender.setGate(nil)
        await h.parked()
        await h.advance(5_000)
        let went = await h.waitSent(1)
        XCTAssertTrue(went)
        sent = await h.sender.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(try h.open(sent[0]).msgId, m.msgId, "opens under the crew node's number")
        let sentRecord = await h.waitRecord(m.msgId) { $0.attempts == 1 && $0.sealedFromNode == h.me }
        XCTAssertTrue(sentRecord)
        let after = await h.record(m.msgId)
        record = try XCTUnwrap(after)
        XCTAssertEqual(record.state, .queued)
        await collector.stop()
        await h.engine.stop()
    }

    /// The gate can close between the query and the write: `send` throws, the attempt is
    /// refunded, and the text stays queued (the pre-existing catch).
    func testAGateThatClosesBetweenTheQueryAndTheWriteRefundsTheAttempt() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.notConfiguredForCrew)
        let m = try await h.engine.send(text: "race")
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        let refunded = await h.waitRecord(m.msgId) { $0.attempts == 0 && $0.state == .queued }
        XCTAssertTrue(refunded)
        await h.settle()
        let failures = await h.sender.failedSends
        XCTAssertLessThanOrEqual(failures, 2, "it did not spin")
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        let found = await h.record(m.msgId)
        let record = try XCTUnwrap(found)
        XCTAssertEqual(record.state, .queued)
        XCTAssertEqual(record.rejectCount, 0)
        XCTAssertNil(record.failure)

        await h.sender.setFailure(nil)
        await h.parked()
        await h.advance(5_000)
        let went = await h.waitSent(1)
        XCTAssertTrue(went)
        await h.engine.stop()
    }

    /// Spec 11 "Not the crew channel": a refusal under the crew-channel rule is final. The text
    /// fails at once, no attempt is counted and nothing is retried.
    func testATextRefusedAsNotCrewChannelFailsAtOnceWithNoAttempt() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.notCrewChannel)
        let m = try await h.engine.send(text: "wrong channel")
        let failed = await h.waitRecord(m.msgId) { $0.state == .failed }
        XCTAssertTrue(failed)
        let found = await h.record(m.msgId)
        let record = try XCTUnwrap(found)
        XCTAssertEqual(record.failure, .notCrewChannel)
        XCTAssertEqual(record.attempts, 0, "no attempt counted")
        XCTAssertEqual(record.rejectCount, 0)
        XCTAssertNil(record.nextAttemptAtMs)

        await h.sender.setFailure(nil)
        for _ in 0..<4 {
            await h.settle()
            await h.advance(30_000)
        }
        await h.settle()
        let sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty, "a final refusal is not retried")
        let failures = await h.sender.failedSends
        XCTAssertEqual(failures, 1)
        // A later receipt still turns it into delivered, as for every failed text.
        await h.engine.handleInbound(try h.receiptsPacket(
            from: DeliveryHarness.peerB, [Receipt(fromNode: h.me, msgId: m.msgId)]))
        let delivered = await h.waitRecord(m.msgId) { $0.state == .delivered }
        XCTAssertTrue(delivered)
        await h.engine.stop()
    }

    /// A receipts batch refused under the crew-channel rule is dropped with its entries, as under 6.3.
    func testAReceiptsBatchRefusedAsNotCrewChannelIsDroppedWithItsEntries() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.notCrewChannel)
        let textId: UInt64 = 0x2200_0000_0000_0002
        await h.engine.handleInbound(try h.textPacket(from: DeliveryHarness.peerB, text: "hi", id: textId))
        await h.parked()
        await h.advance(3_000)
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        await h.settle()
        let snap = await eventually { await h.store.snapshot()?.pendingReceipts.isEmpty == true }
        XCTAssertTrue(snap, "the entries were not dropped")

        await h.sender.setFailure(nil)
        for _ in 0..<4 {
            await h.settle()
            await h.advance(5_000)
        }
        await h.settle()
        let receipts = await h.sentReceipts()
        XCTAssertTrue(receipts.isEmpty, "a dropped batch is not sent later")
        let failures = await h.sender.failedSends
        XCTAssertEqual(failures, 1, "it was not retried")
        await h.engine.stop()
    }

    /// A receipts batch held by the gate keeps its entries and is not sealed; it goes out afresh later.
    func testAGatedReceiptsBatchIsNotSealedAndKeepsItsEntries() async throws {
        let h = await readyHarness()
        await h.sender.setGate(.notConfiguredForCrew)
        let textId: UInt64 = 0x2200_0000_0000_0001
        await h.engine.handleInbound(try h.textPacket(from: DeliveryHarness.peerB, text: "hi", id: textId))
        await h.parked()
        await h.advance(3_000)
        let asked = await eventually { await h.sender.refusalQueries >= 1 }
        XCTAssertTrue(asked)
        for _ in 0..<6 {
            await h.parked()
            await h.advance(5_000)
            await h.settle()
        }
        let failures = await h.sender.failedSends
        XCTAssertEqual(failures, 0, "no batch is sealed and offered to send while the gate refuses")
        var receipts = await h.sentReceipts()
        XCTAssertTrue(receipts.isEmpty)
        let snap = await h.store.snapshot()
        XCTAssertEqual(snap?.pendingReceipts.map(\.msgId), [textId], "the entry is kept")

        await h.sender.setGate(nil)
        await h.parked()
        await h.advance(5_000)
        let went = await eventually { await h.sentReceipts().count == 1 }
        XCTAssertTrue(went)
        receipts = await h.sentReceipts()
        XCTAssertEqual(receipts[0].batch.receipts, [Receipt(fromNode: DeliveryHarness.peerB, msgId: textId)])
        await h.engine.stop()
    }

    func testAnEngineOverARealSessionHoldsTheTextBackOnAFactoryNode() async throws {
        let key = DeliveryHarness.testKey
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        await rig.startAndWaitReady()
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: key), sender: rig.session, store: InMemoryDeliveryStore(), clock: rig.clock)
        await engine.start()
        let m = try await engine.send(text: "hold me")
        await rig.settle(ms: 150)
        XCTAssertTrue(rig.node.packetsReceived.isEmpty, "nothing may reach a node that is not this crew's")
        let held = await engine.message(msgId: m.msgId)
        XCTAssertEqual(held?.state, .queued)
        XCTAssertEqual(held?.attempts, 0)

        // The phone writes channel 0 (the node accepts it); the text goes out on the next try.
        let plan = try NodeConfigPlan(crewKey: key, options: NodeConfigOptions(blePin: 104_711))
        let admin = try XCTUnwrap(NodeConfigStep.setChannel(plan.crewChannel).adminMessage(current: NodeConfigState()))
        let id = try await rig.session.send(OutgoingPacket(
            portNum: Int(PortNum.adminApp.rawValue), payload: try admin.serializedData(), to: rig.ownNum))
        await rig.senderEvents.waitForOutcome(id, .handedToNode)
        let parked = await rig.clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await rig.advance(5_000)
        let went = await eventually { rig.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.count == 1 }
        XCTAssertTrue(went)
        let sentRecord = await eventually { await engine.message(msgId: m.msgId)?.state == .handedToNode }
        XCTAssertTrue(sentRecord)
        await engine.stop()
        await rig.stop()
    }
}
