import MeshProto
import XCTest
@testable import MeshKit

/// A `Session` as the engine's sender that counts the engine's refusal queries, so that a test of
/// "nothing was written while held" can first show that the engine really tried.
final class RefusalCountingSender: PacketSender, @unchecked Sendable {
    private let inner: Session
    private let lock = NSLock()
    private var count = 0

    init(_ inner: Session) { self.inner = inner }

    private func bump() { lock.withLock { count += 1 } }

    var queries: Int { lock.lock(); defer { lock.unlock() }; return count }

    func send(_ packet: OutgoingPacket) async throws -> UInt32 { try await inner.send(packet) }
    func events() async -> AsyncStream<PacketSenderEvent> { await inner.events() }
    func requireCrew(_ crewKey: CrewKey?) async { await inner.requireCrew(crewKey) }
    func requireGate(_ identity: SendGateIdentity) async { await inner.requireGate(identity) }

    func sendRefusal(for packet: OutgoingPacket) async -> PacketSendError? {
        bump()
        return await inner.sendRefusal(for: packet)
    }
}

/// A restarting node seen from the delivery layer (spec 11 "Node restarting", 13.4, 13.5): a send
/// refused with `nodeRestarting` never left the phone, so no attempt is counted, the text keeps its
/// state and is tried again, and a `Receipts` batch keeps its entries.
final class DeliveryRestartTests: XCTestCase {
    private func readyHarness() async -> DeliveryHarness {
        let h = DeliveryHarness(state: .ready(myNodeNum: DeliveryHarness.me))
        await h.startEngine()
        return h
    }

    /// Asked before sealing: while the node restarts nothing is sealed, counted, published or saved.
    func testATextHeldByARestartingNodeCostsNothingAndGoesOutAfterwards() async throws {
        let h = await readyHarness()
        await h.sender.setGate(.nodeRestarting)
        let collector = await h.collect()
        let m = try await h.engine.send(text: "wait for the restart")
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
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(updates, 0)
        let queries = await h.sender.refusalQueries
        XCTAssertGreaterThan(queries, 5, "it is asked again every 5 s")
        let failures = await h.sender.failedSends
        XCTAssertEqual(failures, 0, "nothing is sealed and offered to send")
        var sent = await h.sender.sent
        XCTAssertTrue(sent.isEmpty)
        let found = await h.record(m.msgId)
        let record = try XCTUnwrap(found)
        XCTAssertEqual(record.state, .queued)
        XCTAssertEqual(record.attempts, 0)
        XCTAssertEqual(record.rejectCount, 0, "not a node refusal")
        XCTAssertNil(record.failure)

        await h.sender.setGate(nil)
        await h.parked()
        await h.advance(5_000)
        let went = await h.waitSent(1)
        XCTAssertTrue(went)
        sent = await h.sender.sent
        XCTAssertEqual(try h.open(sent[0]).msgId, m.msgId)
        await collector.stop()
        await h.engine.stop()
    }

    /// The hold can start between the query and the write: `send` throws, the attempt is refunded and
    /// the text stays queued, retried after the 5 s send-error delay (not finally failed).
    func testARestartThatBeginsBetweenTheQueryAndTheWriteRefundsTheAttempt() async throws {
        let h = await readyHarness()
        await h.sender.setFailure(.nodeRestarting)
        let m = try await h.engine.send(text: "race")
        let tried = await eventually { await h.sender.failedSends >= 1 }
        XCTAssertTrue(tried)
        let refunded = await h.waitRecord(m.msgId) { $0.attempts == 0 && $0.state == .queued }
        XCTAssertTrue(refunded)
        await h.settle()
        let failures = await h.sender.failedSends
        XCTAssertLessThanOrEqual(failures, 2, "it did not spin")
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

    /// A `Receipts` batch refused this way keeps its entries and is not sealed; it goes out afresh later.
    func testAReceiptsBatchHeldByARestartingNodeKeepsItsEntries() async throws {
        let h = await readyHarness()
        await h.sender.setGate(.nodeRestarting)
        let textId: UInt64 = 0x2200_0000_0000_0003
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
        XCTAssertEqual(failures, 0)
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

    /// An engine over a real session: during the hold nothing reaches the node, the text keeps its
    /// state without an attempt, and it goes out 5 s after the hold ends.
    func testAnEngineOverARealSessionIsHeldBackWhileTheNodeRestarts() async throws {
        let key = DeliveryHarness.testKey
        let rig = await SessionRig.make()
        rig.node.emulatesAdmin = true
        rig.node.useCrew(key)
        // This crew's node: channel 0 matches, so only the restart hold stands in the way.
        var fw = rig.node.firmware
        fw.channels[0] = Channel()
        NodeConfigStep.apply(
            NodeConfigChannelWrite(index: 0, role: .primary, name: key.channelName, psk: key.channelPSK, positionPrecision: 32),
            to: &fw.channels[0])
        rig.node.firmware = fw
        await rig.startAndWaitReady()
        await rig.session.holdSends(node: rig.ownNum)
        let sender = RefusalCountingSender(rig.session)
        let engine = DeliveryEngine(
            cipher: CrewCipher(crewKey: key), sender: sender, store: InMemoryDeliveryStore(), clock: rig.clock)
        await engine.start()
        let m = try await engine.send(text: "hold me")
        let tried = await eventually { sender.queries >= 1 }
        XCTAssertTrue(tried, "the engine never asked the session")
        let probe = await rig.session.sendRefusal(for: OutgoingPacket(payload: Data([1])))
        XCTAssertEqual(probe, .nodeRestarting, "what the engine was told")
        await rig.settle(ms: 150)
        XCTAssertTrue(rig.node.packetsReceived.isEmpty, "nothing may be written to a restarting node")
        let held = await engine.message(msgId: m.msgId)
        XCTAssertEqual(held?.state, .queued)
        XCTAssertEqual(held?.attempts, 0)

        await rig.session.releaseSendHold()
        let parked = await rig.clock.waitForSleepers(1)
        XCTAssertTrue(parked)
        await rig.advance(5_000)
        let went = await eventually { rig.node.packetsReceived.filter { $0.decoded.portnum == .privateApp }.count == 1 }
        XCTAssertTrue(went)
        await engine.stop()
        await rig.stop()
    }
}
